// https://github.com/Fentanest/safetyreport-mobile/issues/20
// 실제 단건 drain·SQLite 저장·pending handoff·이력 재로드를 합성 응답으로 검증한다.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:safetyreport/community/consent_history.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/v3/normal_observation.dart'
    show normalContributor;
import 'package:safetyreport/community/gate/access_evidence.dart';
import 'package:safetyreport/community/upload/upload_background.dart';
import 'package:safetyreport/services/notification_access.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
// Test-only adapter from the existing path_provider dependency.
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:safetyreport/community/capture/capture_retry_store.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/providers/notification_history_provider.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/pending_changes_store.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/standalone_auto_sync_service.dart';
import 'package:safetyreport/services/standalone_pending_queue_store.dart';
import 'package:safetyreport/services/maintenance_service.dart'
    show PhotoBackfillResult;
import 'package:safetyreport/services/sync_engine.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../support/capture_judge.dart';
import '../community/sharing_fixture.dart' show seedBoundWriterAuthority;

const _number = 'SPP-2610-0000020';
const _id = 'DIAG20';
const _channel = MethodChannel('com.fentanest.mysafetyreport/permissions');

class _TempPaths extends PathProviderPlatform {
  _TempPaths(this.path);
  final String path;
  @override
  Future<String?> getApplicationDocumentsPath() async => path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
}

class _NoNetwork extends HttpOverrides {
  int attempts = 0;
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    attempts++;
    throw StateError('Network forbidden by fixture');
  }
}

Map<String, dynamic> _detail({
  bool complete = true,
  String text = '합성 답변',
  String answerDate = '2026-10-02',
}) => {
  'C_NO': _id,
  'STTEMNT_NO': _number,
  'C_NOW': complete ? 10 : 3,
  'C_A_TITLE': '(자동차·교통위반) 신호위반',
  'C_DATE': '2026-10-01 08:00:00',
  'C_A_CONTENTS': '본 신고는 안전신문고 앱의 자동차·교통위반 메뉴로 접수된 신고입니다\n합성 신고',
  'STSFDG_SCORE': 0,
  'answers': complete
      ? [
          {
            'C_MANAGER_TYPE_NM': '수용',
            'C_MANAGE_CONTENTS': text,
            'C_MANAGE_ORG_NAME': '시험기관',
            'C_DATE': answerDate,
          },
        ]
      : [],
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  late _NoNetwork network;
  late PathProviderPlatform originalPaths;
  late HttpOverrides? originalHttp;
  late StreamSubscription<SyncEvent> subscription;
  final events = <SyncEvent>[];
  final nativeCalls = <MethodCall>[];

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final created = await Directory.systemTemp.createTemp('sr_single_changes_');
    dir = Directory(await created.resolveSymbolicLinks());
    originalPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TempPaths(dir.path);
    await LocalDbService.closeDb();
    await databaseFactory.setDatabasesPath(dir.path);
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', 
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    SyncEngine.projectNamespaceForTest = 'diagnosis';
    SyncEngine.openCommunityStoreForTest = () async => store;
    SyncEngine.retryFileForTest = File('${dir.path}/retry.json');
    SyncEngine.backfillForTest = () async => const PhotoBackfillResult();
    nativeCalls.clear();
    events.clear();
    subscription = SyncEngine.events.listen(events.add);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          nativeCalls.add(call);
          return null;
        });
    originalHttp = HttpOverrides.current;
    network = _NoNetwork();
    HttpOverrides.global = network;
  });
  tearDown(() async {
    HttpOverrides.global = originalHttp;
    PathProviderPlatform.instance = originalPaths;
    StandaloneApiService.detailForTest = null;
    StandaloneApiService.listForTest = null;
    SyncEngine.projectNamespaceForTest = null;
    SyncEngine.openCommunityStoreForTest = null;
    SyncEngine.retryFileForTest = null;
    SyncEngine.backfillForTest = null;
    SyncEngine.localAccessAllowed = null;
    await subscription.cancel();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
    expect(network.attempts, 0);
  });

  Future<SavedDetail> save(Map<String, dynamic> detail) =>
      SyncEngine.captureAndSaveDetail(
        cNo: _id,
        item: {},
        detail: detail,
        trigger: 'realtime',
        tracker: CaptureTracker(),
        communityStore: store,
        retryFile: SyncEngine.retryFileForTest!,
        projectNamespace: 'diagnosis',
      );

  void respondWith(Map<String, dynamic> detail) {
    StandaloneApiService.detailForTest = (_) async =>
        (result: detail, envelope: {'result': detail});
  }

  Future<void> drainQueued({SharingStatusService? sharing}) async {
    expect(
      // Merge: UPLOAD's real-service caller (sharing given) keeps its shared
      // judgment; every other caller states the backfill side's explicit
      // personal-only judgment (non-null LocalCaptureJudge).
      await StandaloneAutoSyncService.drainIfPending(
        backgroundWorker: true,
        sharing: sharing ?? personalOnlyInTest,
      ),
      isTrue,
    );
  }

  Future<List<Map<String, dynamic>>> drain(
    Map<String, dynamic> detail, {
    SharingStatusService? sharing,
  }) async {
    respondWith(detail);
    await StandalonePendingQueueStore.append([_number]);
    await drainQueued(sharing: sharing);
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    expect(StandalonePendingQueueStore.read(prefs), isEmpty);
    return PendingChangesStore.readAndClear();
  }

  Future<void> expectPersistedOnce(List<Map<String, dynamic>> changes) async {
    final history = NotificationHistoryProvider();
    addTearDown(history.dispose);
    await history.recordPendingChanges(changes);
    await history.recordPendingChanges(changes);
    expect(history.items, hasLength(1));
    expect(
      history.items.single.body,
      contains('[${changes.single['change_type']}]'),
    );
    final prefs = await SharedPreferences.getInstance();
    expect(
      jsonDecode(prefs.getString(AppPrefsKeys.notificationsHistory)!) as List,
      hasLength(1),
    );
    final reloaded = NotificationHistoryProvider();
    addTearDown(reloaded.dispose);
    await reloaded.load();
    expect(reloaded.items, hasLength(1));
    await reloaded.recordPendingChanges(changes);
    expect(reloaded.items, hasLength(1));
    var notified = 0;
    reloaded.addListener(() => notified++);
    await reloaded.load();
    expect(notified, 0);
  }

  for (final code in [
    'native_CapacityWait',
    'community_blocked',
    'needs_foreground',
    'notification_scope_changed',
  ]) {
    test('문자 큐는 $code 거절에 ACK하지 않고 재시도 때 동일 신고를 확인한다', () async {
      await save(_detail(complete: false));
      const key = 'inbox.queue.native.notification.rejected-sms';
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(key, _number);
      var fetches = 0;
      StandaloneApiService.detailForTest = (_) async {
        fetches++;
        return (result: _detail(), envelope: {'result': _detail()});
      };
      expect(
        await StandaloneAutoSyncService.drainIfPending(
          backgroundWorker: true,
          sharing: personalOnlyInTest,
          validateScope: () async => throw PlatformException(code: code),
        ),
        isFalse,
      );
      expect(fetches, 0);
      await prefs.reload();
      expect(prefs.getString(key), _number);
      await drainQueued();
      expect(fetches, 1);
      expect(prefs.containsKey(key), isFalse);
    });
  }

  test('인식한 문자 알림은 계정 확인 거절 뒤에도 남고 승인 뒤 같은 항목을 처리한다', () async {
    await save(_detail(complete: false));
    const key = 'inbox.queue.native.notification.synthetic-sms';
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(key, _number);
    var allowed = false;
    var fetches = 0;
    SyncEngine.localAccessAllowed = () async => allowed;
    StandaloneApiService.detailForTest = (_) async {
      fetches++;
      return (result: _detail(), envelope: {'result': _detail()});
    };
    expect(
      await StandaloneAutoSyncService.drainIfPending(
        backgroundWorker: true,
        sharing: personalOnlyInTest,
      ),
      isFalse,
    );
    expect(fetches, 0);
    expect(prefs.getString(key), _number);
    expect(StandalonePendingQueueStore.read(prefs), [_number]);
    allowed = true;
    await drainQueued();
    expect(fetches, 1);
    expect(prefs.containsKey(key), isFalse);
    expect(StandalonePendingQueueStore.read(prefs), isEmpty);
  });

  test('동일 상세 재조회는 신고 1행과 synced_at를 유지하고 완료 신호만 보낸다', () async {
    await save(_detail());
    final before = await (await LocalDbService.db).query('reports');
    expect((await save(_detail())).saved.changed, isFalse);
    expect(await drain(_detail()), isEmpty);
    expect(await drain(_detail()), isEmpty);
    expect(await (await LocalDbService.db).query('reports'), before);
    expect(before, hasLength(1));
    expect(nativeCalls.where((c) => c.method == 'showNotification'), isEmpty);
    expect(events.where((e) => e.type == SyncEventType.done), hasLength(2));
    expect((await LocalDbService.getDetailRaw(_id))!['source'], 'notification');
  });

  test('처리변경 뒤 동일 상세 재조회는 두 번째 이력을 만들지 않는다', () async {
    await save(_detail(complete: false));
    final first = await drain(_detail());
    expect(first, hasLength(1));
    expect(first.single['change_type'], ChangeType.statusChanged);
    final stored = (await LocalDbService.getReport(_id))!;
    expect(first.single['synced_at'], stored.syncedAt);
    expect(first.single['synced_at'], isNotNull);
    expect((await save(_detail())).saved.changed, isFalse);
    expect(await drain(_detail()), isEmpty);
    await expectPersistedOnce(first);
    expect(
      nativeCalls.where((c) => c.method == 'showNotification'),
      hasLength(1),
    );
  });

  for (final field in ['처리내용', '답변일', '범칙금_과태료']) {
    test('상태 동일·$field 변경은 변경 이력으로 저장하고 재조회는 억제한다', () async {
      final baseline = await save(_detail());
      final changed = _detail(
        text: field == '범칙금_과태료'
            ? '과태료 40,000원을 부과하였습니다.'
            : field == '처리내용'
            ? '수정된 합성 답변'
            : '합성 답변',
        answerDate: field == '답변일' ? '2026-10-03' : '2026-10-02',
      );
      final changes = await drain(changed);
      expect(changes, hasLength(1));
      expect(changes.single['처리상태'], baseline.report.status);
      expect(changes.single['change_type'], ChangeType.contentChanged);
      final old = SyncEngine.reportToChangeMap(
        baseline.report,
        ChangeType.contentChanged,
      );
      expect(changes.single[field], isNot(old[field]));
      expect(
        changes.single['synced_at'],
        (await LocalDbService.getReport(_id))!.syncedAt,
      );
      expect(changes.single['synced_at'], isNotNull);
      expect((await save(changed)).saved.changed, isFalse);
      expect(await drain(changed), isEmpty);
      await expectPersistedOnce(changes);
      expect(
        nativeCalls.where((c) => c.method == 'showNotification'),
        hasLength(1),
      );
    });
  }

  test('보존 큐는 일반 동기화 뒤 새 OS 알림 없이 처리해도 이력을 늘리지 않는다', () async {
    await save(_detail(complete: false));
    await StandalonePendingQueueStore.append([_number]);
    respondWith(_detail());
    StandaloneApiService.listForTest = (_, _) async => {
      'totalCnt': 1,
      'result': [
        {'C_NO': _id},
      ],
    };
    final result = await SyncEngine.start(sharing: personalOnlyInTest);
    expect(result.failed, isFalse, reason: result.errorMessage);
    final first = await PendingChangesStore.readAndClear();
    expect(first, hasLength(1));
    expect(first.single['change_type'], ChangeType.statusChanged);
    expect(first.single['synced_at'], isNotNull);
    // 앱 복귀/재시도는 새 enqueue 없이 이미 남은 큐만 처리한다.
    await drainQueued();
    expect((await PendingChangesStore.readPending()).items, isEmpty);
    expect(
      StandalonePendingQueueStore.read(await SharedPreferences.getInstance()),
      isEmpty,
    );
    await expectPersistedOnce(first);
  });

  test('조회 실패는 큐를 보존하고 동일 상세 재시도 성공은 알림 없이 완료한다', () async {
    await save(_detail());
    await StandalonePendingQueueStore.append([_number]);
    StandaloneApiService.detailForTest = (_) async =>
        throw const SocketException('synthetic offline');
    await drainQueued();
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    expect(StandalonePendingQueueStore.read(prefs), [_number]);
    expect((await PendingChangesStore.readPending()).items, isEmpty);
    respondWith(_detail());
    await drainQueued();
    await prefs.reload();
    expect(StandalonePendingQueueStore.read(prefs), isEmpty);
    expect((await PendingChangesStore.readPending()).items, isEmpty);
    expect(nativeCalls.where((c) => c.method == 'showNotification'), isEmpty);
    expect(events.where((e) => e.type == SyncEventType.done), hasLength(2));
  });

  test('처리 중 같은 번호의 새 큐 항목은 다음 회차에 재조회하되 실제 변경 한 번만 알린다', () async {
    await save(_detail(complete: false));
    var fetches = 0;
    StandaloneApiService.detailForTest = (_) async {
      if (++fetches == 1) await StandalonePendingQueueStore.append([_number]);
      final detail = _detail();
      return (result: detail, envelope: {'result': detail});
    };
    await StandalonePendingQueueStore.append([_number]);
    await drainQueued();
    expect(fetches, 1, reason: '한 회차에 같은 신고를 두 번 확인하지 않는다');
    final changes = await PendingChangesStore.readAndClear();
    expect(changes, hasLength(1));
    expect(changes.single['change_type'], ChangeType.statusChanged);
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    expect(StandalonePendingQueueStore.read(prefs), [
      _number,
    ], reason: '새 알림은 이전 claim의 ACK로 지우지 않는다');
    await drainQueued();
    expect(fetches, 2, reason: '남겨 둔 새 알림은 다음 회차에서 확인한다');
    await prefs.reload();
    expect(StandalonePendingQueueStore.read(prefs), isEmpty);
    expect((await PendingChangesStore.readPending()).items, isEmpty);
    expect(
      nativeCalls.where((c) => c.method == 'showNotification'),
      hasLength(1),
    );
    await expectPersistedOnce(changes);
  });

  test('DB 미발견 fallback은 증분 저장 뒤 단건 재조회해도 신규 알림 한 번만 만든다', () async {
    var fetches = 0;
    StandaloneApiService.detailForTest = (_) async {
      fetches++;
      final detail = _detail();
      return (result: detail, envelope: {'result': detail});
    };
    StandaloneApiService.listForTest = (_, _) async => {
      'totalCnt': 1,
      'result': [
        {'C_NO': _id},
      ],
    };
    await StandalonePendingQueueStore.append([_number]);
    await drainQueued();
    expect(fetches, 2, reason: '증분 상세 저장 후 같은 drain의 단건 재조회');
    final changes = await PendingChangesStore.readAndClear();
    expect(changes, hasLength(1));
    expect(changes.single['change_type'], ChangeType.newReport);
    expect(await (await LocalDbService.db).query('reports'), hasLength(1));
    expect(
      StandalonePendingQueueStore.read(await SharedPreferences.getInstance()),
      isEmpty,
    );
    await expectPersistedOnce(changes);
    expect(
      nativeCalls.where((c) => c.method == 'showNotification'),
      hasLength(1),
    );
  });

  test('전체 재동기화 뒤 보존 큐의 동일 상세 조회는 변경 알림을 만들지 않는다', () async {
    await save(_detail());
    await StandalonePendingQueueStore.append([_number]);
    respondWith(_detail());
    StandaloneApiService.listForTest = (_, _) async => {
      'totalCnt': 1,
      'result': [
        {'C_NO': _id},
      ],
    };
    final result = await SyncEngine.start(
      sharing: personalOnlyInTest,
      fullSync: true,
      preserveDataset: true,
    );
    expect(result.failed, isFalse, reason: result.errorMessage);
    expect((await PendingChangesStore.readPending()).items, isEmpty);
    await drainQueued();
    expect((await PendingChangesStore.readPending()).items, isEmpty);
    expect(
      StandalonePendingQueueStore.read(await SharedPreferences.getInstance()),
      isEmpty,
    );
    expect(nativeCalls.where((c) => c.method == 'showNotification'), isEmpty);
  });

  test('단건 처리변경 뒤 일반 증분의 동일 상세 재조회도 두 번째 알림을 만들지 않는다', () async {
    await save(_detail(complete: false));
    final first = await drain(_detail());
    expect(first.single['change_type'], ChangeType.statusChanged);
    // 완료 신고도 retry 의도가 있으면 일반 증분이 실제로 상세를 다시 읽는다.
    await SyncEngine.queueCaptureRetry(_id, 'fixture_recheck');
    var fetches = 0;
    StandaloneApiService.detailForTest = (_) async {
      fetches++;
      final detail = _detail();
      return (result: detail, envelope: {'result': detail});
    };
    StandaloneApiService.listForTest = (_, _) async => {
      'totalCnt': 1,
      'result': [
        {'C_NO': _id},
      ],
    };
    final result = await SyncEngine.start(sharing: personalOnlyInTest);
    expect(result.failed, isFalse, reason: result.errorMessage);
    expect(fetches, 1);
    expect((await PendingChangesStore.readPending()).items, isEmpty);
    await expectPersistedOnce(first);
  });

  test('백그라운드 drain 중 포그라운드 drain은 겹치지 않고 변경 한 번만 발행한다', () async {
    await save(_detail(complete: false));
    final entered = Completer<void>();
    final release = Completer<void>();
    var fetches = 0;
    StandaloneApiService.detailForTest = (_) async {
      fetches++;
      entered.complete();
      await release.future;
      final detail = _detail();
      return (result: detail, envelope: {'result': detail});
    };
    await StandalonePendingQueueStore.append([_number]);
    final background = StandaloneAutoSyncService.drainIfPending(
      sharing: personalOnlyInTest,
      backgroundWorker: true,
    );
    await entered.future;
    try {
      expect(
        await StandaloneAutoSyncService.drainIfPending(
          sharing: personalOnlyInTest,
        ),
        isFalse,
      );
    } finally {
      release.complete();
      expect(await background, isTrue);
    }
    expect(fetches, 1);
    final changes = await PendingChangesStore.readAndClear();
    expect(changes, hasLength(1));
    await expectPersistedOnce(changes);
    expect(
      StandalonePendingQueueStore.read(await SharedPreferences.getInstance()),
      isEmpty,
    );
  });

  test('상태·답변일이 같은 후속 내용 변경도 각각 보존한다', () async {
    await save(_detail());
    final first = await drain(_detail(text: '첫 수정 답변'));
    expect(first.single['synced_at'], isNotNull);
    // DB 변경 시각의 정밀도는 millisecond다. 서로 다른 관측 시각을 만든다.
    await Future<void>.delayed(const Duration(milliseconds: 2));
    final second = await drain(_detail(text: '다음 수정 답변'));
    expect(second.single['change_type'], ChangeType.contentChanged);
    expect(second.single['처리상태'], first.single['처리상태']);
    expect(second.single['답변일'], first.single['답변일']);
    expect(
      NotificationHistoryProvider.changeKeyOf(second.single),
      isNot(NotificationHistoryProvider.changeKeyOf(first.single)),
    );
    final history = NotificationHistoryProvider();
    addTearDown(history.dispose);
    await history.recordPendingChanges(first);
    await history.recordPendingChanges(second);
    expect(history.items, hasLength(2));
    await history.recordPendingChanges(second);
    expect(history.items, hasLength(2));
    final reload = NotificationHistoryProvider();
    addTearDown(reload.dispose);
    await reload.load();
    expect(reload.items.map((i) => i.extraData!['처리내용']), [
      second.single['처리내용'],
      first.single['처리내용'],
    ]);
  });

  // Native sender acceptance/coalescing is covered by NotificationSenderQueueTest.
  // This boundary fixture represents distinct queue events admitted by native code;
  // The actual queue payload contains the report number, not the sender package.
  for (final secondChanged in [false, true]) {
    test('공식 앱 처리 후 카카오톡 후속 알림: 실제 변경=$secondChanged', () async {
      await save(_detail(complete: false));
      final prefs = await SharedPreferences.getInstance();
      Future<void> admittedNotification(String sender) async {
        expect(sender, isIn(['kr.go.safepeople', 'com.kakao.talk']));
        await prefs.setString(
          'inbox.queue.native.notification.fixture-$sender',
          _number,
        );
      }

      respondWith(_detail());
      await admittedNotification('kr.go.safepeople');
      await drainQueued();
      final first = await PendingChangesStore.readAndClear();
      expect(first.single['change_type'], ChangeType.statusChanged);
      final history = NotificationHistoryProvider();
      addTearDown(history.dispose);
      await history.recordPendingChanges(first);
      expect(StandalonePendingQueueStore.read(prefs), isEmpty);

      final secondDetail = _detail(text: secondChanged ? '후속 수정 답변' : '합성 답변');
      if (!secondChanged) {
        expect((await save(secondDetail)).saved.changed, isFalse);
      }
      respondWith(secondDetail);
      await admittedNotification('com.kakao.talk');
      await drainQueued();
      final second = await PendingChangesStore.readAndClear();
      await prefs.reload();
      expect(
        StandalonePendingQueueStore.read(prefs),
        isEmpty,
        reason: '카카오톡 입력도 성공 ACK',
      );
      if (secondChanged) {
        expect(second.single['change_type'], ChangeType.contentChanged);
        expect(second.single['처리내용'], contains('후속 수정 답변'));
        await history.recordPendingChanges(second);
      } else {
        expect(second, isEmpty, reason: '발신 앱만 달라진 동일 응답은 새 변경이 아니다');
      }
      expect(history.items, hasLength(secondChanged ? 2 : 1));
      expect(await (await LocalDbService.db).query('reports'), hasLength(1));
      expect(
        nativeCalls.where((c) => c.method == 'showNotification'),
        hasLength(secondChanged ? 2 : 1),
      );
      final reloaded = NotificationHistoryProvider();
      addTearDown(reloaded.dispose);
      await reloaded.load();
      expect(reloaded.items, hasLength(secondChanged ? 2 : 1));
    });
  }
  group(
    'seven-day notification collection with real personal save and queue ACK',
    () {
      late AccessBinding binding;
      late AccessEvidence evidence;
      late SharedPreferences prefs;
      late DateTime checkedAt;
      late SharingStatusService sharing;
      late String fingerprint;

      setUp(() async {
        FlutterSecureStorage.setMockInitialValues({});
        prefs = await SharedPreferences.getInstance();
        const owner = '33333333-3333-4333-8333-333333333333';
        fingerprint = normalContributor(owner);
        await prefs.setBool('sharing_selected_v1', true);
        await store.setMeta('db_incarnation', 'notification-db');
        await seedBoundWriterAuthority(store, owner: owner, login: 'same-login');
        await store.setContext({
          'contributor_fingerprint': fingerprint,
          'dataset_key': 'ds1',
          'connection_id': '55555555-5555-4555-8555-555555555555',
          'writer_epoch': 1,
          'consent_grant_id': '66666666-6666-4666-8666-666666666666',
          'policy_version': 'p1',
          'consent_text_sha256': 'synthetic',
          'source_app': 'safetyreport-mobile',
          'source_mode': 'standalone',
        });
        await store.setMeta(
          localCaptureOriginMetaKey,
          jsonEncode({
            'owner_id': owner,
            'dataset_key': 'ds1',
            'contributor_fingerprint': fingerprint,
            'grant_id': '66666666-6666-4666-8666-666666666666',
            'connection_id': '55555555-5555-4555-8555-555555555555',
            'writer_epoch': 1,
            'local_dataset_id': await store.localDatasetId(),
            'db_incarnation': 'notification-db',
            'revocation_revision': 0,
          }),
        );
        sharing = SharingStatusService(
          store: store,
          serverCheck: () async => SharingServerDecision.unknown,
        );
        checkedAt = DateTime.now().subtract(const Duration(days: 6));
        await ConsentHistory(store).event(
          fingerprint,
          'ok',
          'server-status',
          grant: '66666666-6666-4666-8666-666666666666',
          status: {
            'consent': {'state': 'active'},
            'contributor': {'status': 'active'},
          },
        );
        await ConsentHistory(
          store,
        ).markG1(fingerprint, 'member', 'ds1', successfulAt: checkedAt);
        binding = AccessBinding(
          namespace: 'diagnosis',
          owner: fingerprint,
          memberKey: 'synthetic-member',
          dataset: 'ds1',
          local: await store.localDatasetId(),
          database: 'notification-db',
          login: 'same-login',
          configuration: 0,
          context: (await store.context())!,
        );
        evidence = AccessEvidence(store, prefs);
        expect(
          await evidence.confirm(
            binding,
            await evidence.begin(),
            checkedAt,
            current: () async => true,
            uploadVerified: true,
          ),
          true,
        );
        await save(_detail(complete: false));
      });

      Future<void> authorize() async {
        final actions = <String?>[];
        final decision = await verifyNotificationAccess(
          store: store,
          prefs: prefs,
          readBinding: () async => binding,
          refresh: (observe) async {
            expect(await evidence.markStatusUnknown(await evidence.begin()), isNotNull);
            observe(
              const HeadlessObservation(
                HeadlessGate.transient,
                'http_error',
                true,
                500,
              ),
            );
            return HeadlessGate.transient;
          },
          action: (reason) async => actions.add(reason),
        );
        expect(decision.allowed, true);
        expect(
          decision.journalOnly,
          true,
          reason: 'no shared manifest can block personal saving',
        );
        expect(actions, [
          null,
        ], reason: 'no temporary-failure action push within seven days');
        await prepareNotificationJournal(store, prefs, binding);
        SyncEngine.localAccessAllowed = () async =>
            await evidence.valid(binding, DateTime.now()) != null;
      }

      test(
        'status 500 + official API healthy stores report/journal and ACKs queue without an error push',
        () async {
          await authorize();
          final before = await evidence.lastSuccess();
          final changes = await drain(_detail(), sharing: sharing);
          expect(changes, hasLength(1));
          expect(StandalonePendingQueueStore.read(prefs), isEmpty);
          expect((await LocalDbService.getReport(_id))!.result, isNotEmpty);
          final rows = await store.db.query(
            'source_journal',
            orderBy: 'source_revision DESC',
          );
          expect(rows.first['personal_save_state'], 'saved');
          expect(rows.first['contributor_fingerprint'], fingerprint);
          expect(rows.first['dataset_key'], 'ds1');
          expect(
            (await store.context())!['state'],
            'active',
            reason: 'temporary status failure preserves the same writer',
          );
          expect(
            await evidence.valid(binding, DateTime.now(), upload: true),
            isNull,
            reason: 'collection does not grant upload authority',
          );
          expect(await evidence.lastSuccess(), before);
          expect(
            nativeCalls.where(
              (c) =>
                  c.method == 'showNotification' &&
                  ((c.arguments as Map?)?['event_type']?.toString().startsWith(
                        'user_action_',
                      ) ??
                      false),
            ),
            isEmpty,
          );
        },
      );

      test(
        'official API failure preserves queue and does not emit a retry push',
        () async {
          await authorize();
          await StandalonePendingQueueStore.append([_number]);
          StandaloneApiService.detailForTest = (_) async =>
              throw const AuthTemporarilyUnavailableException('synthetic');
          await StandaloneAutoSyncService.drainIfPending(
            sharing: personalOnlyInTest,
            backgroundWorker: true,
          );
          expect(StandalonePendingQueueStore.read(prefs), isNotEmpty);
          expect(
            nativeCalls.where((c) => c.method == 'showNotification'),
            isEmpty,
          );
          expect(
            await evidence.lastSuccess(),
            checkedAt.millisecondsSinceEpoch,
          );
        },
      );

      test(
        'D185 explicit sharing denial during official fetch keeps personal write and queue ACK; shared journal zero',
        () async {
          await authorize();
          await StandalonePendingQueueStore.append([_number]);
          final before = await (await LocalDbService.db).query('reports');
          StandaloneApiService.detailForTest = (_) async {
            await evidence.reject('consent_revoked');
            return (result: _detail(), envelope: {'result': _detail()});
          };
          await StandaloneAutoSyncService.drainIfPending(
            backgroundWorker: true,
            sharing: sharing,
          );
          expect(StandalonePendingQueueStore.read(prefs), isEmpty);
          final after = await (await LocalDbService.db).query('reports');
          expect(after, hasLength(before.length));
          expect(after, isNot(before));
          expect(
            (await LocalDbService.getReport(_id))!.processContent,
            '합성 답변',
          );
          expect(await store.db.query('source_journal'), isEmpty);
          expect(await store.db.query('outbox'), isEmpty);
          expect(await evidence.valid(binding, DateTime.now()), isNull);
        },
      );
    },
  );
}
