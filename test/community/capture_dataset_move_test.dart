// 수동 전체 동기화의 dataset 회전 때 저장된 origin의 local dataset id만 옮긴다.
// 같은 tx 안에서 회전과 원자적으로. 값으로 단언한다.
// 실제 DB를 쓴다(일반 async 시험).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/capture_origin_fixture.dart';

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory dir;
  late CommunityStore store;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('capture-move-');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
  });

  tearDown(() async {
    try {
      await CommunityStore.closeForTest('${dir.path}/community.db');
    } catch (_) {}
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  ShareUploadScope scope({String local = 'local-1'}) => ShareUploadScope(
    projectNamespace: 'ns-test',
    ownerId: 'user-uuid-1',
    datasetKey: 'dataset-1',
    localDatasetId: local,
    consentGrantId: 'grant-1',
  );

  Future<void> record({String local = 'local-1'}) =>
      seedCaptureOrigin(
        store: store,
        scope: scope(local: local),
        contributorFingerprint: 'fp-1',
      );

  test('move keeps grant and revision under the new local id', () async {
    await record();
    await bumpSharingRevocation(store: store);
    await record();
    final before = await SharingStatusService(
      store: store,
    ).readLocalCaptureOrigin();
    expect(before.isKnownGrant, isTrue);
    expect(before.revocationRevision, 1);

    expect(
      await moveLocalCaptureDataset(
        db: store.db,
        from: 'local-1',
        to: 'local-2',
      ),
      CaptureDatasetMoveResult.moved,
    );

    final after = await SharingStatusService(
      store: store,
    ).readLocalCaptureOrigin();
    expect(after.kind, LocalCaptureOriginKind.knownGrant);
    expect(after.consentGrantId, 'grant-1');
    expect(after.localDatasetId, 'local-2');
    expect(after.revocationRevision, 1, reason: '철회 revision 불변');
    expect(after.ownerId, 'user-uuid-1');
  });

  test('rollback of the caller tx leaves the old value', () async {
    await record();
    await expectLater(
      store.transaction((tx) async {
        expect(
          await moveLocalCaptureDataset(db: tx, from: 'local-1', to: 'local-2'),
          CaptureDatasetMoveResult.moved,
        );
        throw StateError('abort rotation');
      }),
      throwsStateError,
    );
    final origin = await SharingStatusService(
      store: store,
    ).readLocalCaptureOrigin();
    expect(origin.isKnownGrant, isTrue);
    expect(origin.localDatasetId, 'local-1');
  });

  test('tombstone and absent rows are not written', () async {
    expect(
      await moveLocalCaptureDataset(db: store.db, from: 'x', to: 'y'),
      CaptureDatasetMoveResult.absent,
    );
    await record();
    await bumpSharingRevocation(store: store);
    expect(
      await moveLocalCaptureDataset(db: store.db, from: 'local-1', to: 'y'),
      CaptureDatasetMoveResult.absent,
      reason: '툼스톤은 옮기지 않는다',
    );
    // 툼스톤 그대로: 읽기는 none, revision 보존.
    expect(
      await SharingStatusService(store: store).readLocalCaptureOrigin(),
      const LocalCaptureOrigin.none(),
    );
    expect(await readStoredRevocationRevision(store.db), 1);
  });

  test('from mismatch and corrupt rows are surfaced without writing', () async {
    await record();
    expect(
      await moveLocalCaptureDataset(db: store.db, from: 'other', to: 'local-2'),
      CaptureDatasetMoveResult.mismatch,
    );
    var origin = await SharingStatusService(
      store: store,
    ).readLocalCaptureOrigin();
    expect(origin.localDatasetId, 'local-1', reason: '쓰기 0');

    await store.db.insert('meta', {
      'key': localCaptureOriginMetaKey,
      'value': '{broken',
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    expect(
      await moveLocalCaptureDataset(db: store.db, from: 'local-1', to: 'x'),
      CaptureDatasetMoveResult.mismatch,
    );
    origin = await SharingStatusService(store: store).readLocalCaptureOrigin();
    expect(origin.kind, LocalCaptureOriginKind.unavailable);
  });

  test('fields unreadable to reads are never moved', () async {
    // (가) owner/dataset_key/db_incarnation/지문 파손 → mismatch·쓰기 0.
    // 읽기가 unavailable으로 보는 행을 옮기기가 moved로 보지 않는다.
    final brokenRows = <String, String>{
      'owner': '{"grant_id":"grant-1","owner_id":"","dataset_key":"dataset-1","local_dataset_id":"local-1","revocation_revision":0}',
      'dataset': '{"grant_id":"grant-1","owner_id":"user-uuid-1","dataset_key":"","local_dataset_id":"local-1","revocation_revision":0}',
      'incarnation': '{"grant_id":"grant-1","owner_id":"user-uuid-1","dataset_key":"dataset-1","local_dataset_id":"local-1","db_incarnation":7,"revocation_revision":0}',
      'fingerprint': '{"grant_id":"grant-1","owner_id":"user-uuid-1","dataset_key":"dataset-1","local_dataset_id":"local-1","contributor_fingerprint":9,"revocation_revision":0}',
    };
    for (final entry in brokenRows.entries) {
      await store.db.insert('meta', {
        'key': localCaptureOriginMetaKey,
        'value': entry.value,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      expect(
        await SharingStatusService(store: store).readLocalCaptureOrigin(),
        const LocalCaptureOrigin.unavailable(),
        reason: '읽기: ${entry.key} 파손',
      );
      expect(
        await moveLocalCaptureDataset(db: store.db, from: 'local-1', to: 'x'),
        CaptureDatasetMoveResult.mismatch,
        reason: '옮기기: ${entry.key} 파손',
      );
      final raw = await store.meta(localCaptureOriginMetaKey);
      expect(raw, entry.value, reason: '쓰기 0: ${entry.key}');
    }
  });

  test('null grant with broken fields is mismatch, not absent', () async {
    // (나) grant 없음 + 다른 필드 형식 위반 → mismatch.
    await store.db.insert('meta', {
      'key': localCaptureOriginMetaKey,
      'value': '{"revocation_revision":"x"}',
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    expect(
      await SharingStatusService(store: store).readLocalCaptureOrigin(),
      const LocalCaptureOrigin.unavailable(),
    );
    expect(
      await moveLocalCaptureDataset(db: store.db, from: 'local-1', to: 'x'),
      CaptureDatasetMoveResult.mismatch,
    );
  });

  test('every unreadable fixture reads unavailable and moves mismatch', () async {
    // (마) 두 판정이 갈라지지 않음.
    const fixtures = [
      '{broken',
      '123',
      '{}',
      '{"grant_id":null}',
      '{"grant_id":"grant-1"}',
      '{"grant_id":"","owner_id":"o","dataset_key":"d","local_dataset_id":"l","revocation_revision":0}',
      '{"owner_id":"o","dataset_key":"d","local_dataset_id":"l","revocation_revision":0}',
      '{"grant_id":"grant-1","owner_id":"o","dataset_key":"d","local_dataset_id":"l","revocation_revision":"0"}',
    ];
    for (final raw in fixtures) {
      await store.db.insert('meta', {
        'key': localCaptureOriginMetaKey,
        'value': raw,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      expect(
        await SharingStatusService(store: store).readLocalCaptureOrigin(),
        const LocalCaptureOrigin.unavailable(),
        reason: '읽기: $raw',
      );
      expect(
        await moveLocalCaptureDataset(db: store.db, from: 'l', to: 'x'),
        CaptureDatasetMoveResult.mismatch,
        reason: '옮기기: $raw',
      );
      expect(await store.meta(localCaptureOriginMetaKey), raw);
    }
  });
}
