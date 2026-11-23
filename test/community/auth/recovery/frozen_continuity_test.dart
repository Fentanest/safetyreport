import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pointycastle/export.dart';
import 'package:pointycastle/asn1.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/community_store.dart'
    show communityStoreSchemaVersion;
import 'package:safetyreport/community/auth/recovery/frozen_continuity.dart';
import 'package:safetyreport/community/campaign/control/control_recovery_types.dart';
import 'package:safetyreport/community/v3/recovery_frozen_snapshot.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/wire.dart';
import '../../v3/upload_test.dart' as production;

const _recovery = '00000000-0000-4000-8000-000000000003';
Uint8List _fixed(BigInt n) => Uint8List.fromList(
  List<int>.generate(
    32,
    (i) => ((n >> ((31 - i) * 8)) & BigInt.from(255)).toInt(),
  ),
);
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final domain = ECDomainParameters('prime256v1');
  final key = <String, Object?>{
    'kty': 'EC',
    'crv': 'P-256',
    'x': base64UrlEncode(
      _fixed(domain.G.x!.toBigInteger()!),
    ).replaceAll('=', ''),
    'y': base64UrlEncode(
      _fixed(domain.G.y!.toBigInteger()!),
    ).replaceAll('=', ''),
  };
  late Directory dir;
  late Database db;
  late SqlV3State state;
  var reads = 0;
  setUp(() async {
    sqfliteFfiInit();
    FlutterSecureStorage.setMockInitialValues({});
    reads = 0;
    dir = await Directory.systemTemp.createTemp('frozen-consumer-');
    db = await databaseFactoryFfi.openDatabase('${dir.path}/existing.db');
    await db.execute('CREATE TABLE meta(key TEXT PRIMARY KEY,value TEXT)');
    await db.insert('meta', {
      'key': 'schema_version',
      'value': '$communityStoreSchemaVersion',
    });
    state = SqlV3State(db, 'other-original-scope');
    await state.initialize();
  });
  tearDown(() async {
    await db.close();
    await dir.delete(recursive: true);
  });
  Future<Map<String, Object?>> signed() async {
    final signer = ECDSASigner(SHA256Digest(), HMac(SHA256Digest(), 64))
      ..init(
        true,
        PrivateKeyParameter(ECPrivateKey(BigInt.one, domain)),
      ); // synthetic published test key only
    final result = await signV3Batch(
      v3Envelope(
        session: production.issued(),
        events: [
          {
            ...production.input(),
            'event_id': '00000000-0000-4000-8000-000000000001',
            'source_revision': 1,
          },
        ],
        sequence: 12,
        runId: 'synthetic-run',
        version: '2.7.6',
        trigger: 'realtime',
      ),
      (bytes) async {
        final sig = signer.generateSignature(bytes) as ECSignature;
        return ASN1Sequence(
          elements: [ASN1Integer(sig.r), ASN1Integer(sig.s)],
        ).encode();
      },
    );
    return result.body;
  }

  Future<ControlRecoverySequenceReply> native(
    String scope, {
    bool absentKey = false,
    int? counter = 20,
    String? fingerprint,
  }) async {
    reads++;
    return ControlRecoverySequenceReply.fromWire({
      'kind': 'controlRecoverySequence',
      'state': counter == null ? 'absent' : 'present',
      'current': counter,
      'recoveryId': _recovery,
      'scopeHash': scope,
      'keyState': absentKey ? 'absent' : 'present',
      'existingKeyId': absentKey ? null : fingerprint ?? v3Hash(key),
      'existingPublicKeyJwk': absentKey ? null : key,
    });
  }

  Future<FrozenContinuity> inspect({
    Future<ControlRecoverySequenceReply> Function(String)? read,
  }) async {
    final snapshot = await inspectRecoveryFrozenSnapshot(db);
    return inspectRecoveryFrozenContinuity(
      database: db,
      snapshot: snapshot,
      recoveryId: _recovery,
      inspectExistingSequence: read ?? native,
    );
  }

  test(
    'actual complete empty inventory has no hypothetical key read or approval',
    () async {
      final result = await inspect();
      expect(result.kind, FrozenContinuityKind.empty);
      expect(
        (result.signatures, reads, result.observedUseTraceRows),
        (0, 0, 0),
      );
    },
  );
  test(
    'remoteUnknown coherent original requires actual P256 signatures and stable original counter',
    () async {
      final body = await signed();
      await state.write(
        'batch:${(body['events'] as List).first['event_id']}',
        body,
      );
      final before = await db.query('v3_client_state');
      final result = await inspect();
      expect(
        result.snapshot.disposition,
        RecoveryFrozenDisposition.remoteUnknown,
      );
      expect(result.kind, FrozenContinuityKind.signaturesVerified);
      expect((result.signatures, reads), (1, 2));
      expect(await db.query('v3_client_state'), before);
    },
  );
  for (final mode in [
    'key_absent',
    'counter_absent',
    'counter_below',
    'bad_signature',
    'key_changed',
  ]) {
    test('nonempty original $mode cannot continue as F0 or verified', () async {
      final body = await signed();
      if (mode == 'bad_signature') {
        final bytes = base64Url.decode(
          base64Url.normalize(body['signature'] as String),
        );
        bytes[63] ^= 1;
        body['signature'] = base64UrlEncode(bytes).replaceAll('=', '');
      }
      await state.write(
        'batch:${(body['events'] as List).first['event_id']}',
        body,
      );
      final result = await inspect(
        read: (scope) async => native(
          scope,
          absentKey: mode == 'key_absent',
          counter: mode == 'counter_absent'
              ? null
              : mode == 'counter_below'
              ? 11
              : 20,
          fingerprint: mode == 'key_changed' && reads > 0 ? '0' * 64 : null,
        ),
      );
      expect(result.kind, FrozenContinuityKind.blocked);
      expect(
        result.snapshot.disposition,
        isNot(RecoveryFrozenDisposition.empty),
      );
    });
  }
  test(
    'superseded original signed body without batch is never consumed as empty',
    () async {
      final body = await signed();
      final id = (body['events'] as List).first['event_id'];
      await state.write('superseded:$id', body);
      expect(await state.read('batch:$id'), isNull);
      final result = await inspect();
      expect(
        result.snapshot.disposition,
        isNot(RecoveryFrozenDisposition.empty),
      );
      expect(result.kind, FrozenContinuityKind.signaturesVerified);
      expect(result.signatures, 1);
    },
  );
  test(
    'raw hash rejection is independent of a still valid original signature',
    () async {
      final body = await signed();
      ((body['events'] as List).first['raw'] as Map)['body'] = 'changed';
      await state.write(
        'batch:${(body['events'] as List).first['event_id']}',
        body,
      );
      final result = await inspect();
      expect(result.kind, FrozenContinuityKind.blocked);
      expect(reads, 0);
    },
  );
  test(
    'actual unsigned capture cursor is positive history, not F0 or past-bound proof',
    () async {
      await db.execute(
        'CREATE TABLE v3_source_cursor(scope TEXT PRIMARY KEY,after_id TEXT,upper_id TEXT,complete INTEGER)',
      );
      await db.insert('v3_source_cursor', {
        'scope': 'old-scope',
        'after_id': '8',
        'upper_id': '9',
        'complete': 0,
      });
      final result = await inspect();
      expect(result.observedUseTraceRows, 1);
      expect(
        result.snapshot.disposition,
        isNot(RecoveryFrozenDisposition.empty),
      );
      expect(result.kind, FrozenContinuityKind.referencesOnly);
      expect(reads, 0);
    },
  );
  test('unhandled orphan state blocks without a native key request', () async {
    await state.write('qguard:orphan', {'future': true});
    final result = await inspect();
    expect(result.kind, FrozenContinuityKind.blocked);
    expect(reads, 0);
  });
  test(
    'source replacement during readonly key observation is rejected after actual recheck',
    () async {
      final body = await signed();
      final address = 'batch:${(body['events'] as List).first['event_id']}';
      await state.write(address, body);
      final result = await inspect(
        read: (scope) async {
          if (reads == 0) {
            await state.write(address, {...body, 'request_id': 'changed'});
          }
          return native(scope);
        },
      );
      expect(result.kind, FrozenContinuityKind.blocked);
      expect(result.reason, FrozenContinuityReason.sourceChanged);
    },
  );
}
