import '../sharing_fixture.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/rebuild/community_rebuild.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/community/v3/run_identity.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/services/work_log.dart';

class _Gate implements CommunityGateCheck {
  @override
  Future<bool> requireFresh() async => true;
  @override
  String? get blockedState => null;
  @override
  void invalidate(String reason) {}
}

class _Tokens implements CommunityTokenSource {
  @override
  Future<CommunityTokenResult> getAccessTokenResult({String? rejected}) async =>
      const CommunityTokenResult(CommunityTokenStatus.ok, 'tok');
}

/// P2-B 재현용: requireFresh 때 저장된 context를 새 값으로 갱신한다.
class _SwitchGate implements CommunityGateCheck {
  _SwitchGate(this.store, this.next);
  final CommunityStore store;
  final Map<String, Object?> next;
  @override
  Future<bool> requireFresh() async {
    await store.setContext(next);
    return true;
  }

  @override
  String? get blockedState => null;
  @override
  void invalidate(String reason) {}
}

// P1-3: sticky v3 활성화. fetch를 주입해 [3] → 실패(null) → [1] → [] 순서로
// 실제 업로더 경로를 돌린다(stagingBranchForTest 우회 금지).
// legacy HTTP 0회 + 적재된 legacy outbox 무변화 + 활성화 레코드 생성을 단언한다.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  var legacyCalls = 0;
  final fetchScript = <Map<String, Object?>?>[];
  var fetchCalls = 0;

  Future<void> seedLegacy(int n) async {
    for (var i = 0; i < n; i++) {
      final id = 'legacy-$i';
      await store.db.insert('source_journal', {
        'event_id': id,
        'project_namespace': 'ns',
        'local_dataset_id': 'local-1',
        'dataset_key': 'd1',
        'source_report_id': 'r-$id',
        'source_revision': i + 1,
        'event_type': 'completed_observation',
        'captured_at': '2026-10-20T00:00:00Z',
        'capture_trigger': 'manual',
        'schema_version': 1,
        'parser_version': 'v1',
        'payload_json': '{}',
        'payload_sha256': 'x',
        'eligible': 1,
        'contributor_fingerprint': 'fp1',
      });
      await store.db.insert('outbox', {
        'event_id': id,
        'state': 'pending',
        'next_retry_at': '2026-01-01T00:00:00Z',
        'enqueued_trigger': 'manual',
        'enqueued_at': '2026-10-20T00:00:00Z',
      });
    }
  }

  Future<List<Map<String, Object?>>> outboxSnapshot() =>
      store.db.query('outbox', orderBy: 'event_id');

  setUp(() async {
    sqfliteFfiInit();
    SharedPreferences.setMockInitialValues({});
    // 로그인 세션을 심는다(활성화 scope owner용).
    FlutterSecureStorage.setMockInitialValues({
      'community_session_v1': jsonEncode({
        'v': 1,
        'access_token': 't',
        'refresh_token': 'r',
        'expires_at':
            (DateTime.now().millisecondsSinceEpoch ~/ 1000) + 3600,
        'user_id': 'owner-1',
        'display_name': 't',
        'has_email': false,
        'connected_at': null,
        'state': 'active',
      }),
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(WorkLog.channel, (_) async => null);
    dir = await Directory.systemTemp.createTemp('v3-sticky-');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', 
        path: '${dir.path}/community.db',
        factory: databaseFactoryFfi);
    await store.setContext({
      'contributor_fingerprint': 'fp1',
      'connection_id': 'c1',
      'writer_epoch': 7,
      'dataset_key': 'd1',
      'consent_grant_id': 'g1',
      'policy_version': 'p1',
      'consent_text_sha256': 's1',
      'source_app': 'safetyreport-mobile',
      'source_mode': 'standalone',
    });
    await store.setMeta('local_dataset_id', 'local-1');
    legacyCalls = 0;
    fetchCalls = 0;
    fetchScript.clear();
    CommunityUploader.stagingBranchForTest = null;
    CommunityUploader.fetchV3AdvertisementForTest = (_) async {
      fetchCalls++;
      return fetchScript.removeAt(0);
    };
    addTearDown(() {
      CommunityUploader.stagingBranchForTest = null;
      CommunityUploader.fetchV3AdvertisementForTest = null;
    });
  });

  tearDown(() async {
    final path = store.path;
    await store.db.close();
    await CommunityStore.closeForTest(path);
    await dir.delete(recursive: true);
  });

  CommunityUploader uploader() => CommunityUploader(sharing: AllowedSharing(),
        gate: _Gate(),
        tokens: _Tokens(),
        appMode: () async => AppMode.standalone,
        supabaseUrl: 'https://example.supabase.co',
        publishableKey: 'k',
        clientVersion: '2.7.0',
        httpClient: MockClient((_) async {
          legacyCalls++;
          return http.Response('{}', 500);
        }),
        openStore: () async => store,
        random: Random(1),
      );

  test('[3] → 실패 → [1] → []: legacy 무접촉, 적재 그대로, 활성화 유지', () async {
    await seedLegacy(3);
    final before = await outboxSnapshot();
    fetchScript.addAll([
      {'ingest': {'contracts': [3]}},
      null,
      {'ingest': {'contracts': [1]}},
      {'ingest': {'contracts': []}},
    ]);
    // P3-C: 회차마다 errorCode로 단언한다(1회차 v3 lane 진입, 2·3회차
    // capability_unavailable, 4회차 v3 lane — 모두 legacy 진입 없음).
    final codes = <String?>[];
    for (var i = 0; i < 4; i++) {
      final result = await uploader().requestCommunityUpload('manual');
      // v3 lane 진입 시도(attestation 설정이 없어 cooldown에서 멈춘다).
      expect(result.result, 'cooldown');
      codes.add(result.errorCode);
    }
    expect(codes, [
      'attestation_configuration_error',
      'capability_unavailable',
      'capability_unavailable',
      'attestation_configuration_error',
    ]);
    expect(fetchCalls, 4);
    expect(legacyCalls, 0, reason: 'legacy HTTP must never fire');
    final after = await outboxSnapshot();
    expect(jsonEncode(after), jsonEncode(before),
        reason: 'stocked legacy outbox untouched');
    final activation = await store.meta('v3_activation:owner-1/d1');
    expect(activation, isNotNull, reason: '[3] activated the scope');
  });

  test('회전 뒤 첫 실행(null fetch)도 legacy에 가지 않고 outbox를 건드리지 않는다',
      () async {
    await seedLegacy(2);
    fetchScript.addAll([
      {'ingest': {'contracts': [3]}},
    ]);
    expect((await uploader().requestCommunityUpload('manual')).result,
        'cooldown');
    expect(await store.meta('v3_activation:owner-1/d1'), isNotNull);
    // local 회전(복원): journal/outbox는 남고 local_dataset_id만 바뀐다.
    await store.rotateDataset('restore');
    expect(await store.localDatasetId(), isNot('local-1'));
    final before = await outboxSnapshot();
    fetchScript.addAll([null]);
    final result = await uploader().requestCommunityUpload('manual');
    // 소진 scope가 아니라 (owner, dataset) 기준이라 봉인이 풀리지 않는다.
    expect(result.result, 'cooldown');
    expect(result.errorCode, 'capability_unavailable');
    expect(legacyCalls, 0, reason: 'no legacy HTTP after rotation');
    expect(jsonEncode(await outboxSnapshot()), jsonEncode(before),
        reason: 'stocked legacy outbox untouched after rotation');
  });

  test('owner 전환 뒤에도 이전 owner의 봉인 outbox를 건드리지 않는다(P2-A)',
      () async {
    await seedLegacy(2);
    fetchScript.addAll([
      {'ingest': {'contracts': [3]}},
    ]);
    expect((await uploader().requestCommunityUpload('manual')).result,
        'cooldown');
    expect(await store.meta('v3_activation:owner-1/d1'), isNotNull);
    // owner-2로 로그인 전환 + 새 dataset. d1 봉인(fp1)과 activation은 남는다.
    FlutterSecureStorage.setMockInitialValues({
      'community_session_v1': jsonEncode({
        'v': 1,
        'access_token': 't2',
        'refresh_token': 'r2',
        'expires_at':
            (DateTime.now().millisecondsSinceEpoch ~/ 1000) + 3600,
        'user_id': 'owner-2',
        'display_name': 't2',
        'has_email': false,
        'connected_at': null,
        'state': 'active',
      }),
    });
    await store.rotateDataset('official_account_change');
    await store.setContext({
      'contributor_fingerprint': 'fp2',
      'connection_id': 'c2',
      'writer_epoch': 7,
      'dataset_key': 'd2',
      'consent_grant_id': 'g2',
      'policy_version': 'p1',
      'consent_text_sha256': 's1',
      'source_app': 'safetyreport-mobile',
      'source_mode': 'standalone',
    });
    final before = await outboxSnapshot();
    fetchScript.addAll([null]);
    final result = await uploader().requestCommunityUpload('manual');
    // 새 owner/dataset은 미활성이지만 이전 봉인 행은 legacy가 건드리지 않는다.
    // (봉인은 현재 세션이 아니라 각 행의 원래 귀속으로 판정한다.)
    expect(legacyCalls, 0, reason: 'no legacy HTTP to sealed rows');
    expect(jsonEncode(await outboxSnapshot()), jsonEncode(before),
        reason: 'previous owner sealed outbox untouched after owner switch');
    expect(result.result, 'no_pending');
    // 새 owner/dataset 미활성 정책 유지: d2 봉인은 생기지 않는다.
    expect(await store.meta('v3_activation:owner-2/d2'), isNull);
  });

  test('gate가 context를 갱신해도 결과·envelope id는 갱신 뒤 scope다(P2-B)',
      () async {
    // gate 전 d1 스냅샷의 keyed id와 gate 후 d2의 keyed id는 다르다.
    final beforeCtx = {
      'contributor_fingerprint': 'fp1',
      'connection_id': 'c1',
      'writer_epoch': 7,
      'dataset_key': 'd1',
      'consent_grant_id': 'g1',
      'policy_version': 'p1',
      'consent_text_sha256': 's1',
      'source_app': 'safetyreport-mobile',
      'source_mode': 'standalone',
    };
    final before = await resolveUploadRunId(
        store: store, context: beforeCtx, owner: 'owner-1');
    final afterCtx = {
      'contributor_fingerprint': 'fp2',
      'connection_id': 'c2',
      'writer_epoch': 7,
      'dataset_key': 'd2',
      'consent_grant_id': 'g2',
      'policy_version': 'p1',
      'consent_text_sha256': 's1',
      'source_app': 'safetyreport-mobile',
      'source_mode': 'standalone',
    };
    fetchScript.addAll([null]);
    final up = CommunityUploader(sharing: AllowedSharing(),
      gate: _SwitchGate(store, afterCtx),
      tokens: _Tokens(),
      appMode: () async => AppMode.standalone,
      supabaseUrl: 'https://example.supabase.co',
      publishableKey: 'k',
      clientVersion: '2.7.0',
      httpClient: MockClient((_) async {
        legacyCalls++;
        return http.Response('{}', 500);
      }),
      openStore: () async => store,
      random: Random(1),
    );
    final result = await up.requestCommunityUpload('manual');
    // d2는 미활성이라 legacy 실행이지만, 결과 id는 gate 후 context의 keyed다.
    final expected = await resolveUploadRunId(
        store: store, context: afterCtx, owner: 'owner-1');
    expect(result.runId, expected);
    expect(result.runId, isNot(before));
    expect(result.runIdKeyed, isTrue);
  });

  test('dataset 없는 context는 keyed 아님을 표시한다(P2-B)', () async {
    await store.setContext({
      'contributor_fingerprint': 'fp1',
      'connection_id': 'c1',
      'writer_epoch': 7,
      'consent_grant_id': 'g1',
      'policy_version': 'p1',
      'consent_text_sha256': 's1',
      'source_app': 'safetyreport-mobile',
      'source_mode': 'standalone',
    });
    fetchScript.addAll([null]);
    final result = await uploader().requestCommunityUpload('manual');
    // keyed를 만들 수 없어 임의 UUID를 고정한다 — 조용히 넘기지 않고 표시한다.
    expect(result.runIdKeyed, isFalse);
  });

  test('활성화 전 []이면 v3가 아니라 legacy 경로를 탄다(활성화 없음)', () async {
    await seedLegacy(1);
    fetchScript.addAll([
      {'ingest': {'contracts': []}},
    ]);
    final r = await uploader().requestCommunityUpload('manual');
    // v3 lane은 attestation 설정이 없어 cooldown에서 멈춘다. legacy 경로는
    // 그 코드가 나올 수 없으므로, cooldown 아님 = legacy lane을 탄 것이다.
    // (적재 1건은 legacy lane의 조회 조건을 다 갖추지 못해 no_pending이다.)
    expect(r.result, 'no_pending');
    expect(await store.meta('v3_activation:owner-1/d1'), isNull);
  });

  test('dataset 변경 뒤 legacy 실행이 봉인 outbox를 건드리지 않는다(P2-A)',
      () async {
    await seedLegacy(2);
    fetchScript.addAll([
      {'ingest': {'contracts': [3]}},
    ]);
    expect((await uploader().requestCommunityUpload('manual')).result,
        'cooldown');
    expect(await store.meta('v3_activation:owner-1/d1'), isNotNull);
    // 공식 계정·연결 전환: local 회전 + 새 dataset context. d1 봉인은 남는다.
    await store.rotateDataset('official_account_change');
    await store.setContext({
      'contributor_fingerprint': 'fp1',
      'connection_id': 'c2',
      'writer_epoch': 7,
      'dataset_key': 'd2',
      'consent_grant_id': 'g2',
      'policy_version': 'p1',
      'consent_text_sha256': 's1',
      'source_app': 'safetyreport-mobile',
      'source_mode': 'standalone',
    });
    final before = await outboxSnapshot();
    // d2는 미활성이므로 legacy 경로를 탄다. 봉인된 d1 행은 복구·정리·선택
    // 어디에서도 바뀌지 않아야 한다.
    fetchScript.addAll([null]);
    final result = await uploader().requestCommunityUpload('manual');
    expect(legacyCalls, 0, reason: 'no legacy HTTP to sealed rows');
    expect(jsonEncode(await outboxSnapshot()), jsonEncode(before),
        reason: 'sealed legacy outbox untouched after dataset change');
    expect(result.result, 'no_pending');
  });

  test('dataset NULL 행은 fp 봉인이 있어도 legacy 대상이다(P2-A NULL)',
      () async {
    await seedLegacy(1);
    // dataset 귀속을 알 수 없는 행: namespace만 실제 값, 나머지는 현 귀속과 일치.
    final ns = projectNamespace('https://example.supabase.co');
    await store.db.insert('source_journal', {
      'event_id': 'legacy-null',
      'project_namespace': ns,
      'local_dataset_id': 'local-1',
      'dataset_key': null,
      'source_report_id': 'r-null',
      'source_revision': 99,
      'event_type': 'completed_observation',
      'captured_at': '2026-10-20T00:00:00Z',
      'capture_trigger': 'manual',
      'schema_version': 1,
      'parser_version': 'v1',
      'payload_json': '{}',
      'payload_sha256': 'x',
      'eligible': 1,
      'contributor_fingerprint': 'fp1',
      'connection_id': 'c1',
      'writer_epoch': 7,
      'consent_grant_id': 'g1',
    });
    await store.db.insert('outbox', {
      'event_id': 'legacy-null',
      'state': 'pending',
      'next_retry_at': '2026-01-01T00:00:00Z',
      'enqueued_trigger': 'manual',
      'enqueued_at': '2026-10-20T00:00:00Z',
    });
    fetchScript.addAll([
      {'ingest': {'contracts': [3]}},
    ]);
    expect((await uploader().requestCommunityUpload('manual')).result,
        'cooldown');
    // d2로 전환(미활성). d1(fp1) 봉인은 남는다.
    await store.rotateDataset('official_account_change');
    await store.setContext({
      'contributor_fingerprint': 'fp1',
      'connection_id': 'c1',
      'writer_epoch': 7,
      'dataset_key': 'd2',
      'consent_grant_id': 'g1',
      'policy_version': 'p1',
      'consent_text_sha256': 's1',
      'source_app': 'safetyreport-mobile',
      'source_mode': 'standalone',
    });
    // NULL 행은 봉인 판정 불가 → due·선택에 보여야 한다(영구 대기 금지).
    expect(await uploader().nextDueAt(), isNotNull);
    fetchScript.addAll([null]);
    await uploader().requestCommunityUpload('manual');
    expect(legacyCalls, greaterThan(0),
        reason: 'NULL-dataset row must stay selectable');
    // d1 봉인 행은 그대로다.
    final d1 = await store.db
        .query('outbox', where: 'event_id=?', whereArgs: ['legacy-0']);
    expect(d1.single['state'], 'pending');
  });

  test('dataset NULL 행은 구형 dataset-wide 봉인에서도 legacy 대상이다(P2-A NULL)',
      () async {
    final ns = projectNamespace('https://example.supabase.co');
    await store.db.insert('source_journal', {
      'event_id': 'legacy-null',
      'project_namespace': ns,
      'local_dataset_id': 'local-1',
      'dataset_key': null,
      'source_report_id': 'r-null',
      'source_revision': 99,
      'event_type': 'completed_observation',
      'captured_at': '2026-10-20T00:00:00Z',
      'capture_trigger': 'manual',
      'schema_version': 1,
      'parser_version': 'v1',
      'payload_json': '{}',
      'payload_sha256': 'x',
      'eligible': 1,
      'contributor_fingerprint': 'fp1',
      'connection_id': 'c1',
      'writer_epoch': 7,
      'consent_grant_id': 'g1',
    });
    await store.db.insert('outbox', {
      'event_id': 'legacy-null',
      'state': 'pending',
      'next_retry_at': '2026-01-01T00:00:00Z',
      'enqueued_trigger': 'manual',
      'enqueued_at': '2026-10-20T00:00:00Z',
    });
    // 지문 없는 구형 봉인값(d1 dataset-wide).
    await store.setMeta('v3_activation:owner-1/d1',
        jsonEncode({'since': '2026-11-01T00:00:00Z'}));
    await store.setContext({
      'contributor_fingerprint': 'fp1',
      'connection_id': 'c1',
      'writer_epoch': 7,
      'dataset_key': 'd2',
      'consent_grant_id': 'g1',
      'policy_version': 'p1',
      'consent_text_sha256': 's1',
      'source_app': 'safetyreport-mobile',
      'source_mode': 'standalone',
    });
    expect(await uploader().nextDueAt(), isNotNull);
    fetchScript.addAll([null]);
    await uploader().requestCommunityUpload('manual');
    expect(legacyCalls, greaterThan(0),
        reason: 'NULL-dataset row must stay selectable under legacy seal');
  });

  test('광고 대기 중 full resync 회전은 고정 id와 새 scope를 섞지 않는다(누적 P2-A)',
      () async {
    // 검수자 재현(local_rotation_test.dart "ASTRA full resync during
    // advertisement keeps run id scope valid")을 저장소 시험으로 옮김.
    // 광고 fetch seam에서 실제 rotateForFullResync를 호출한 뒤 [3] 반환.
    final ctx = (await store.activeContext())!;
    final oldLocal = await store.localDatasetId();
    final oldKey = await resolveUploadRunId(
        store: store, context: ctx, owner: 'owner-1');
    CommunityUploader.fetchV3AdvertisementForTest = (_) async {
      await CommunityRebuild.rotateForFullResync(store,
          sourceNamespace: 'synthetic-source');
      return {
        'ingest': {
          'contracts': [3]
        }
      };
    };
    final result = await uploader().requestCommunityUpload('manual');
    final local = await store.localDatasetId();
    final key = await resolveUploadRunId(
        store: store,
        context: (await store.activeContext())!,
        owner: 'owner-1');
    expect(local, isNot(oldLocal));
    final fenced = result.errorCode == 'context_mismatch' ||
        result.errorCode == 'context_changed' ||
        result.errorCode == 'scope_changed';
    expect(fenced || result.runId == key, isTrue,
        reason:
            'must reject changed local scope or pin the id for the local scope actually used by runtime');
    if (fenced) {
      expect(result.runId, oldKey);
      expect(key, isNot(oldKey));
    }
  });
}
