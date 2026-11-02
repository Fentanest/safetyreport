// GC 시험 공용 fixture: Astra 판정기가 요구하는 완전한 타입의 격리 원본·증거를 만든다.
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:safetyreport/community/campaign/manifest.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/source_queue.dart' show v3SourceIdentity;
import 'package:safetyreport/community/v3/wire.dart' show v3Hash, v3SourceKey;
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show ConflictAlgorithm;

import 'reconcile_test_support.dart';

String gcSha(String s) => sha256.convert(utf8.encode(s)).toString();

const gcK1 = '33333333-3333-4333-8333-333333333331';
const gcRawBody = 'raw-body-1';
final gcSuppObj = <String, Object?>{'k': 'v'};

/// 기본(정상) 소유 scope: harness run의 (account, dataset, local-1).
final gcScope = v3StateScope(owner: accountId, dataset: 'd' * 64, local: 'local-1');

CampaignItem gcItem({String sid = 'rep-1', int rev = 1, String body = gcRawBody}) => CampaignItem(
    sourceReportKey: v3SourceKey(sid),
    rawSha256: gcSha(body),
    supplementSha256: v3Hash(gcSuppObj),
    contentRevision: rev,
    state: 'candidate',
    exclusionReason: null);

Map<String, Object?> gcQbatch({
  String k = gcK1,
  String account = accountId,
  String dataset = 'dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd',
  String conn = bindConn,
  String grant = bindGrant,
  int epoch = 1,
  String sid = 'rep-1',
  int rev = 1,
  String body = gcRawBody,
}) =>
    {
      'request_id': 'r',
      'account_id': account,
      'dataset_key': dataset,
      'connection_id': conn,
      'consent_grant_id': grant,
      'writer_epoch': epoch,
      'events': [
        {
          'event_id': k,
          'source_report_id': sid,
          'source_revision': rev,
          'writer_epoch': epoch,
          'raw': {'body': body, 'sha256': gcSha(body), 'size': utf8.encode(body).length},
          'supplement': gcSuppObj,
          'supplement_sha256': v3Hash(gcSuppObj),
        }
      ],
    };

Map<String, Object?> gcMarker(Map<String, Object?> qb) {
  final e = (qb['events'] as List).single as Map;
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

Map<String, Object?> gcRepair(String k, Map<String, Object?> qb) =>
    {...gcMarker(qb), 'event_id': k, 'requested': true};

Future<void> gcPut(dynamic db, String scope, String key, Object v) => db.insert(
    'v3_client_state', {'scope': scope, 'key': key, 'value': jsonEncode(v)},
    conflictAlgorithm: ConflictAlgorithm.replace);

/// 정상 격리 한 건: marker·qbatch·qack·qguard·qintent·repair.
Future<void> gcQuarantine(
  dynamic db, {
  String scope = '',
  String k = gcK1,
  Map<String, Object?>? body,
  bool repair = true,
}) async {
  final sc = scope.isEmpty ? gcScope : scope;
  final qb = body ?? gcQbatch(k: k);
  await gcPut(db, sc, 'quarantined:$k', gcMarker(qb));
  await gcPut(db, sc, 'qbatch:$k', qb);
  await gcPut(db, sc, 'qack:$k', {'protocol': 3});
  await gcPut(db, sc, 'qguard:g', {'quarantined_event_id': k});
  await gcPut(db, sc, 'qintent:g:$k', {'quarantined_event_id': k});
  if (repair) await gcPut(db, sc, 'repair:$k', gcRepair(k, qb));
}

/// 실제 정착 경로(step)로 device certificate + cert_gc_v2를 만든다.
Future<void> gcEvidence(Harness h, List<CampaignItem> items) async {
  final cp = (await h.store.loadRun(keyOf()))!.checkpoint;
  final fix = CampaignManifestFix(
      manifestVersion: cp['manifest_version'] as String,
      totalPages: cp['total_pages'] as int,
      totalItems: cp['total_items'] as int,
      manifestSha256: cp['manifest_sha256'] as String,
      pageShas: [for (final e in cp['page_shas'] as List) '$e']);
  h.transport.handler = (b) async => h.accountComplete(fix, device: h.deviceComplete(fix, items));
  await h.step();
}

String gcIdentity({String sid = 'rep-1', String body = gcRawBody}) => v3SourceIdentity(
    sourceId: sid, state: 'ready', rawSha256: gcSha(body), supplementSha256: v3Hash(gcSuppObj));
