// D185/D206/D211: old product execution is retired. These are DATA fixtures,
// constructed through production wire signing; no retired worker is called to
// create historical rows. Normal upload, original bytes and zero-consumption
// behavior are the retained requirements.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/attestation/session_contract.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'upload_test.dart' as f;

class RetiredCampaignFixture {
  late Directory dir;
  late Database db;
  late SqlV3State state;
  final api = f.Api()..receiptState = 'published';
  int signs = 0, sequences = 0, sessions = 0;
  Map<String, Object?> currentScope = {};
  String currentRun = 'cccccccc-cccc-4ccc-cccc-cccccccccccc',
      retiredManifest = 'bbbbbbbb-bbbb-4bbb-bbbb-bbbbbbbbbbbb';
  final originals = <String, Map<String, Object?>>{};
  Future<void> open() async {
    sqfliteFfiInit();
    dir = await Directory.systemTemp.createTemp('retired-v3-data-');
    db = await databaseFactoryFfi.openDatabase('${dir.path}/state.db');
    state = SqlV3State(db, 'original-scope');
    await state.initialize();
  }

  Future<void> reopen() async {
    await db.close();
    db = await databaseFactoryFfi.openDatabase('${dir.path}/state.db');
    state = SqlV3State(db, 'original-scope');
  }

  Future<void> close() async {
    await db.close();
    await dir.delete(recursive: true);
  }

  Future<void> keep(String key, Map<String, Object?> value) async {
    await state.write(key, value);
    originals[key] = (jsonDecode(jsonEncode(value)) as Map)
        .cast<String, Object?>();
  }

  Future<void> seed(
    List<String> kinds, {
    bool ack = false,
    bool loseHead = false,
    bool canonical = false,
    bool inactive = false,
    String receipt = 'published',
    bool loseReverse = false,
  }) async {
    for (var i = 0; i < kinds.length; i++) {
      final id =
              '88888888-8888-4888-8888-${(i + 1).toString().padLeft(12, '0')}',
          input = f.input('legacy-source');
      final event = {...input, 'event_id': id, 'source_revision': 21 + i};
      final signed = await signV3Batch(
        v3Envelope(
          session: f.issued(),
          events: [event],
          sequence: 1 + i,
          runId: 'aaaaaaaa-aaaa-4aaa-aaaa-aaaaaaaaaaaa',
          version: '2.7.5',
          trigger: 'recovery',
          purpose: 'campaign',
          campaignGeneration: 2,
          manifestVersion: 'bbbbbbbb-bbbb-4bbb-bbbb-bbbbbbbbbbbb',
        ),
        (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      );
      if (kinds[i] == 'batch') {
        await keep('batch:$id', signed.body);
      } else if (kinds[i] == 'renewal') {
        await keep('renewal:$id', {
          'body': signed.body,
          'code': 'upload_session_expired',
        });
      }
      if (canonical || kinds[i] == 'canonical') {
        await keep(
          'campaign_request:${signed.body['request_id']}',
          signed.body,
        );
      }
      if (!loseHead) {
        await keep('head:campaign:2:legacy-source', {
          'revision': 21 + i,
          'event': event,
        });
      }
      if (!loseReverse) {
        await keep('campaign_target_for:$id', {
          'event_id': id,
          'historical': true,
        });
      }
      if (inactive) {
        await keep('quarantined:$id', {
          'reason': 'historical-local-hold',
          'source_report_id': 'legacy-source',
        });
      }
      if (ack) {
        final value = await api.post(
          'community-ingest-v3',
          signed.body,
          compressed: true,
        );
        await keep('ack:$id', value);
        await keep('tracking:$id', {
          'purpose': 'campaign',
          'campaign_generation': 2,
          'manifest_version': signed.body['manifest_version'],
          'event': event,
          'event_id': id,
          'request_id': signed.body['request_id'],
          'request_digest': signed.digest,
          'ack': value,
          'head_namespace': 'campaign:2:',
        });
        final old =
            (await api.post('community-ingest-v3/receipts', {
                  'event_ids': [id],
                }))['results']
                as List;
        await keep('receipt:$id', {
          ...(old.single as Map).cast<String, Object?>(),
          'state': receipt,
          '_head_namespace': 'campaign:2:',
        });
        // Due is retired scheduling, not immutable ACK/receipt evidence.
        await state.write('receipt_due:$id', {'ms': 0});
      }
    }
    await state.write('rev:legacy-source', {'max': 20 + kinds.length});
    api.sent.clear();
    api.receiptBatchSizes.clear();
  }

  IssuedUploadSession get currentIssued {
    final fields = {...f.issued().scope.fields, ...currentScope};
    return IssuedUploadSession.fromJson({
      'protocol': 3,
      'purpose': 'upload',
      'session_id': '11111111-1111-4111-8111-111111111111',
      'key_id': '22222222-2222-4222-8222-222222222222',
      'account_id': fields['account_id'],
      'policy_version': fields['policy_version'],
      'issued_at': '2026-10-28T00:00:00Z',
      'renew_after': '2026-10-28T00:50:00Z',
      'expires_at': '2026-10-28T01:00:00Z',
      'upload_scope': fields,
    });
  }

  V3Upload worker({bool retired = false}) => V3Upload(
    api: api,
    state: state,
    current: () async => true,
    session: () async {
      sessions++;
      return currentIssued;
    },
    sequence: (_) async => ++sequences,
    sign: (_) async {
      signs++;
      return Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
    },
    runId: () async => currentRun,
    headNamespace: retired ? 'campaign:2:' : '',
  );
  Future<void> denied() async {
    final before = await state.entries(''),
        http = api.sent.length,
        sign = signs,
        seq = sequences,
        session = sessions;
    await expectLater(
      worker(retired: true).run(
        inputs: [f.input('legacy-source')],
        version: '2.7.6',
        trigger: 'recovery',
        datasetKey: 'a' * 64,
        purpose: 'campaign',
        campaignGeneration: 2,
        manifestVersion: retiredManifest,
      ),
      throwsA(
        isA<V3Failure>().having((e) => e.code, 'retired', 'feature_retired'),
      ),
    );
    expect(await state.entries(''), before);
    expect(api.sent.length, http);
    expect(signs, sign);
    expect(sequences, seq);
    expect(sessions, session);
  }

  Future<void> vary(String variant) async {
    if (variant == 'changed-grant') {
      currentScope = {
        'consent_grant_id': 'dddddddd-dddd-4ddd-8ddd-dddddddddddd',
      };
    }
    if (variant == 'changed-owner') {
      currentScope = {
        'account_id': 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee',
        'dataset_key': 'b' * 64,
      };
    }
    if (variant == 'new-manifest') {
      retiredManifest = 'ffffffff-ffff-4fff-8fff-ffffffffffff';
    }
    if (variant == 'new-run' || variant == 'unknown-current-run') {
      currentRun = 'dddddddd-dddd-4ddd-8ddd-dddddddddddd';
    }
    if (variant == 'superseded') {
      final old = originals.entries.firstWhere(
        (e) => e.key.startsWith('batch:'),
      );
      await keep('superseded:${old.key.substring(6)}', old.value);
      await state.remove(old.key);
      originals.remove(old.key);
    }
    if (variant == 'seeded-reopen-sequence') {
      for (var i = 0; i < 8; i++) {
        await reopen();
        await denied();
      }
    }
  }

  Future<void> normal({bool sameSource = false}) async {
    await worker().run(
      inputs: [f.input(sameSource ? 'legacy-source' : 'healthy-normal')],
      version: '2.7.6',
      trigger: 'realtime',
      datasetKey: currentIssued.scope.fields['dataset_key'] as String,
    );
  }

  Future<void> verify({bool sameSource = false}) async {
    final originalFloor =
        (await state.read('rev:legacy-source'))?['max'] as int?;
    await normal(sameSource: sameSource);
    expect(api.sent, hasLength(1));
    expect(
      api.receiptCalls,
      1,
      reason:
          'only the normal original is polled; retired receipts are not consumed',
    );
    expect(api.sent.single['purpose'], 'upload');
    expect(api.sent.single['run_id'], currentRun);
    expect(
      api.sent.single['account_id'],
      currentIssued.scope.fields['account_id'],
    );
    expect(
      api.sent.single['consent_grant_id'],
      currentIssued.scope.fields['consent_grant_id'],
    );
    final event = (api.sent.single['events'] as List).single as Map;
    expect(
      event['source_report_id'],
      sameSource ? 'legacy-source' : 'healthy-normal',
    );
    expect(
      originals.keys
          .where((key) => key.startsWith('ack:'))
          .map((key) => key.substring(4)),
      isNot(contains(event['event_id'])),
    );
    expect(signs, 1);
    expect(sequences, 1);
    expect(sessions, 1);
    if (sameSource) expect(event['source_revision'], originalFloor! + 1);
    for (final original in originals.entries) {
      expect(
        await state.read(original.key),
        original.value,
        reason: original.key,
      );
    }
    for (final original in originals.keys.where(
      (key) => key.startsWith('batch:') || key.startsWith('renewal:'),
    )) {
      final oldId = original.substring(original.indexOf(':') + 1);
      expect(await state.read('ack:$oldId'), originals['ack:$oldId']);
    }
    await reopen();
    await normal(sameSource: sameSource);
    expect(api.sent, hasLength(1));
    expect(
      api.receiptCalls,
      1,
      reason: 'reopen cannot poll retired or already completed normal evidence',
    );
    expect(signs, 1);
    expect(sequences, 1);
    expect(sessions, 1);
    for (final original in originals.entries) {
      expect(
        await state.read(original.key),
        original.value,
        reason: original.key,
      );
    }
  }
}
