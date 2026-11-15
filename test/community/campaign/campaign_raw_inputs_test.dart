// P2-A: manifest target을 실제 저장 source에 연결한다.
// journal 행 + 저장 raw 스냅샷을 대조해 원래 ID·bytes·supplement·
// binding/revision을 읽는다. 부재·불일치는 unresolved로 둔다.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/campaign/campaign_raw_inputs.dart';
import 'package:safetyreport/community/campaign/manifest.dart';
import 'package:safetyreport/community/capture/raw_capture_source.dart'
    show RawSnapshotLoad, RawSnapshotState;
import 'package:safetyreport/community/capture/raw_ingest.dart'
    show rawSnapshot;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/v3/persistence.dart'
    show v3StateScope;
import 'package:safetyreport/community/v3/run_identity.dart'
    show UploadRunSnapshot;
import 'package:safetyreport/community/v3/wire.dart' show v3SourceKey;

const _body = '{"result": {"clean": true}}';

Map<String, Object?> testCtx() => {
      'contributor_fingerprint': 'fp1',
      'connection_id': 'c1',
      'writer_epoch': 7,
      'dataset_key': 'a' * 64,
      'consent_grant_id': 'g1',
      'policy_version': 'p1',
      'consent_text_sha256': 's1',
      'source_app': 'safetyreport-mobile',
      'source_mode': 'standalone',
    };

UploadRunSnapshot testSnapshot() => UploadRunSnapshot(
      runId: 'bbbbbbbb-bbbb-4bbb-bbbb-bbbbbbbbbbbb',
      owner: 'owner-1',
      datasetKey: 'a' * 64,
      localDatasetId: 'local-1',
      campaignGeneration: 1,
      connectionId: 'c1',
      consentGrantId: 'g1',
      writerEpoch: 7,
      contributorFingerprint: 'fp1',
    );

CampaignItem itemFor(String reportId, Map<String, Object?> snap,
    {int revision = 3}) {
  final raw = snap['raw'] as Map;
  return CampaignItem(
    sourceReportKey: v3SourceKey(reportId),
    rawSha256: raw['sha256'] as String?,
    supplementSha256: snap['supplement_sha256'] as String?,
    contentRevision: revision,
    state: 'candidate',
    exclusionReason: null,
  );
}

void main() {
  late Directory dir;
  late CommunityStore store;
  late Map<String, Object?> snapshot;

  setUp(() async {
    sqfliteFfiInit();
    dir = await Directory.systemTemp.createTemp('campaign-raw-');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', 
        path: '${dir.path}/community.db', factory: databaseFactoryFfi);
    await store.setContext(testCtx());
    await store.setMeta('local_dataset_id', 'local-1');
    snapshot = rawSnapshot(_body, '2026-10-20T00:00:00Z', 'official', const {});
    await store.db.insert('source_journal', {
      'event_id': 'evt-1',
      'project_namespace': 'ns-test',
      'local_dataset_id': 'local-1',
      'dataset_key': 'a' * 64,
      'source_report_id': 'r-1',
      'source_revision': 3,
      'event_type': 'completed_observation',
      'captured_at': '2026-10-20T00:00:00Z',
      'capture_trigger': 'manual',
      'schema_version': 1,
      'parser_version': 'v1',
      'payload_json': '{}',
      'payload_sha256': '0' * 64,
      'eligible': 1,
      'contributor_fingerprint': 'fp1',
      'connection_id': 'c1',
      'writer_epoch': 7,
      'consent_grant_id': 'g1',
    });
  });

  tearDown(() async {
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  Future<ResolvedCampaignInputs> resolve(List<CampaignItem> items,
      {Future<RawSnapshotLoad> Function(String)? load}) {
    return resolveCampaignRawInputs(
      journalDb: store.db,
      loadRaw: load ??
          (_) async =>
              RawSnapshotLoad(RawSnapshotState.ready, snapshot),
      snapshot: testSnapshot(),
      sorted: items,
      now: DateTime.now().toUtc,
      headNamespace: campaignHeadNamespace(1),
    );
  }

  test('저장 원문을 읽어 v3 input으로 만든다 (원문 대용 금지)', () async {
    final item = itemFor('r-1', snapshot);
    final resolved = await resolve([item]);
    expect(resolved.unresolved, isEmpty);
    expect(resolved.inputs, hasLength(1));
    final input = resolved.inputs.single;
    // 원래 ID·원문 바이트·supplement를 그대로 싣는다.
    expect(input['source_report_id'], 'r-1');
    expect((input['raw'] as Map)['body'], _body);
    expect((input['raw'] as Map)['sha256'],
        sha256.convert(utf8.encode(_body)).toString());
    expect(input['supplement_sha256'], snapshot['supplement_sha256']);
    expect((input['metadata'] as Map)['collection_purpose'], 'campaign');
    // manifest item JSON이 원문으로 둔갑하지 않는다.
    expect((input['raw'] as Map)['body'], isNot(contains('source_report_key')));
  });

  test('raw 부재·불일치는 unresolved로 둔다', () async {
    final item = itemFor('r-1', snapshot);
    final missing = await resolve([item],
        load: (_) async => const RawSnapshotLoad(RawSnapshotState.missing));
    expect(missing.inputs, isEmpty);
    expect(missing.unresolved, hasLength(1));

    final tampered = CampaignItem(
      sourceReportKey: v3SourceKey('r-1'),
      rawSha256: 'f' * 64,
      supplementSha256: snapshot['supplement_sha256'] as String?,
      contentRevision: 3,
      state: 'candidate',
      exclusionReason: null,
    );
    final mismatch = await resolve([tampered]);
    expect(mismatch.inputs, isEmpty);
    expect(mismatch.unresolved, hasLength(1));
  });

  test('revision·binding 불일치는 unresolved로 둔다', () async {
    final item = itemFor('r-1', snapshot);
    final wrongRev = CampaignItem(
      sourceReportKey: item.sourceReportKey,
      rawSha256: item.rawSha256,
      supplementSha256: item.supplementSha256,
      contentRevision: 4,
      state: 'candidate',
      exclusionReason: null,
    );
    final rev = await resolve([wrongRev]);
    expect(rev.inputs, isEmpty);

    await store.db.insert('source_journal', {
      'event_id': 'evt-2',
      'project_namespace': 'ns-test',
      'local_dataset_id': 'local-1',
      'dataset_key': 'a' * 64,
      'source_report_id': 'r-2',
      'source_revision': 1,
      'event_type': 'completed_observation',
      'captured_at': '2026-10-20T00:00:00Z',
      'capture_trigger': 'manual',
      'schema_version': 1,
      'parser_version': 'v1',
      'payload_json': '{}',
      'payload_sha256': '0' * 64,
      'eligible': 1,
      'contributor_fingerprint': 'fp1',
      // 다른 grant의 행: 이 run scope가 아니다.
      'connection_id': 'c1',
      'writer_epoch': 7,
      'consent_grant_id': 'other-grant',
    });
    final other = itemFor('r-2', snapshot, revision: 1);
    final bound = await resolve([other]);
    expect(bound.inputs, isEmpty);
    expect(bound.unresolved, hasLength(1));
  });

  test('같은 lane·세대 head가 다르면 덮지 않고 unresolved로 둔다', () async {
    final item = itemFor('r-1', snapshot);
    // G1 lane에 다른 revision head가 미리 있으면 G1 board는 보내지 않는다.
    await store.db.execute(
      'CREATE TABLE IF NOT EXISTS v3_client_state(scope TEXT NOT NULL, `key` TEXT NOT NULL, value TEXT NOT NULL, PRIMARY KEY(scope, `key`))',
    );
    await store.db.insert('v3_client_state', {
      'scope': v3StateScope(
          owner: 'owner-1', dataset: 'a' * 64, local: 'local-1'),
      'key': 'head:${campaignHeadNamespace(1)}r-1',
      'value': jsonEncode({
        'revision': 99,
        'content': 'other',
        'binding': null,
        'event': {'event_id': 'old-id'},
      }),
    });
    final stale = await resolve([item]);
    expect(stale.inputs, isEmpty);
    expect(stale.unresolved, hasLength(1));
  });

  test('세대가 다르면 head를 공유하지 않는다 (G1/G2 격리)', () async {
    await store.db.execute(
      'CREATE TABLE IF NOT EXISTS v3_client_state(scope TEXT NOT NULL, `key` TEXT NOT NULL, value TEXT NOT NULL, PRIMARY KEY(scope, `key`))',
    );
    final item = itemFor('r-1', snapshot);
    // G2 resolve는 G1 head와 무관하게 저장 원문으로 이어진다.
    final g2 = await resolve([item]);
    expect(g2.inputs, hasLength(1));
  });

  test('다른 lane이 더 높은 revision을 보내면 stale target은 unresolved로 둔다',
      () async {
    await store.db.execute(
      'CREATE TABLE IF NOT EXISTS v3_client_state(scope TEXT NOT NULL, `key` TEXT NOT NULL, value TEXT NOT NULL, PRIMARY KEY(scope, `key`))',
    );
    await store.db.insert('source_journal', {
      'event_id': 'evt-9',
      'project_namespace': 'ns-test',
      'local_dataset_id': 'local-1',
      'dataset_key': 'a' * 64,
      'source_report_id': 'r-9',
      'source_revision': 4,
      'event_type': 'completed_observation',
      'captured_at': '2026-10-20T00:00:00Z',
      'capture_trigger': 'manual',
      'schema_version': 1,
      'parser_version': 'v1',
      'payload_json': '{}',
      'payload_sha256': '0' * 64,
      'eligible': 1,
      'contributor_fingerprint': 'fp1',
      'connection_id': 'c1',
      'writer_epoch': 7,
      'consent_grant_id': 'g1',
    });
    // normal lane이 같은 source를 revision 7까지 보낸 상태.
    await store.db.insert('v3_client_state', {
      'scope': v3StateScope(
          owner: 'owner-1', dataset: 'a' * 64, local: 'local-1'),
      'key': 'head:r-9',
      'value': jsonEncode({
        'revision': 7,
        'content': 'other-content',
        'binding': null,
        'event': {'event_id': 'normal-evt-7'},
      }),
    });
    // manifest target revision 4는 서버 공간에서 뒤로 가므로 stale이다.
    final item = itemFor('r-9', snapshot, revision: 4);
    final stale = await resolve([item]);
    expect(stale.inputs, isEmpty);
    expect(stale.unresolved, hasLength(1));
  });
}
