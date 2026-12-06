// 계정 전환·명시 삭제 시 타인/삭제 기록 미재공유 — emergency_offline_test.dart
// 'account switch and explicit deletion never reshare...'의 이식.
// 옛 수단(ConsentCatchup.reshareMissing)은 d3ce2091에서 삭제됐다. 요구(2026-09-28
// 계정 규칙: 타 계정 행은 후보가 아니며, 삭제된 행도 후보가 아니다)는 유지 제품
// `reshareCandidates`(capture/reshare.dart)가 같은 값으로 지킨다.
// 실제 SQLite + 실제 제품 객체, 옛 가짜 없음.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/capture/reshare.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  late Directory dir;
  late CommunityStore store;

  setUp(() async {
    sqfliteFfiInit();
    dir = await Directory.systemTemp.createTemp('reshare-guard-');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    await store.setMeta('local_dataset_id', 'local');
    await store.db.insert('context', {
      'id': 1,
      'state': 'active',
      'contributor_fingerprint': 'fp1',
      'connection_id': '11111111-1111-4111-8111-111111111111',
      'writer_epoch': 1,
      'dataset_key': 'ds1',
      'consent_grant_id': 'grant-1',
      'policy_version': '2026-09-28.1',
    });
    await store.db.insert('source_journal', {
      'event_id': 'e-old-1',
      'project_namespace': 'ns1',
      'local_dataset_id': 'local',
      'dataset_key': 'ds1',
      'source_report_id': 'OLD',
      'source_revision': 1,
      'event_type': 'completed_observation',
      'captured_at': '2026-10-21T00:00:00Z',
      'capture_trigger': 'realtime',
      'schema_version': 1,
      'parser_version': 'mobile-v3-1',
      'payload_json': '{"fixture":"old"}',
      'payload_sha256': 'a' * 64,
      'eligible': 1,
      'personal_save_state': 'saved',
      'consent_grant_id': 'grant-1',
      'connection_id': '11111111-1111-4111-8111-111111111111',
      'contributor_fingerprint': 'fp1',
      'writer_epoch': 1,
    });
  });
  tearDown(() async {
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  test('own eligible row is a reshare candidate', () async {
    expect(await reshareCandidates(store: store), 1);
  });

  // 이슈 156 결함 A: 완료(rev 1)→취하(rev 2) 뒤 재공유는 구 완료 행이 아니라
  // 최신(비완료) 행을 발급해야 한다.
  test('reshare uses the latest row even after completing -> withdrawn', () async {
    Future<void> insert(
      int revision,
      String eventId,
      String sha,
      int eligible,
      String payload,
    ) => store.db.insert('source_journal', {
      'event_id': eventId,
      'project_namespace': 'ns1',
      'local_dataset_id': 'local',
      'dataset_key': 'ds1',
      'source_report_id': 'SW',
      'source_revision': revision,
      'event_type': 'completed_observation',
      'captured_at': '2026-10-21T00:00:00Z',
      'capture_trigger': 'realtime',
      'schema_version': 1,
      'parser_version': 'mobile-v3-1',
      'payload_json': payload,
      'payload_sha256': sha,
      'eligible': eligible,
      'personal_save_state': 'saved',
      'consent_grant_id': 'grant-1',
      'connection_id': '11111111-1111-4111-8111-111111111111',
      'contributor_fingerprint': 'fp1',
      'writer_epoch': 1,
    });

    await insert(10, 'sw-complete', 'b' * 64, 1, '{"status":"accepted"}');
    await insert(11, 'sw-withdrawn', 'c' * 64, 0, '{"status":"withdrawn"}');
    await store.setMeta('next_revision', '12');

    expect(await reshareCandidates(store: store), 2);
    final issued = await issueReshare('SW', store: store);
    expect(issued, isNotNull);
    final row = (await store.db.query(
      'source_journal',
      where: 'event_id=?',
      whereArgs: [issued],
    )).single;
    expect(row['payload_json'], '{"status":"withdrawn"}');
    expect(row['payload_sha256'], 'c' * 64);
    expect(row['eligible'], 0);
    expect(row['event_type'], 'reshare');
    final latest = (await store.db.query(
      'report_latest',
      where: 'source_report_id=?',
      whereArgs: ['SW'],
    )).single;
    expect(latest['event_id'], issued);
    expect(latest['eligible'], 0);
  });

  test('foreign account rows are never reshare candidates', () async {
    // 다른 계정으로 전환: 이전 계정의 적격·미차단 행이 있어도 후보 0.
    await store.db.update(
      'context',
      {
        'contributor_fingerprint': 'different-account',
        'connection_id': '22222222-2222-4222-8222-222222222222',
        'consent_grant_id': 'new',
      },
      where: 'id=1',
    );
    expect(await reshareCandidates(store: store), 0);
  });

  test('explicitly deleted rows are never reshare candidates', () async {
    // 같은 계정이어도 사용자가 지운 기록은 후보가 아니다.
    await store.db.update(
      'source_journal',
      {'blocked_reason': 'deleted_by_user'},
      where: 'event_id=?',
      whereArgs: ['e-old-1'],
    );
    expect(await reshareCandidates(store: store), 0);
  });
}
