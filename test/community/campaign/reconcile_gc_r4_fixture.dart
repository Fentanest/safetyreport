import '../../support/algorithm_sql_runner.dart';
import 'dart:convert';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:safetyreport/community/campaign/manifest.dart';
import 'package:safetyreport/community/campaign/reconcile_gc.dart';
import 'package:safetyreport/community/campaign/reconcile_model.dart';
import 'package:safetyreport/community/campaign/reconcile_gc_receipts.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/source_queue.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'package:safetyreport/community/attestation/session_contract.dart';
import 'reconcile_test_support.dart' as s;
import '../v3/upload_test.dart' as u;

const localId = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
const k = '33333333-3333-4333-8333-333333333331';
const itemId = '99999999-9999-4999-8999-999999999991';

class AuthorizedGuard implements ReconcileUnitGuard {
  AuthorizedGuard(this.expected);
  final String expected;
  @override
  Future<bool> valid(dynamic tx) async {
    final rows = await tx.query('test_maintenance_authority');
    return rows.length == 1 &&
        rows.single['scope'] == expected &&
        rows.single['owner'] == '11111111-1111-4111-8111-111111111111' &&
        rows.single['generation'] == 1 &&
        rows.single['phase'] == 'stable' &&
        rows.single['unit_active'] == 1;
  }
}

String digest(String value) => sha256.convert(utf8.encode(value)).toString();

class Scene {
  late s.Harness h;
  late String scope, q, identity;
  late Map<String, Object?> input, qb;
  String? e2;
  bool normal = false;
  var now = s.t0;
  SqlV3State get state => SqlV3State(h.db, scope);
  Future<void> open({
    bool certified = true,
    bool normalProof = false,
    bool barrier = false,
    String local = localId,
  }) async {
    normal = normalProof;
    s.testLocalId = local;
    s.testDatasetKey = 'd' * 64;
    h = await s.Harness.create();
    scope = v3StateScope(owner: s.accountId, dataset: 'd' * 64, local: local);
    q = '${s.accountId}/${'d' * 64}/$local';
    await state.initialize();
    await h.db.execute(
      'CREATE TABLE test_maintenance_authority(scope TEXT,owner TEXT,generation INTEGER,phase TEXT,unit_active INTEGER)',
    );
    await h.db.insert('test_maintenance_authority', {
      'scope': scope,
      'owner': s.accountId,
      'generation': 1,
      'phase': 'stable',
      'unit_active': 1,
    });
    input = u.input('rep-1');
    final raw = (input['raw'] as Map)['sha256'] as String,
        supp = input['supplement_sha256'] as String;
    identity = v3SourceIdentity(
      sourceId: 'rep-1',
      state: 'ready',
      rawSha256: raw,
      supplementSha256: supp,
    );
    final items = [
      CampaignItem(
        sourceReportKey: v3SourceKey('rep-1'),
        rawSha256: raw,
        supplementSha256: supp,
        contentRevision: 1,
        state: 'candidate',
        exclusionReason: null,
      ),
    ];
    final fix = await h.start(items: items);
    if (certified) {
      h.transport.handler = (_) async =>
          h.accountComplete(fix, device: h.deviceComplete(fix, items));
      await h.step();
    }
    if (normalProof) {
      final api = u.Api()..receiptState = 'published';
      final session = IssuedUploadSession.fromJson({
        'protocol': 3,
        'purpose': 'upload',
        'session_id': s.sessionScope['session_id'],
        'key_id': s.sessionScope['key_id'],
        'account_id': s.accountId,
        'policy_version': 'test',
        'issued_at': '2026-11-02T12:00:00Z',
        'renew_after': '2026-11-02T12:50:00Z',
        'expires_at': '2026-11-02T13:00:00Z',
        'upload_scope': {
          'account_id': s.accountId,
          'dataset_key': 'd' * 64,
          'connection_id': s.bindConn,
          'consent_grant_id': s.bindGrant,
          'consent_epoch': 1,
          'writer_epoch': 1,
          'policy_version': 'test',
        },
      });
      var seq = 0;
      final upload = V3Upload(
        api: api,
        state: state,
        session: () async => session,
        sequence: (_) async => ++seq,
        sign: (_) async => Uint8List.fromList(s.fakeDer([])),
        current: () async => true,
        runId: () async => s.runId,
        now: () => now,
      );
      final binding = {
        'connection_id': s.bindConn,
        'consent_grant_id': s.bindGrant,
        'writer_epoch': 1,
      };
      await upload.run(
        inputs: [input],
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: 'd' * 64,
        accountId: s.accountId,
        binding: binding,
      );
      await upload.run(
        inputs: [],
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: 'd' * 64,
        accountId: s.accountId,
        binding: binding,
      );
      e2 =
          ((api.sent.first['events'] as List).single as Map)['event_id']
              as String;
    }
    final event = <String, Object?>{
      ...input,
      'event_id': k,
      'source_revision': 1,
      'writer_epoch': 1,
    };
    qb = {
      'protocol': 3,
      'contract': 'community-ingest-v3',
      'request_id': '77777777-7777-4777-8777-777777777779',
      'purpose': 'upload',
      ...s.sessionScope,
      'account_id': s.accountId,
      'dataset_key': 'd' * 64,
      'connection_id': s.bindConn,
      'consent_grant_id': s.bindGrant,
      'consent_epoch': 1,
      'writer_epoch': 1,
      'sequence': 1,
      'run_id': s.runId,
      'events': [event],
      'signature': base64Url
          .encode(List<int>.filled(64, 1))
          .replaceAll('=', ''),
    };
    await quarantineEntry(
      state,
      keyId: k,
      body: qb,
      cachedAck: {'protocol': 3},
      reason: 'synthetic',
      sourceReportId: 'rep-1',
      rawSha256: raw,
      supplementSha256: supp,
      connectionId: s.bindConn,
      consentGrantId: s.bindGrant,
      writerEpoch: 1,
      quarantinedAtMs: now.millisecondsSinceEpoch,
    );
    final intents = await state.entries('qintent:'),
        guards = await state.entries('qguard:');
    await repairQuarantined(state, k);
    if (barrier) {
      for (final e in {...intents, ...guards}.entries) {
        await state.write(e.key, e.value);
      }
    }
  }

  Future<void> mutate(
    String key,
    void Function(Map<String, Object?>) change,
  ) async {
    final row = (await state.read(key))!;
    change(row);
    await state.write(key, row);
  }

  Future<void> putRaw(String key, String value) => h.db.update(
    'v3_client_state',
    {'value': value},
    where: 'scope=? AND key=?',
    whereArgs: [scope, key],
  );
  Future<String> rawValue(String key) async =>
      (await h.db.query(
            'v3_client_state',
            where: 'scope=? AND key=?',
            whereArgs: [scope, key],
          )).single['value']
          as String;
  ReconcileGc gc({bool gate = true}) => ReconcileGc(
      writeRunner: algorithmSqlRunner((h.store).db),
    store: h.store,
    clock: () => now,
    normalEvidence: normal ? const V3ReceiptGcEvidence() : null,
    chdispGate: gate
        ? (tx, sc, id) async {
            // Explicit trusted disposition provider for this exact test payload.
            final rows = await tx.query(
              'v3_client_state',
              where: 'scope=? AND key=?',
              whereArgs: [sc, 'qack:$id'],
            );
            return sc == scope &&
                id == k &&
                rows.length == 1 &&
                digest(rows.single['value'] as String) ==
                    digest(jsonEncode({'protocol': 3}));
          }
        : null,
  );
  Future<(int, int)> collect({bool gate = true, bool authorized = true}) async {
    await gc(gate: gate).recordReopen(guard: AuthorizedGuard(scope));
    final a = authorized
        ? await gc(gate: gate).gcStep(
            guard: AuthorizedGuard(scope),
            budgetTime: const Duration(minutes: 1),
          )
        : await gc(gate: gate).gcStep(budgetTime: const Duration(minutes: 1));
    now = now.add(const Duration(days: 15));
    await h.reopen();
    await gc(gate: gate).recordReopen(guard: AuthorizedGuard(scope));
    final b = authorized
        ? await gc(gate: gate).gcStep(
            guard: AuthorizedGuard(scope),
            budgetTime: const Duration(minutes: 1),
          )
        : await gc(gate: gate).gcStep(budgetTime: const Duration(minutes: 1));
    return (a.recorded, b.deleted);
  }

  Future<void> addRef({
    bool delivered = false,
    bool wrongTracking = false,
    bool queueMismatch = false,
  }) async {
    final suffix = '${v3Hash(q)}:$itemId';
    final link = {
      'scope': q,
      'item_id': itemId,
      'identity': identity,
      'source_id': 'rep-1',
      'state': 'ready',
      'event_id': k,
      'source_revision': 1,
    };
    await state.write('intent_item:$suffix', link);
    await state.write('settlement:$suffix', {
      'scope': q,
      'item_id': itemId,
      'identity': identity,
      'source_id': 'rep-1',
      'state': 'ready',
      'event_id': k,
      'kind': delivered ? 'delivered' : 'quarantinedDurable',
      'reference': (delivered ? 'tracking:' : 'quarantined:') + k,
    });
    if (delivered) {
      final event = ((qb['events'] as List).single as Map)
          .cast<String, Object?>();
      final trEvent = jsonDecode(jsonEncode(event)) as Map;
      if (wrongTracking) (trEvent['raw'] as Map)['sha256'] = 'f' * 64;
      final content = {
        'source_report_key': v3SourceKey('rep-1'),
        'raw_sha256': (input['raw'] as Map)['sha256'],
        'supplement_sha256': input['supplement_sha256'],
        'content_revision': 1,
      };
      await state.write('tracking:$k', {
        'event_id': k,
        'event': trEvent,
        'request_id': qb['request_id'],
        'request_digest': v3HashForRequest(qb),
        'account_id': s.accountId,
        'dataset_key': 'd' * 64,
        'binding': {
          'connection_id': s.bindConn,
          'consent_grant_id': s.bindGrant,
          'writer_epoch': 1,
        },
        'purpose': 'upload',
        'head_namespace': '',
        'ack': {
          'protocol': 3,
          'request_id': qb['request_id'],
          'request_digest': v3HashForRequest(qb),
          'results': [
            {
              'event_id': k,
              'status': 'stored',
              'durable': true,
              'attested': true,
              'receipt_id': '88888888-8888-4888-8888-888888888889',
              'content': content,
            },
          ],
        },
      });
    }
    if (queueMismatch) {
      final queue = V3SourceQueue(h.db, q, current: (_) async => true);
      await queue.initialize();
      await h.db.insert('v3_source_queue', {
        'scope': q,
        'item_id': itemId,
        'source_id': 'rep-1',
        'identity': 'f' * 64,
        'source_state': 'ready',
        'delivery': 'pending',
      });
    }
  }

  Future<void> close() async {
    await h.dispose();
    s.testLocalId = 'local-1';
    s.testDatasetKey = 'd' * 64;
  }
}
