import 'package:safetyreport/community/capture/local_capture_draft.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/services/maintenance_service.dart';
// 아이폰의 공식 연결 실패가 대기 목록 확인의 결과 안내에 정해진 문구로 남고, 다음 신고로 넘어가지 않으며
// 대기 목록이 그대로인지 확인한다. 합성 응답·실제 SQLite만 쓴다(pending_queue_skip_test 와 같은 틀).
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
// Test-only adapter from the existing path_provider dependency.
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:safetyreport/community/capture/capture_retry_store.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/official_ios_transport.dart';
import 'package:safetyreport/services/safepeople_client_identity.dart';
import 'package:safetyreport/services/server_error_message.dart';
import 'package:safetyreport/services/prefs_inbox.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/standalone_auto_sync_service.dart';
import 'package:safetyreport/services/standalone_pending_queue_store.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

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
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      throw StateError('Network forbidden by fixture');
}

Map<String, dynamic> _detail(
  String id,
  String number, {
  bool answered = true,
}) => {
  'C_NO': id,
  'STTEMNT_NO': number,
  'C_NOW': answered ? 10 : 3,
  'C_A_TITLE': '(자동차·교통위반) 신호위반',
  'C_DATE': '2026-09-22 08:00:00',
  'C_A_CONTENTS': '본 신고는 안전신문고 앱의 자동차·교통위반 메뉴로 접수된 신고입니다\n합성 신고',
  'STSFDG_SCORE': 0,
  'answers': answered
      ? [
          {
            'C_MANAGER_TYPE_NM': '수용',
            'C_MANAGE_CONTENTS': '합성 답변',
            'C_MANAGE_ORG_NAME': '시험기관',
            'C_DATE': '2026-11-08',
          },
        ]
      : [],
};

const _old = (id: 'OLD00001', number: 'SPP-2609-2206517');
const _mine = (id: 'MINE0001', number: 'SPP-2609-2251571');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  late PathProviderPlatform originalPaths;
  late HttpOverrides? originalHttp;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('sr_queueskip_');
    originalPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TempPaths(dir.path);
    await LocalDbService.closeDb();
    await databaseFactory.setDatabasesPath(dir.path);
    store = await CommunityStore.open(
      scopeRoot: '${dir.path}/community.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    SyncEngine.projectNamespaceForTest = 'fold209';
    SyncEngine.openCommunityStoreForTest = () async => store;
    SyncEngine.retryFileForTest = File('${dir.path}/retry.json');
    SyncEngine.backfillForTest = () async => const PhotoBackfillResult();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async => null);
    originalHttp = HttpOverrides.current;
    HttpOverrides.global = _NoNetwork();
    StandaloneAutoSyncService.forgetOutcomes([_old.number, _mine.number]);
  });
  tearDown(() async {
    HttpOverrides.global = originalHttp;
    PathProviderPlatform.instance = originalPaths;
    PrefsInbox.useNativeBridgeForTest = false;
    debugDefaultTargetPlatformOverride = null;
    StandaloneApiService.detailForTest = null;
    StandaloneApiService.listForTest = null;
    SyncEngine.projectNamespaceForTest = null;
    SyncEngine.openCommunityStoreForTest = null;
    SyncEngine.retryFileForTest = null;
    SyncEngine.backfillForTest = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  Future<void> seed(({String id, String number}) r) async =>
      SyncEngine.captureAndSaveDetail(
        cNo: r.id,
        item: {},
        detail: _detail(r.id, r.number, answered: false),
        trigger: 'realtime',
        tracker: CaptureTracker(),
        communityStore: store,
        retryFile: SyncEngine.retryFileForTest!,
        projectNamespace: 'fold209',
        localDraft: await LocalCaptureDraft.beforeFetch(
          sharing: backgroundCaptureJudge(store: store),
          store: store,
          projectNamespace: 'fold209',
        ),
      );

  Future<List<String>> queue() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    return StandalonePendingQueueStore.read(prefs);
  }

  Future<void> enqueue(List<({String id, String number})> reports) async {
    for (final r in reports) {
      await seed(r);
    }
    await StandalonePendingQueueStore.append(reports.map((r) => r.number));
  }

  Future<SingleSyncSummary> run({
    Set<String> prefer = const {},
    bool backgroundWorker = true,
  }) async {
    final drain = StandaloneAutoSyncService.drainIfPending(
      sharing: backgroundCaptureJudge(store: store),
      backgroundWorker: backgroundWorker,
      prefer: prefer,
    );
    final summary = await StandaloneAutoSyncService.waitForOutcomes([
      _old.number,
    ], drain);
    await drain;
    return summary;
  }

  final failures = <String, Object Function()>{
    for (final code in [
      'interrupted',
      'tls',
      'timeout',
      'locked',
      'future_unknown_code',
      'invalid_request',
      'body_limit',
    ])
      'T($code)': () => OfficialIosTransportException(code),
    'P': () => OfficialIosIdentityPending(),
  };
  for (final entry in failures.entries) {
    test(
      entry.key == 'P'
          ? 'iOS queue pending preserves notice and leaves the current report'
          : 'iPhone ${entry.key} keeps its notice in the result and stops the queue',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        await enqueue([_old, _mine]);
        final logs = <String>[];
        final sub = SyncEngine.events.listen((e) => logs.add(e.message));
        addTearDown(sub.cancel);
        final fetched = <String>[];
        StandaloneApiService.detailForTest = (id) async {
          fetched.add(id);
          throw entry.value();
        };
        final summary = await run();
        final notice = (entry.value() as UserFacingError).userMessage;
        expect(summary.problem, isTrue);
        expect(summary.message, contains(notice));
        expect(summary.message, isNot(contains('확인하는 중에 문제가 생겼어요')));
        expect(logs.any((l) => l.contains(notice)), isTrue);
        expect(fetched, [
          _old.id,
        ], reason: 'no next report after a connection failure');
        expect(await queue(), [_old.number, _mine.number]);
      },
    );
  }
  test(
    'Android keeps the earlier generic summary for the same error',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      await enqueue([_old, _mine]);
      StandaloneApiService.detailForTest = (id) async =>
          throw const OfficialIosTransportException('interrupted');
      final summary = await run();
      expect(summary.message, isNot(contains('앱이 화면에서 벗어나')));
    },
  );
  test(
    'iOS item queue failure keeps both pending and checks the next report',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      await enqueue([_old, _mine]);
      final fetched = <String>[];
      const failure = OfficialIosTransportException('unsupported_host');
      StandaloneApiService.detailForTest = (id) async {
        fetched.add(id);
        throw failure;
      };
      final summary = await run();
      expect(fetched, [_old.id, _mine.id]);
      expect(summary.message, contains(failure.userMessage));
      expect(await queue(), [_old.number, _mine.number]);
    },
  );
  test(
    'iOS end-of-sync enrichment failure cannot emit a completed run',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      await enqueue([_old, _mine]);
      final events = <SyncEvent>[];
      final sub = SyncEngine.events.listen(events.add);
      addTearDown(sub.cancel);
      StandaloneApiService.detailForTest = (id) async => (
        result: _detail(id, id == _old.id ? _old.number : _mine.number),
        envelope: <String, dynamic>{
          'result': _detail(id, id == _old.id ? _old.number : _mine.number),
        },
      );
      const failure = OfficialIosTransportException('interrupted');
      SyncEngine.backfillForTest = () async => throw failure;
      await run();
      await Future<void>.delayed(Duration.zero);
      expect(
        events.where((e) => e.type == SyncEventType.done).map((e) => e.message),
        isNot(contains('개별 동기화를 마쳤어요')),
      );
      expect(events.map((e) => e.officialFailure), contains(same(failure)));
      expect(
        await queue(),
        isEmpty,
        reason: 'earlier saved successes remain acknowledged',
      );
    },
  );
}
