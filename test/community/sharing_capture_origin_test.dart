// 로컬 관측 근거: DB 행 기반, HTTP 0. 값으로 단언한다.
// 1 미선택 → none, 2 버튼만 → none, 3 동의 확정 → knownGrant(재시작 뒤에도),
// 4 철회 → none, 5 읽기 실패 → unavailable(none 아님),
// 6 관측 도중 철회 → recheck none, 7 연결만 갱신 → 원 grant 유지,
// 8 재동의 새 grant → 옛 origin recheck none, 9 상충 식별자 → unavailable.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

ShareUploadScope _scope({
  String grant = 'grant-1',
  String owner = 'owner-1',
  String dataset = 'dataset-1',
  String local = 'local-1',
}) => ShareUploadScope(
  projectNamespace: 'ns-test',
  ownerId: owner,
  datasetKey: dataset,
  localDatasetId: local,
  consentGrantId: grant,
);

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory dir;
  late CommunityStore store;
  late SharingStatusService service;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('capture-origin-');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    service = SharingStatusService(store: store);
  });

  tearDown(() async {
    try {
      await CommunityStore.closeForTest('${dir.path}/community.db');
    } catch (_) {}
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  Future<void> record({
    String grant = 'grant-1',
    String contributor = 'fp-1',
  }) =>
      recordLocalCaptureOrigin(
        store: store,
        scope: _scope(grant: grant),
        contributorFingerprint: contributor,
      );

  test('scope owner is the server user id, not the session fingerprint', () async {
    // 계약: ShareUploadScope.ownerId는 서버 사용자 UUID다. 지문(hash)을
    // 넣으면 job·origin·native owner가 전부 어긋난다.
    final scope = await buildShareUploadScope(
      store: store,
      projectNamespace: 'ns-test',
      sessionOwnerId: () async => 'user-uuid-1',
      datasetKey: 'dataset-1',
      consentGrantId: () => 'grant-1',
      localDatasetId: 'local-1',
    );
    expect(scope, isNotNull);
    expect(scope!.ownerId, 'user-uuid-1');
    expect(scope.ownerId, isNot('fp-32hex'));
  });

  test('unreadable owner id makes no scope (never faked)', () async {
    expect(
      await buildShareUploadScope(
        store: store,
        projectNamespace: 'ns-test',
        sessionOwnerId: () async => null,
        datasetKey: 'dataset-1',
        consentGrantId: () => 'grant-1',
        localDatasetId: 'local-1',
      ),
      isNull,
    );
    expect(
      await buildShareUploadScope(
        store: store,
        projectNamespace: 'ns-test',
        sessionOwnerId: () async => '',
        datasetKey: 'dataset-1',
        consentGrantId: () => 'grant-1',
        localDatasetId: 'local-1',
      ),
      isNull,
    );
  });

  test('re-record after revocation keeps a higher revision', () async {
    await record();
    final first = await service.readLocalCaptureOrigin();
    expect(first.revocationRevision, 0);
    await bumpSharingRevocation(store: store);
    expect(await service.readLocalCaptureOrigin(), const LocalCaptureOrigin.none());
    await record();
    final second = await service.readLocalCaptureOrigin();
    expect(second.isKnownGrant, isTrue);
    // 철회를 거쳤으므로 처음 고정한 (G, 0)과 같아지면 안 된다.
    expect(second.revocationRevision, greaterThanOrEqualTo(1));
    expect(
      await service.recheckLocalCaptureOrigin(first),
      const LocalCaptureOrigin.none(),
    );
  });

  test('corrupt row never resets to zero (reads fail visibly; revocation still lands)', () async {
    // P2-5: 읽기 실패는 0으로 추정하지 않고 예외로 드러낸다.
    await store.db.insert('meta', {
      'key': localCaptureOriginMetaKey,
      'value': '{broken',
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    await expectLater(
      readStoredRevocationRevision(store.db),
      throwsStateError,
    );
    await expectLater(
      recordLocalCaptureOrigin(store: store, scope: _scope()),
      throwsStateError,
    );
    // P2-17: 철회는 깨진 행 때문에 멈추지 않는다 — 그래도 0으로 되돌리지 않고, 지금까지의
    // 어떤 값보다 큰 revision(시각 ms)으로 남긴다.
    final at = DateTime.utc(2026, 11, 15, 5);
    await bumpSharingRevocation(store: store, now: () => at);
    final rev = await readStoredRevocationRevision(store.db);
    expect(rev, isNot(0));
    expect(rev, at.millisecondsSinceEpoch);
  });

  test('grant-less row reads none, key-less row reads unavailable', () async {
    // P3-2: grant 없음 + revision 있음 = 툼스톤(none). 키 자체 없음({} 파손)은
    // unavailable이다(읽기 실패가 none으로 떨어지지 않는다).
    await store.db.insert('meta', {
      'key': localCaptureOriginMetaKey,
      'value': '{"revocation_revision": 3}',
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    expect(
      await service.readLocalCaptureOrigin(),
      const LocalCaptureOrigin.none(),
    );
    expect(await readStoredRevocationRevision(store.db), 3);
    await store.db.insert('meta', {
      'key': localCaptureOriginMetaKey,
      'value': '{}',
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    expect(
      await service.readLocalCaptureOrigin(),
      const LocalCaptureOrigin.unavailable(),
    );
  });

  test('two bumps reach revision 2 and the tombstone stays none', () async {
    await record();
    await bumpSharingRevocation(store: store);
    await bumpSharingRevocation(store: store);
    expect(await service.readLocalCaptureOrigin(), const LocalCaptureOrigin.none());
    await record();
    final origin = await service.readLocalCaptureOrigin();
    expect(origin.isKnownGrant, isTrue);
    expect(origin.revocationRevision, 2);
  });

  test('fresh store reads none', () async {
    expect(await service.readLocalCaptureOrigin(), const LocalCaptureOrigin.none());
    expect(
      await service.recheckLocalCaptureOrigin(const LocalCaptureOrigin.none()),
      const LocalCaptureOrigin.none(),
    );
  });

  test('selection alone stays none', () async {
    await service.markSharingSelected();
    expect(await service.isSharingActive(), isFalse);
    expect(
      await service.readLocalCaptureOrigin(),
      const LocalCaptureOrigin.none(),
    );
  });

  test('final consent records a known grant that survives restart', () async {
    await record();
    var origin = await service.readLocalCaptureOrigin();
    expect(origin.kind, LocalCaptureOriginKind.knownGrant);
    expect(origin.consentGrantId, 'grant-1');
    expect(origin.ownerId, 'owner-1');
    expect(origin.revocationRevision, 0);
    await CommunityStore.closeForTest('${dir.path}/community.db');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    service = SharingStatusService(store: store);
    origin = await service.readLocalCaptureOrigin();
    expect(origin.kind, LocalCaptureOriginKind.knownGrant);
    expect(origin.consentGrantId, 'grant-1');
  });

  test('revocation turns reads and rechecks to none', () async {
    await record();
    final pinned = await service.readLocalCaptureOrigin();
    expect(pinned.isKnownGrant, isTrue);
    await bumpSharingRevocation(store: store);
    expect(
      await service.readLocalCaptureOrigin(),
      const LocalCaptureOrigin.none(),
    );
    expect(
      await service.recheckLocalCaptureOrigin(pinned),
      const LocalCaptureOrigin.none(),
    );
  });

  test('corrupt row reads unavailable, not none', () async {
    await store.db.insert('meta', {
      'key': localCaptureOriginMetaKey,
      'value': '{broken',
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    final origin = await service.readLocalCaptureOrigin();
    expect(origin.kind, LocalCaptureOriginKind.unavailable);
    expect(origin, isNot(const LocalCaptureOrigin.none()));
    expect(
      await service.recheckLocalCaptureOrigin(
        const LocalCaptureOrigin.unavailable(),
      ),
      const LocalCaptureOrigin.unavailable(),
    );
  });

  test('connection-only refresh keeps the original grant', () async {
    await record();
    final pinned = await service.readLocalCaptureOrigin();
    // 연결·epoch만 바뀌었다(grant·owner·DB·rev 동일).
    await store.db.update(
      'meta',
      {
        'value': jsonEncode({
          ...(jsonDecode(
                (await store.meta(localCaptureOriginMetaKey))!,
              )
              as Map<String, Object?>),
          'connection_id': 'conn-2',
          'writer_epoch': 5,
        }),
      },
      where: 'key=?',
      whereArgs: [localCaptureOriginMetaKey],
    );
    final checked = await service.recheckLocalCaptureOrigin(pinned);
    expect(checked.isKnownGrant, isTrue);
    expect(checked.consentGrantId, 'grant-1');
  });

  test('re-consent with a new grant invalidates the old origin', () async {
    await record();
    final old = await service.readLocalCaptureOrigin();
    await record(grant: 'grant-2');
    final fresh = await service.readLocalCaptureOrigin();
    expect(fresh.consentGrantId, 'grant-2');
    expect(
      await service.recheckLocalCaptureOrigin(old),
      const LocalCaptureOrigin.none(),
    );
  });

  test('conflicting identity reads unavailable', () async {
    await record();
    expect(
      await service.readLocalCaptureOrigin(currentOwnerId: 'owner-2'),
      const LocalCaptureOrigin.unavailable(),
    );
    expect(
      await service.readLocalCaptureOrigin(currentLocalDatasetId: 'other'),
      const LocalCaptureOrigin.unavailable(),
    );
    expect(
      (await service.readLocalCaptureOrigin(
        currentOwnerId: 'owner-1',
        currentLocalDatasetId: 'local-1',
      )).isKnownGrant,
      isTrue,
    );
  });

  test('recheck validates the pinned scope inside the same transaction', () async {
    await record();
    final pinned = await service.readLocalCaptureOrigin();
    await store.transaction((tx) async {
      final checked = await service.recheckLocalCaptureOrigin(
        pinned,
        executor: tx,
      );
      expect(checked.isKnownGrant, isTrue);
      await tx.insert('meta', {'key': 'probe-ok', 'value': '1'});
    });
    expect(await store.meta('probe-ok'), '1');
  });
}
