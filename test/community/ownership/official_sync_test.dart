import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/authorized_sql.dart' as auth;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/ownership/admission.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/standalone_auto_sync_service.dart';
import 'package:safetyreport/services/standalone_pending_queue_store.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import '../../support/kakao_owner.dart';

class _Reader implements auth.AuthSessionReader {
  String owner = 'B';
  @override
  Future<auth.AuthSessionIdentity?> readIdentity() async =>
      auth.AuthSessionIdentity(owner: owner, loginInstance: '$owner-login');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useTestKakaoAccount();
  late Directory dir;
  late CommunityStore store;
  late _Reader reader;
  int lists = 0, details = 0;
  Future<void> control(String owner, bool blocked) => store.setMeta(
    ownershipUploadKey('db-sync', owner),
    jsonEncode({
      'state': blocked ? 'blocked' : 'allowed',
      'reason': blocked ? 'ownership_conflict' : null,
      'inquiry_id': blocked ? 'OB1-ABCDEFGHIJKLMNOPQRSTUVWXYZ' : null,
      'revision': blocked ? '7' : '8',
      'blocked_at': blocked ? '2026-11-03T08:00:00Z' : null,
    }),
  );
  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('ownership-official-sync-');
    await databaseFactory.setDatabasesPath(dir.path);
    store = await CommunityStore.open(
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    await store.setMeta('db_incarnation', 'db-sync');
    await store.db.execute(AuthCommitFence.schema);
    await store.db.insert('auth_authority', {
      'id': 1,
      'format_version': 1,
      'db_incarnation': 'db-sync',
      'auth_generation': 1,
      'phase': 'stable',
      'owner_id': 'B',
      'login_instance': 'B-login',
    });
    reader = _Reader();
    SyncOperationAdmission.ownershipSessionsForTest = reader;
    SyncEngine.openCommunityStoreForTest = () async => store;
    SyncEngine.projectNamespaceForTest = 'ownership-sync';
    SyncEngine.retryFileForTest = File('${dir.path}/retry.json');
    SyncEngine.backfillForTest = () async => 0;
    final db = await LocalDbService.db;
    await stampOwner(db);
    await db.insert('reports', {
      'ID': '001',
      '신고번호': 'SPP-synthetic',
      'category': 'traffic',
      '신고명': '저장된 신고',
    });
    await LocalDbService.setMeta('last_sync', '2026-10-31T10:00:00');
    await store.setMeta('sync-cursor-fixture', 'original-cursor');
    await StandalonePendingQueueStore.append(['SPP-synthetic']);
    lists = details = 0;
    StandaloneApiService.listForTest = (_, _) async {
      lists++;
      return {'totalCnt': 0, 'result': []};
    };
    StandaloneApiService.detailForTest = (_) async {
      details++;
      throw const SocketException('offline fixture');
    };
  });
  tearDown(() async {
    SyncOperationAdmission.ownershipSessionsForTest = null;
    SyncEngine.openCommunityStoreForTest = null;
    SyncEngine.projectNamespaceForTest = null;
    SyncEngine.retryFileForTest = null;
    SyncEngine.backfillForTest = null;
    StandaloneApiService.listForTest = null;
    StandaloneApiService.detailForTest = null;
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  test(
    'D220 hold blocks shared start but personal runs; engine still refuses shared entry',
    () async {
      // D220(D83 대체): 보류 중에도 개인 동기화는 돈다. 공유 run만 거절한다.
      // 엔진 층(SyncEngine.start·자동 drain)의 "보류 중 개인 수집 3건"은 전송
      // 갈래의 personal_sync_entry 시험이 실제 진입으로 지킨다. 여기서는
      // admission 층과 화면 안내 문구, 공유 진입 거부를 단언한다.
      await control('B', true);
      expect(
        await SyncOperationAdmission.runPersonal(
          () async => 'personal-ok',
          'busy',
          openStore: () async => store,
        ),
        'personal-ok',
      );
      await expectLater(
        SyncOperationAdmission.run(
          () async => 'x',
          'busy',
          openStore: () async => store,
        ),
        throwsA(
          isA<SyncAdmissionDenied>().having(
            (e) => e.reason,
            'reason',
            SyncAdmissionReason.ownershipBlocked,
          ),
        ),
      );
      expect(
        SyncAdmissionDenied.ownershipMessage,
        '공유만 보류됐어요. 운영자에게 문의해 주세요. 신고 조회·동기화는 그대로 쓸 수 있어요.',
      );
      final personal = await LocalDbService.db;
      final before = await personal.rawQuery('SELECT * FROM reports');
      final metadata = await personal.query('sync_meta');
      final shared = await store.db.rawQuery('SELECT total_changes() n');
      final result = await SyncEngine.start();
      expect(result.admissionReason, SyncAdmissionReason.ownershipBlocked);
      expect(result.errorMessage, SyncAdmissionDenied.ownershipMessage);
      final events = <SyncEvent>[];
      final sub = SyncEngine.events.listen(events.add);
      expect(
        await StandaloneAutoSyncService.drainIfPending(backgroundWorker: true),
        isFalse,
      );
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();
      expect(
        events.any((e) => e.message == SyncAdmissionDenied.ownershipMessage),
        isTrue,
      );
      expect(lists, 0);
      expect(details, 0);
      expect(SyncEngine.isRunning, isFalse);
      expect(
        await personal.rawQuery('SELECT * FROM reports'),
        before,
      ); // same query used by local viewing
      expect(await personal.query('sync_meta'), metadata);
      expect(await store.db.rawQuery('SELECT total_changes() n'), shared);
      expect(await store.meta('sync-cursor-fixture'), 'original-cursor');
      expect(
        StandalonePendingQueueStore.read(await SharedPreferences.getInstance()),
        ['SPP-synthetic'],
      );
    },
  );

  test(
    'D220 in-flight personal run is not stopped by a hold; shared run stops at a safe point',
    () async {
      // 진행 중이던 개인 owner가 소유 보류로 중단되지 않는다(공유 run은 중단).
      await control('B', false);
      Future<String> personalRun() => SyncOperationAdmission.runPersonal(
        () async {
          await SyncOperationAdmission.checkOwnership();
          await control('B', true);
          await SyncOperationAdmission.checkOwnership();
          await control('B', false);
          await SyncOperationAdmission.checkOwnership();
          return 'personal-done';
        },
        'busy',
        openStore: () async => store,
      );
      expect(await personalRun(), 'personal-done');
      await expectLater(
        SyncOperationAdmission.run(
          () async {
            await SyncOperationAdmission.checkOwnership();
            await control('B', true);
            await SyncOperationAdmission.checkOwnership();
            return 'unreached';
          },
          'busy',
          openStore: () async => store,
        ),
        throwsA(isA<StateError>()),
      );
      await control('B', false);
    },
  );

  test(
    'D83 in-flight original Future joins, existing stopRequested at safe point; release resumes same queue and last_sync',
    () async {
      await control('B', false);
      final entered = Completer<void>(), release = Completer<void>();
      StandaloneApiService.detailForTest = (_) async {
        details++;
        entered.complete();
        await release.future;
        throw const SocketException('offline fixture');
      };
      var ended = false;
      final future = StandaloneAutoSyncService.drainIfPending(
        backgroundWorker: true,
      ).whenComplete(() => ended = true);
      await entered.future;
      await control('B', true);
      expect(ended, isFalse); // no forced abort of actual HTTP future
      release.complete();
      await future;
      expect(details, 1);
      expect(
        StandalonePendingQueueStore.read(await SharedPreferences.getInstance()),
        ['SPP-synthetic'],
      );
      expect(await LocalDbService.getMeta('last_sync'), '2026-10-31T10:00:00');
      // Exercise the shared safe-point contract directly (SyncEngine.stopRequested
      // already includes Admission.cancelled); do not add an alternate stop API.
      await control('B', false);
      await SyncOperationAdmission.run(
        () async {
          expect(SyncEngine.stopRequested, isFalse);
          await control('B', true);
          await expectLater(
            SyncOperationAdmission.checkOwnership(),
            throwsStateError,
          );
          expect(SyncEngine.stopRequested, isTrue);
        },
        null,
        openStore: () async => store,
      );
      await control('B', false);
      StandaloneApiService.detailForTest = (_) async {
        details++;
        throw const SocketException('offline fixture');
      };
      await StandaloneAutoSyncService.drainIfPending(backgroundWorker: true);
      expect(details, 2); // original queue entry is retried, not replaced/reset
      expect(await LocalDbService.getMeta('last_sync'), '2026-10-31T10:00:00');
      expect(await store.meta('sync-cursor-fixture'), 'original-cursor');
    },
  );

  test(
    'D83 manual held count response stops before empty-list completion and resumes without resetting last_sync',
    () async {
      await control('B', false);
      final entered = Completer<void>(), release = Completer<void>();
      StandaloneApiService.listForTest = (_, _) async {
        lists++;
        entered.complete();
        await release.future;
        return {'totalCnt': 0, 'result': []};
      };
      var ended = false;
      final future = SyncEngine.start(
        backgroundWorker: true,
      ).whenComplete(() => ended = true);
      await entered.future;
      await control('B', true);
      expect(ended, isFalse);
      release.complete();
      final stopped = await future;
      expect(stopped.cancelled, isTrue);
      expect(lists, 1);
      expect(details, 0);
      expect(await LocalDbService.getMeta('last_sync'), '2026-10-31T10:00:00');
      await control('B', false);
      StandaloneApiService.listForTest = (_, _) async {
        lists++;
        expect(
          await LocalDbService.getMeta('last_sync'),
          '2026-10-31T10:00:00',
        );
        return {'totalCnt': 0, 'result': []};
      };
      final resumed = await SyncEngine.start(backgroundWorker: true);
      expect(resumed.failed, isFalse, reason: resumed.errorMessage);
      expect(lists, 2);
      expect(resumed.listComplete, isTrue);
      expect(
        StandalonePendingQueueStore.read(await SharedPreferences.getInstance()),
        ['SPP-synthetic'],
      );
    },
  );

  test(
    'D83 blocked B does not affect A; unknown control preserves existing local auth behavior',
    () async {
      await control('B', true);
      reader.owner = 'A';
      await store.db.update('auth_authority', {
        'owner_id': 'A',
        'login_instance': 'A-login',
        'auth_generation': 2,
      });
      await control('A', false);
      await StandaloneAutoSyncService.drainIfPending(backgroundWorker: true);
      expect(details, 1);
      await store.db.delete(
        'meta',
        where: 'key=?',
        whereArgs: [ownershipUploadKey('db-sync', 'A')],
      );
      await StandaloneAutoSyncService.drainIfPending(backgroundWorker: true);
      expect(details, 2);
      expect(
        (await store.meta(ownershipUploadKey('db-sync', 'B')))!,
        contains('blocked'),
      );
    },
  );
}
