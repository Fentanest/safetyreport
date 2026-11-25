// 결함 A 회귀 시험: 같은 설치에서 공유 중 DB 복원 뒤에도 capture origin 이
// 새 dataset 을 따라가야 한다. 수정 전에는 LocalCaptureDraft.beforeFetch 가
// local_capture_origin_unavailable 로 실패해 동기화·공유가 전면 중단됐다.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:safetyreport/community/capture/local_capture_draft.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:safetyreport/services/local_database_exchange.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/capture_origin_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('beforeFetch still resolves the known grant after restore publish',
      () async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    SharedPreferences.setMockInitialValues({'sharing_selected_v1': true});
    final dir = await Directory.systemTemp.createTemp('sr_restore_origin_');
    addTearDown(() async {
      try {
        await CommunityStore.closeForTest('${dir.path}/community.db');
      } catch (_) {}
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });
    final store = await CommunityStore.open(
      scopeRoot: '${dir.path}/community.db.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    const owner = 'aaaaaaaa-1111-4111-8111-aaaaaaaaaaaa';
    const grant = 'bbbbbbbb-2222-4222-8222-bbbbbbbbbbbb';
    await store.setMeta('db_incarnation', 'incarnation-1');
    final before = await store.localDatasetId();
    await seedCaptureOrigin(
      store: store,
      scope: ShareUploadScope(
        projectNamespace: 'ns-test',
        ownerId: owner,
        datasetKey: 'dataset-1',
        localDatasetId: before,
        consentGrantId: grant,
      ),
      contributorFingerprint: normalContributor(owner),
    );

    // 제품 순서: 복원 = publish(reason restore) + 개인 DB 교체 커밋.
    final destination = File('${dir.path}/personal.db')
      ..writeAsStringSync('old-file');
    final prepared = File('${dir.path}/prepared.db')
      ..writeAsStringSync('new-file');
    await LocalDatabaseExchange.publish(
      destination: destination.path,
      prepared: prepared.path,
      reason: 'restore',
      store: store,
      commit: () async {
        await File(prepared.path).copy(destination.path);
      },
    );
    final after = await store.localDatasetId();
    expect(after, isNot(equals(before)));

    // 복원 직후 첫 동기화 순서: beforeFetch 가 공유 grant 를 그대로 살린다.
    final sharing = SharingStatusService(store: store);
    final moved = await sharing.readLocalCaptureOrigin(
      currentLocalDatasetId: after,
    );
    expect(moved.isKnownGrant, isTrue);
    LocalCaptureDraft draft;
    try {
      draft = await LocalCaptureDraft.beforeFetch(
        sharing: sharing,
        store: store,
        projectNamespace: 'ns-test',
      );
    } on CaptureStoreUnavailable {
      fail('복원 뒤 첫 동기화가 local_capture_origin_unavailable 로 막히면 안 된다');
    }
    expect(draft.hasKnownGrant, isTrue);
  });
}
