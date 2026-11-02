// GC 시험 공용 fixture: Astra 판정기가 요구하는 완전한 타입의 격리 원본·증거를 만든다.
import 'dart:convert';
import 'package:safetyreport/community/campaign/reconcile_model.dart';
import '../v3/upload_test.dart' as upload_fixture;

import 'package:crypto/crypto.dart';
import 'package:safetyreport/community/campaign/manifest.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/source_queue.dart'
    show v3SourceIdentity;
import 'package:safetyreport/community/v3/wire.dart' show v3Hash, v3SourceKey;
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show ConflictAlgorithm;

import 'reconcile_test_support.dart';

String gcSha(String s) => sha256.convert(utf8.encode(s)).toString();

const gcK1 = '33333333-3333-4333-8333-333333333331';
const gcRawBody = '{"result":{"C_NO":"rep-1","text":"synthetic"}}';
const gcLocalId = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
final gcSuppObj = (upload_fixture.input('rep-1')['supplement'] as Map)
    .cast<String, Object?>();

/// 기본(정상) 소유 scope: harness run의 (account, dataset, UUID local).
final gcScope = v3StateScope(
  owner: accountId,
  dataset: 'd' * 64,
  local: gcLocalId,
);

CampaignItem gcItem({
  String sid = 'rep-1',
  int rev = 1,
  String body = gcRawBody,
}) => CampaignItem(
  sourceReportKey: v3SourceKey(sid),
  rawSha256: gcSha(body),
  supplementSha256: v3Hash(gcSuppObj),
  contentRevision: rev,
  state: 'candidate',
  exclusionReason: null,
);

Map<String, Object?> gcQbatch({
  String k = gcK1,
  String account = accountId,
  String dataset =
      'dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd',
  String conn = bindConn,
  String grant = bindGrant,
  int epoch = 1,
  String sid = 'rep-1',
  int rev = 1,
  String body = gcRawBody,
}) => {
  'request_id': 'r',
  'account_id': account,
  'dataset_key': dataset,
  'connection_id': conn,
  'consent_grant_id': grant,
  'writer_epoch': epoch,
  'events': [gcEvent(k: k, sid: sid, rev: rev, epoch: epoch, body: body)],
};

Map<String, Object?> gcMarker(Map<String, Object?> qb) {
  final e = (qb['events'] as List).first as Map;
  return {
    'reason': 'x',
    'source_report_id': e['source_report_id'],
    'raw_sha256': (e['raw'] as Map)['sha256'],
    'supplement_sha256': e['supplement_sha256'],
    'connection_id': qb['connection_id'],
    'consent_grant_id': qb['consent_grant_id'],
    'writer_epoch': qb['writer_epoch'],
  };
}

Map<String, Object?> gcRepair(String k, Map<String, Object?> qb) => {
  ...gcMarker(qb),
  'event_id': k,
  'requested': true,
};

Future<void> gcPut(dynamic db, String scope, String key, Object v) => db.insert(
  'v3_client_state',
  {'scope': scope, 'key': key, 'value': jsonEncode(v)},
  conflictAlgorithm: ConflictAlgorithm.replace,
);

String gcGuardKey(Map<String, Object?> qb) {
  final e = (qb['events'] as List).first as Map;
  return quarantineGuardKey(
    sourceReportId: e['source_report_id'] as String,
    rawSha256: (e['raw'] as Map)['sha256'],
    supplementSha256: e['supplement_sha256'],
    connectionId: qb['connection_id'],
    consentGrantId: qb['consent_grant_id'],
    writerEpoch: qb['writer_epoch'],
  );
}

String gcIntentKey(String k, Map<String, Object?> qb) =>
    'qintent:${gcGuardKey(qb).substring(7)}:$k';
Map<String, Object?> gcEvent({
  String k = gcK1,
  String sid = 'rep-1',
  int rev = 1,
  int epoch = 1,
  String body = gcRawBody,
}) {
  final input = upload_fixture.input(sid);
  return {
    ...input,
    'event_id': k,
    'source_revision': rev,
    'writer_epoch': epoch,
    'raw': {
      ...(input['raw'] as Map).cast<String, Object?>(),
      'body': body,
      'sha256': gcSha(body),
      'size': utf8.encode(body).length,
    },
    'supplement': gcSuppObj,
    'supplement_sha256': v3Hash(gcSuppObj),
  };
}

Future<void> gcQuarantine(
  dynamic db, {
  String scope = '',
  String k = gcK1,
  Map<String, Object?>? body,
  bool repair = true,
}) async {
  final sc = scope.isEmpty ? gcScope : scope, qb = body ?? gcQbatch(k: k);
  final m = gcMarker(qb);
  await quarantineEntry(
    SqlV3State(db, sc),
    keyId: k,
    body: qb,
    cachedAck: {'protocol': 3},
    reason: 'synthetic',
    sourceReportId: m['source_report_id'] as String,
    rawSha256: m['raw_sha256'],
    supplementSha256: m['supplement_sha256'],
    connectionId: m['connection_id'],
    consentGrantId: m['consent_grant_id'],
    writerEpoch: m['writer_epoch'],
  );
  if (repair) await gcPut(db, sc, 'repair:$k', gcRepair(k, qb));
}

/// Explicit test-only SQL maintenance authority, never a product fallback.
class GcTestGuard implements ReconcileUnitGuard {
  const GcTestGuard();
  @override
  Future<bool> valid(dynamic tx) async {
    final rows = await tx.query('test_gc_authority');
    return rows.length == 1 &&
        rows.single['scope'] == gcScope &&
        rows.single['phase'] == 'stable' &&
        rows.single['unit_active'] == 1;
  }
}

Future<Harness> gcHarness() async {
  testLocalId = gcLocalId;
  final h = await Harness.create();
  await h.db.execute(
    'CREATE TABLE test_gc_authority(scope TEXT,phase TEXT,unit_active INTEGER)',
  );
  await h.db.insert('test_gc_authority', {
    'scope': gcScope,
    'phase': 'stable',
    'unit_active': 1,
  });
  return h;
}

/// 실제 정착 경로(step)로 device certificate + cert_gc_v2를 만든다.
Future<void> gcEvidence(Harness h, List<CampaignItem> items) async {
  final cp = (await h.store.loadRun(keyOf()))!.checkpoint;
  final fix = CampaignManifestFix(
    manifestVersion: cp['manifest_version'] as String,
    totalPages: cp['total_pages'] as int,
    totalItems: cp['total_items'] as int,
    manifestSha256: cp['manifest_sha256'] as String,
    pageShas: [for (final e in cp['page_shas'] as List) '$e'],
  );
  h.transport.handler = (b) async =>
      h.accountComplete(fix, device: h.deviceComplete(fix, items));
  await h.step();
}

String gcIdentity({String sid = 'rep-1', String body = gcRawBody}) =>
    v3SourceIdentity(
      sourceId: sid,
      state: 'ready',
      rawSha256: gcSha(body),
      supplementSha256: v3Hash(gcSuppObj),
    );
