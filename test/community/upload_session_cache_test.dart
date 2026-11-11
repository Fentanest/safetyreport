import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter/services.dart';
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

class FaultRows extends Rows {
  bool failRead = false, failWrite = false, failClear = false;
  int clears = 0;
  @override
  Future<Map<String, Object?>?> load(String scope) async {
    if (failRead) throw PlatformException(code: 'synthetic-read-failure');
    return super.load(scope);
  }

  @override
  Future<void> save(String scope, Map<String, Object?> value) async {
    if (failWrite) throw PlatformException(code: 'synthetic-write-failure');
    await super.save(scope, value);
  }

  @override
  Future<void> clear(String scope) async {
    clears++;
    if (failClear) throw PlatformException(code: 'synthetic-clear-failure');
    await super.clear(scope);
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

Future<String> isolateRead(
  String directory, {
  bool limited = false,
  int seconds = 0,
  bool retry = false,
}) async {
  final cache = UploadSessionCache(
    sessions: DiskRows(directory, 'session'),
    cooldown: DiskRows(directory, 'wait'),
    rejections: DiskRows(directory, 'reject'),
    now: () => start.add(Duration(seconds: seconds)),
  );
  try {
    final result = await cache.get(
      scope: 'scope',
      account: 'account',
      binding: upload.issued().scope.fields,
      current: () async => true,
      issue: () async {
        if (retry) {
          throw const SessionRateLimited(retryAfter: Duration(seconds: 30));
        }
        throw StateError('new isolate issued unexpectedly');
      },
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

  for (final kind in ['session', 'wait', 'rejection']) {
    test(
      '$kind PlatformException read/clear is a miss and fresh session still works',
      () async {
        final broken = FaultRows()
          ..failRead = true
          ..failClear = true;
        if (kind == 'rejection') await sessions.save('scope', response(clock));
        var issues = 0;
        final result =
            await UploadSessionCache(
              sessions: kind == 'session' ? broken : sessions,
              cooldown: kind == 'wait' ? broken : waits,
              rejections: kind == 'rejection' ? broken : rejects,
              now: () => clock,
            ).get(
              scope: 'scope',
              account: 'read-error-$kind',
              binding: upload.issued().scope.fields,
              current: () async => true,
              issue: () async {
                issues++;
                return response(clock);
              },
            );
        expect(result['session_id'], response(clock)['session_id']);
        expect(issues, 1);
        expect(broken.clears, greaterThan(0));
      },
    );
    test(
      '$kind malformed secure JSON is discarded and does not block issuance',
      () async {
        final account = 'corrupt-$kind';
        final store = kind == 'session'
            ? SecureAttestationPending.uploadSessions
            : kind == 'wait'
            ? SecureAttestationPending.cooldownFor(account)
            : SecureAttestationPending.rejectionFor(
                response(clock)['session_id'] as String,
              );
        FlutterSecureStorage.setMockInitialValues({
          store.storageKey: '{broken-json',
        });
        if (kind == 'rejection') await sessions.save('scope', response(clock));
        var issues = 0;
        await UploadSessionCache(
          sessions: kind == 'session' ? store : sessions,
          cooldown: kind == 'wait' ? store : waits,
          rejections: kind == 'rejection'
              ? const SecureSessionRejections()
              : rejects,
          now: () => clock,
        ).get(
          scope: 'scope',
          account: account,
          binding: upload.issued().scope.fields,
          current: () async => true,
          issue: () async {
            issues++;
            return response(clock);
          },
        );
        expect(issues, 1);
        final raw = await SecureAttestationPending.storage.read(
          key: store.storageKey,
        );
        expect(raw, isNot('{broken-json'));
      },
    );
  }
  test(
    'invalid typed cache/wait/rejection values are cleared before fresh issuance',
    () async {
      for (final kind in ['session', 'wait', 'rejection']) {
        sessions = Rows();
        waits = Rows();
        rejects = Rows();
        final store = kind == 'session'
            ? sessions
            : kind == 'wait'
            ? waits
            : rejects;
        final account = 'invalid-shape-$kind';
        final scope = kind == 'session'
            ? 'scope'
            : kind == 'wait'
            ? account
            : response(clock)['session_id'] as String;
        if (kind == 'rejection') await sessions.save('scope', response(clock));
        await store.save(
          scope,
          kind == 'wait'
              ? {'until_ms': 'broken', 'stage': 1}
              : kind == 'rejection'
              ? {'rejected': 'broken'}
              : {'upload_scope': []},
        );
        var issues = 0;
        await cache().get(
          scope: 'scope',
          account: account,
          binding: upload.issued().scope.fields,
          current: () async => true,
          issue: () async {
            issues++;
            return response(clock);
          },
        );
        expect(issues, 1, reason: kind);
      }
      await waits.save('impossible-deadline', {
        'until_ms': start.add(const Duration(days: 365)).millisecondsSinceEpoch,
        'stage': 1,
      });
      var issued = false;
      await cache().get(
        scope: 'fresh-scope',
        account: 'impossible-deadline',
        binding: upload.issued().scope.fields,
        current: () async => true,
        issue: () async {
          issued = true;
          return response(clock);
        },
      );
      expect(issued, isTrue);
    },
  );
  test(
    'newly issued and cached sessions survive a cache write failure',
    () async {
      final broken = FaultRows()..failWrite = true;
      var issues = 0;
      final c = UploadSessionCache(
        sessions: broken,
        cooldown: waits,
        rejections: rejects,
        now: () => clock,
      );
      Future<Map<String, Object?>> lookup() => c.get(
        scope: 'scope',
        account: 'write-failed',
        binding: upload.issued().scope.fields,
        current: () async => true,
        issue: () async {
          issues++;
          return response(clock);
        },
      );
      expect((await lookup())['session_id'], response(clock)['session_id']);
      expect(issues, 1);
      broken.failWrite = false;
      await broken.save('scope', response(clock));
      broken.failWrite = true;
      await lookup();
      expect(issues, 1);
    },
  );
  test(
    'failed wait writes retain 90s then one-hour stage across instances in this execution',
    () async {
      final broken = FaultRows()..failWrite = true;
      const account = 'wait-write-failed';
      var issues = 0;
      Future<void> lookup({bool success = false}) async {
        await UploadSessionCache(
          sessions: sessions,
          cooldown: broken,
          rejections: rejects,
          now: () => clock,
        ).get(
          scope: 'scope-$issues',
          account: account,
          binding: upload.issued().scope.fields,
          current: () async => true,
          issue: () async {
            issues++;
            if (!success) {
              throw const SessionRateLimited(retryAfter: Duration(seconds: 30));
            }
            return response(clock);
          },
        );
      }

      await expectLater(lookup(), throwsA(isA<AttestationExchangeFailure>()));
      clock = start.add(const Duration(seconds: 89));
      await expectLater(lookup(), throwsA(isA<AttestationExchangeFailure>()));
      expect(issues, 1);
      clock = start.add(const Duration(seconds: 90));
      await expectLater(
        lookup(),
        throwsA(
          isA<AttestationExchangeFailure>().having(
            (e) => e.retryAfter.inSeconds,
            'hour',
            3600,
          ),
        ),
      );
      clock = start.add(const Duration(seconds: 3689));
      await expectLater(lookup(), throwsA(isA<AttestationExchangeFailure>()));
      expect(issues, 2);
      clock = start.add(const Duration(seconds: 3690));
      await lookup(success: true);
      expect(issues, 3);
      // Even the failed persistence of a successful reset must override stale state in memory.
      await expectLater(
        lookup(),
        throwsA(
          isA<AttestationExchangeFailure>().having(
            (e) => e.retryAfter.inSeconds,
            'reset to 90s',
            90,
          ),
        ),
      );
    },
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
    'first session 429 waits 90s without internal retries; success resets stage',
    () async {
      peer.limited = true;
      await expectLater(run(), throwsA(isA<AttestationExchangeFailure>()));
      final until = waits.values['account']!['until_ms'];
      expect(waits.values['account']!['stage'], 1);
      for (final seconds in [0, 30, 60, 89]) {
        clock = start.add(Duration(seconds: seconds));
        await expectLater(
          run(scope: 'changed-$seconds'),
          throwsA(isA<AttestationExchangeFailure>()),
        );
        expect(waits.values['account']!['until_ms'], until);
      }
      expect([peer.nonces, provider.tokens, peer.sessions], [1, 1, 1]);
      clock = start.add(const Duration(seconds: 90));
      peer.limited = false;
      await run();
      expect([peer.nonces, provider.tokens, peer.sessions], [2, 2, 2]);
      expect(waits.values['account'], {'until_ms': 0, 'stage': 0});
      peer.limited = true;
      await expectLater(
        run(scope: 'new-binding'),
        throwsA(isA<AttestationExchangeFailure>()),
      );
      expect(waits.values['account'], {
        'until_ms': start
            .add(const Duration(seconds: 180))
            .millisecondsSinceEpoch,
        'stage': 1,
      });
    },
  );
  test(
    'second 429 after 90s escalates to one hour across new cache instances',
    () async {
      peer.limited = true;
      await expectLater(run(), throwsA(isA<AttestationExchangeFailure>()));
      clock = start.add(const Duration(seconds: 90));
      await expectLater(
        run(scope: 'after-restart'),
        throwsA(isA<AttestationExchangeFailure>()),
      );
      final until = start
          .add(const Duration(seconds: 90, hours: 1))
          .millisecondsSinceEpoch;
      expect(waits.values['account'], {'until_ms': until, 'stage': 2});
      for (final seconds in [91, 120, 3600, 3689]) {
        clock = start.add(Duration(seconds: seconds));
        await expectLater(
          run(scope: 'wake-$seconds'),
          throwsA(isA<AttestationExchangeFailure>()),
        );
        expect(waits.values['account']!['until_ms'], until);
      }
      expect([peer.nonces, provider.tokens, peer.sessions], [2, 2, 2]);
      clock = start.add(const Duration(seconds: 3690));
      peer.limited = false;
      await run();
      expect(peer.sessions, 3);
      expect(waits.values['account']!['stage'], 0);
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
  test('nonce 429 does not install the session wait', () async {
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
  test(
    'HTTP session denial persists an id-specific marker without deleting newer cache',
    () async {
      const currentId = '22222222-2222-4222-8222-222222222222';
      const oldId = '11111111-1111-4111-8111-111111111111';
      await SecureAttestationPending.uploadSessions.save(
        'scope',
        response(clock, id: currentId),
      );
      final sink = MockClient(
        (_) async => http.Response(
          jsonEncode({
            'error': {'code': 'upload_session_required', 'retryable': false},
          }),
          401,
        ),
      );
      final api = V3Http(
        origin: 'https://example.test',
        publicKey: 'synthetic',
        client: sink,
        token: ({String? rejected}) async => 'synthetic',
        current: () async => true,
      );
      await expectLater(
        api.post('community-ingest-v3/campaign/reconcile', {
          'protocol': 3,
          'session_id': oldId,
          'request_id': '33333333-3333-4333-8333-333333333333',
        }),
        throwsA(isA<V3Failure>()),
      );
      expect(await SecureAttestationPending.rejectionFor(oldId).load(oldId), {
        'rejected': true,
      });
      final saved =
          await UploadSessionCache(
            sessions: SecureAttestationPending.uploadSessions,
            cooldown: waits,
            rejections: const SecureSessionRejections(),
            now: () => clock,
          ).get(
            scope: 'scope',
            account: 'account',
            binding: upload.issued().scope.fields,
            current: () async => true,
            issue: () async => throw StateError('late denial reissued'),
          );
      expect(saved['session_id'], currentId);
    },
  );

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
        'until_ms': start
            .add(const Duration(seconds: 90))
            .millisecondsSinceEpoch,
        'stage': 1,
      });
      expect(
        await Isolate.run(() => isolateRead(path, limited: true)),
        'rate_limited:90',
      );
      expect(
        await Isolate.run(
          () => isolateRead(path, limited: true, seconds: 90, retry: true),
        ),
        'rate_limited:3600',
      );
      expect((await DiskRows(path, 'wait').load('account'))!['stage'], 2);
      expect(
        await Isolate.run(() => isolateRead(path, limited: true, seconds: 120)),
        'rate_limited:3570',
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
