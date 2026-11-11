import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/attestation/handshake.dart';
import 'package:safetyreport/community/attestation/upload_session_cache.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/upload_gate.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'attestation_handshake_test.dart' as device;
import 'v3/upload_gate_test.dart' as gate;
import 'v3/upload_test.dart' as upload;

final start = DateTime.utc(2026, 11, 12);
Map<String, Object?> response(DateTime at, {String? id}) => {
  'protocol': 3,
  'purpose': 'upload',
  'account_id': upload.issued().scope.fields['account_id'],
  'policy_version': null,
  'upload_scope': upload.issued().scope.fields,
  'session_id': id ?? '11111111-1111-4111-8111-111111111111',
  'key_id': upload.issued().keyId,
  'issued_at': at.toIso8601String(),
  'renew_after': at.add(const Duration(minutes: 50)).toIso8601String(),
  'expires_at': at.add(const Duration(hours: 1)).toIso8601String(),
};

class Rows implements AttestationPendingStore {
  final values = <String, Map<String, Object?>>{};
  @override
  Future<Map<String, Object?>?> load(String scope) async => values[scope];
  @override
  Future<void> save(String scope, Map<String, Object?> value) async {
    values[scope] = jsonDecode(jsonEncode(value)) as Map<String, Object?>;
  }

  @override
  Future<void> clear(String scope) async {
    values.remove(scope);
  }
}

class Peer implements AttestationTransport {
  Peer(this.provider, this.clock);
  final device.Provider provider;
  final DateTime Function() clock;
  int nonces = 0, sessions = 0;
  bool limited = false, nonceLimited = false;
  Duration hint = const Duration(seconds: 30);
  @override
  Future<Map<String, Object?>> nonce(Map<String, Object?> body) async {
    nonces++;
    if (nonceLimited) {
      throw const V3Failure('rate_limited', retryable: true, httpStatus: 429);
    }
    return {
      'protocol': 3,
      'challenge_id': '99999999-9999-4999-8999-999999999999',
      'request_hash': 'A' * 43,
      'key_fingerprint': v3Hash(provider.jwk),
      'key_id': upload.issued().keyId,
    };
  }

  @override
  Future<Map<String, Object?>> session(Map<String, Object?> body) async {
    sessions++;
    if (limited) {
      throw V3Failure(
        'rate_limited',
        retryable: true,
        httpStatus: 429,
        retryAfter: hint,
      );
    }
    return response(clock());
  }
}

/// An isolate cannot share static values. This durable test port uses the same
/// scope/value JSON envelope as SecureAttestationPending; no token reaches disk.
class DiskRows implements AttestationPendingStore {
  DiskRows(this.directory, this.name);
  final String directory, name;
  File file(String scope) => File('$directory/$name-${v3Hash(scope)}.json');
  @override
  Future<Map<String, Object?>?> load(String scope) async {
    final f = file(scope);
    if (!await f.exists()) return null;
    final row = jsonDecode(await f.readAsString()) as Map;
    return (row['value'] as Map).cast<String, Object?>();
  }

  @override
  Future<void> save(String scope, Map<String, Object?> value) => file(scope)
      .writeAsString(jsonEncode({'scope': scope, 'value': value}), flush: true)
      .then((_) {});
  @override
  Future<void> clear(String scope) async {
    final f = file(scope);
    if (await f.exists()) await f.delete();
  }
}

Future<String> isolateRead(String directory, {bool limited = false}) async {
  final cache = UploadSessionCache(
    sessions: DiskRows(directory, 'session'),
    cooldown: DiskRows(directory, 'wait'),
    rejections: DiskRows(directory, 'reject'),
    now: () => start,
  );
  try {
    final result = await cache.get(
      scope: 'scope',
      account: 'account',
      binding: upload.issued().scope.fields,
      current: () async => true,
      issue: () async => throw StateError('new isolate issued unexpectedly'),
    );
    return result['session_id'] as String;
  } on AttestationExchangeFailure catch (e) {
    if (!limited) rethrow;
    return '${e.code}:${e.retryAfter.inSeconds}';
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Rows sessions, waits, rejects;
  late DateTime clock;
  late device.Provider provider;
  late Peer peer;
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    sessions = Rows();
    waits = Rows();
    rejects = Rows();
    clock = start;
    provider = device.Provider();
    peer = Peer(provider, () => clock);
  });
  UploadSessionCache cache() => UploadSessionCache(
    sessions: sessions,
    cooldown: waits,
    rejections: rejects,
    now: () => clock,
  );
  Future<Map<String, Object?>> run({
    String scope = 'scope',
    String account = 'account',
    Future<bool> Function()? current,
  }) => cache().get(
    scope: scope,
    account: account,
    binding: upload.issued().scope.fields,
    current: current ?? () async => true,
    issue: () =>
        AttestationHandshake(
          provider: provider,
          transport: peer,
          pending: Rows(),
          current: current ?? () async => true,
          delay: (_) async {},
        ).run(
          nonceScope: {
            'purpose': 'upload',
            'account_id': upload.issued().scope.fields['account_id'],
          },
          authGeneration: 'login',
          cloudProjectNumber: 1,
          device: {},
        ),
  );

  test(
    'N run/slice/step supply calls with new instances issue once; renew boundary issues again',
    () async {
      for (var i = 0; i < 30; i++) {
        await run();
      }
      expect([peer.nonces, provider.tokens, peer.sessions], [1, 1, 1]);
      clock = start.add(const Duration(minutes: 50));
      await run();
      expect(peer.sessions, 2);
    },
  );
  test('future issued time and clock rollback are misses', () async {
    await run();
    clock = start.subtract(const Duration(seconds: 1));
    await run();
    expect(peer.sessions, 2);
    clock = start.add(const Duration(minutes: 2));
    await run();
    clock = start.add(const Duration(minutes: 1));
    await run();
    expect(peer.sessions, 3);
  });
  test(
    'session 429 has zero internal retry, persistent hourly wait across all scopes, then resumes',
    () async {
      peer.limited = true;
      await expectLater(run(), throwsA(isA<AttestationExchangeFailure>()));
      final until = waits.values['account']!['until_ms'];
      for (var i = 0; i < 12; i++) {
        clock = start.add(Duration(minutes: i));
        await expectLater(
          run(scope: 'changed-$i'),
          throwsA(isA<AttestationExchangeFailure>()),
        );
        expect(waits.values['account']!['until_ms'], until);
      }
      expect([peer.nonces, provider.tokens, peer.sessions], [1, 1, 1]);
      clock = start.add(const Duration(hours: 1));
      peer.limited = false;
      await run();
      expect(peer.sessions, 2);
    },
  );
  test(
    'longer server hint wins; valid cache still works while account waits',
    () async {
      await run();
      peer.limited = true;
      peer.hint = const Duration(hours: 2);
      await expectLater(
        run(scope: 'other-binding'),
        throwsA(isA<AttestationExchangeFailure>()),
      );
      expect(
        waits.values['account']!['until_ms'],
        start.add(const Duration(hours: 2)).millisecondsSinceEpoch,
      );
      await run();
      expect(peer.sessions, 2);
    },
  );
  test('nonce 429 does not install the hourly session wait', () async {
    peer.nonceLimited = true;
    await expectLater(run(), throwsA(isA<V3Failure>()));
    expect(waits.values, isEmpty);
    expect(provider.tokens, 0);
  });
  test(
    'session rejection invalidates matching id; late S0 denial leaves S1 reusable',
    () async {
      await run();
      await rejects.save('11111111-1111-4111-8111-111111111111', {
        'rejected': true,
      });
      await cache().get(
        scope: 'scope',
        account: 'account',
        binding: upload.issued().scope.fields,
        current: () async => true,
        issue: () async =>
            response(clock, id: '22222222-2222-4222-8222-222222222222'),
      );
      await rejects.save('11111111-1111-4111-8111-111111111111', {
        'rejected': true,
      });
      final saved = await run();
      expect(saved['session_id'], '22222222-2222-4222-8222-222222222222');
      expect(peer.sessions, 1);
    },
  );
  test('HTTP session denial persists an id-specific marker without deleting newer cache', () async {
    const currentId='22222222-2222-4222-8222-222222222222';
    const oldId='11111111-1111-4111-8111-111111111111';
    await SecureAttestationPending.uploadSessions.save('scope',response(clock,id:currentId));
    final sink=MockClient((_)async=>http.Response(jsonEncode({
      'error':{'code':'upload_session_required','retryable':false},
    }),401));
    final api=V3Http(origin:'https://example.test',publicKey:'synthetic',client:sink,
      token:({String? rejected})async=>'synthetic',current:()async=>true);
    await expectLater(api.post('community-ingest-v3/campaign/reconcile',{
      'protocol':3,'session_id':oldId,'request_id':'33333333-3333-4333-8333-333333333333',
    }),throwsA(isA<V3Failure>()));
    expect(await SecureAttestationPending.rejectionFor(oldId).load(oldId),{'rejected':true});
    final saved=await UploadSessionCache(sessions:SecureAttestationPending.uploadSessions,
      cooldown:waits,rejections:const SecureSessionRejections(),now:()=>clock).get(
      scope:'scope',account:'account',binding:upload.issued().scope.fields,
      current:()async=>true,issue:()async=>throw StateError('late denial reissued'));
    expect(saved['session_id'],currentId);
  });

  test(
    'logout while issue is in flight cannot publish a reusable session',
    () async {
      var live = true;
      await expectLater(
        cache().get(
          scope: 'scope',
          account: 'account',
          binding: upload.issued().scope.fields,
          current: () async => live,
          issue: () async {
            live = false;
            return response(clock);
          },
        ),
        throwsA(isA<AttestationExchangeFailure>()),
      );
      expect(sessions.values, isEmpty);
    },
  );
  test(
    'real secure store new instance preserves raw response separately from pending',
    () async {
      const first = SecureAttestationPending(
        storageKey: v3UploadSessionStorageKey,
      );
      await first.save('scope', response(clock));
      await const SecureAttestationPending().save('pending', {
        'request': {'synthetic': 'not-a-token'},
      });
      const second = SecureAttestationPending(
        storageKey: v3UploadSessionStorageKey,
      );
      expect(await second.load('scope'), response(clock));
      expect(await const SecureAttestationPending().load('pending'), isNotNull);
    },
  );
  test(
    'new isolate reuses durable session; restarted isolate obeys account deadline',
    () async {
      final dir = await Directory.systemTemp.createTemp('session-cache-');
      addTearDown(() => dir.delete(recursive: true));
      await DiskRows(dir.path, 'session').save('scope', response(start));
      final path = dir.path;
      expect(
        await Isolate.run(() => isolateRead(path)),
        '11111111-1111-4111-8111-111111111111',
      );
      await DiskRows(path, 'session').clear('scope');
      await DiskRows(path, 'wait').save('account', {
        'until_ms': start.add(const Duration(hours: 1)).millisecondsSinceEpoch,
      });
      expect(
        await Isolate.run(() => isolateRead(path, limited: true)),
        'rate_limited:3600',
      );
    },
  );
  test(
    'cache hit still passes both consent/binding gates; denial sends zero batches',
    () async {
      final trace = <String>[];
      final dev = gate.Device(trace);
      final server = gate.Server(trace, dev);
      final binding = upload.issued().scope.fields;
      server.issued = true;
      Future<void> supply() async {
        await prepareV3UploadSession(
          api: server,
          context: binding,
          owner: binding['account_id'] as String,
          prove: () async => throw StateError('bound'),
          current: () async => true,
          proveBound: (_) => run(),
        );
      }

      await supply();
      server.denyBatch = true;
      await expectLater(supply(), throwsA(isA<V3Failure>()));
      expect(peer.sessions, 1);
      expect(server.sent, isEmpty);
      server.issueAllowed = false;
      await expectLater(supply(), throwsA(isA<V3Failure>()));
      expect(peer.sessions, 1);
      expect(server.sent, isEmpty);
    },
  );
}
