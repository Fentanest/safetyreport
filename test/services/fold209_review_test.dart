// Reviewer(sol) fold209-7060def4 test (source: .team/reviews/fold209-7060def4-evidence/fold209_review_test.dart), brought in unchanged except the
// native read mock of the 200-window case, which now models the read contract with `prefer` (see the comment there).
// The reviewer's copies of the 8 submitted tests are left out here: they live in fold209_single_sync_test.dart.
// (Their helper statusOf is then unused; the reviewer's prints stay.)
// ignore_for_file: avoid_print, unused_element
// Fold 2026-11-09 (alpha 209): long-press single sync showed only '동기화 요청: 1건' and nothing else.
// - The queue always took its oldest item first and stopped at the first failure, so an older item that kept
//   failing held the user's request (and every newer notification) behind it.
// - The failure was a refused capture-retry write, and its cause was dropped from the message.
// Real single drain, SQLite saves and the capture retry store, with synthetic detail responses.
import 'dart:io';
import 'dart:async';
import 'package:safetyreport/services/prefs_inbox.dart';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
// Test-only adapter from the existing path_provider dependency.
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:safetyreport/community/capture/capture_retry_store.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/standalone_auto_sync_service.dart';
import 'package:safetyreport/services/standalone_pending_queue_store.dart';
import 'package:safetyreport/services/maintenance_service.dart'
    show PhotoBackfillResult;
import 'package:safetyreport/services/sync_engine.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../support/capture_judge.dart';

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
    dir = await Directory.systemTemp.createTemp('sr_fold209_');
    originalPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TempPaths(dir.path);
    await LocalDbService.closeDb();
    await databaseFactory.setDatabasesPath(dir.path);
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', 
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
    PrefsInbox.useNativeBridgeForTest = false;
    HttpOverrides.global = originalHttp;
    PathProviderPlatform.instance = originalPaths;
    StandaloneApiService.detailForTest = null;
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

  Future<void> seed(({String id, String number}) r) =>
      SyncEngine.captureAndSaveDetail(
        cNo: r.id,
        item: {},
        detail: _detail(r.id, r.number, answered: false),
        trigger: 'realtime',
        tracker: CaptureTracker(),
        communityStore: store,
        retryFile: SyncEngine.retryFileForTest!,
        projectNamespace: 'fold209',
      );

  Future<List<String>> queue() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    return StandalonePendingQueueStore.read(prefs);
  }

  Future<String> statusOf(String number) async =>
      (await LocalDbService.getReportByNumber(number))!.status;

  test('review: preferred request while an older drain is busy must run after it ends',()async{
    await seed(_old);await seed(_mine);
    final entered=Completer<void>(), release=Completer<void>();final fetched=<String>[];
    StandaloneApiService.detailForTest=(id)async{
      fetched.add(id);
      if(id==_old.id){if(!entered.isCompleted)entered.complete();await release.future;throw const SocketException('old failure');}
      final d=_detail(_mine.id,_mine.number);return (result:d,envelope:{'result':d});
    };
    await StandalonePendingQueueStore.append([_old.number]);
    final first=StandaloneAutoSyncService.drainIfPending(sharing: personalOnlyInTest, backgroundWorker:true);
    await entered.future.timeout(const Duration(seconds:10));
    await StandalonePendingQueueStore.append([_mine.number]);
    final second=StandaloneAutoSyncService.drainIfPending(sharing: personalOnlyInTest, backgroundWorker:true,prefer:{_mine.number});
    final summary=await StandaloneAutoSyncService.waitForOutcomes([_mine.number],second);
    release.complete();await first;
    print('busy request message=${summary.message} fetched=$fetched pending=${await queue()}');
    expect(fetched,contains(_mine.id),reason:'the UI says it continues after the other check; preference must survive busy admission');
  });
  test('review: Android first-200 claim window must not hide the selected report',()async{
    await seed(_old);await seed(_mine);
    final records=<Map<String,String>>[
      for(var i=0;i<200;i++){'key':'${PrefsInbox.queue}native.fixture.$i','value':i==0?_old.number:'SPP-PAD-$i'},
      {'key':'${PrefsInbox.queue}native.fixture.user','value':_mine.number},
    ];
    // The actual native ProcessingInboxStore.read contract: oldest eligible rows, limit 200.
    // No server or native SQLite is substituted in this Dart test beyond this explicit bridge boundary.
    PrefsInbox.useNativeBridgeForTest=true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_channel,(call)async{
      // Brought-in change (only this branch): the native read contract now also claims eligible events of the
      // `prefer` numbers outside its oldest-200 window (ProcessingInboxStore.read; the native side is tested in
      // ProcessingInboxStoreTest). Without a `prefer` argument this still returns exactly the first 200.
      if(call.method=='processingInboxRead'){
        final prefer=(((call.arguments as Map)['prefer'] as List?)??const []).cast<String>();
        return {'pending':[...records.take(200),...records.skip(200).where((r)=>prefer.contains(r['value']))],'acknowledged':<String>[],'migrated':<String>[]};
      }
      if(call.method=='processingInboxAck'){
        final keys=((call.arguments as Map)['keys'] as List).cast<String>();records.removeWhere((r)=>keys.contains(r['key']));return true;
      }
      return null;
    });
    final fetched=<String>[];
    StandaloneApiService.detailForTest=(id)async{
      fetched.add(id);if(id==_old.id)throw const SocketException('old failure');
      final d=_detail(_mine.id,_mine.number);return (result:d,envelope:{'result':d});
    };
    await StandaloneAutoSyncService.drainIfPending(sharing: personalOnlyInTest, backgroundWorker:true,prefer:{_mine.number});
    print('native batch 201 fetched=$fetched chosenStillPending=${records.any((r)=>r['value']==_mine.number)}');
    expect(fetched.first,_mine.id,reason:'manual selection must precede a repeatedly failing native head even beyond its batch window');
  });
  test('review: corrupt retry source contents must not be copied into the error',()async{
    final file=File('${dir.path}/retry.json');
    await file.writeAsString('[{"source_report_id":"PRIVATE_RECORD_CANARY","reason":"capture_pending"');
    try{await recordCaptureIntent(file,'CURRENT');fail('must refuse malformed journal');}
    catch(e){print('diagnostic=$e');expect(e.toString(),isNot(contains('PRIVATE_RECORD_CANARY')),reason:'diagnostics should retain type/code, not source excerpts');}
  });

  // Reviewer(sol) fold209-r1-6a7ae1d6: two more boundary tests, brought in unchanged (source:
  // .team/reviews/fold209-r1-6a7ae1d6-evidence/fold209_r1_boundaries_test.dart).
  test('review r1: user stop must cancel the handed-over request too', () async {
    await seed(_old); await seed(_mine);
    final entered = Completer<void>(), release = Completer<void>();
    final fetched = <String>[];
    StandaloneApiService.detailForTest = (id) async {
      fetched.add(id);
      if (id == _old.id) { if (!entered.isCompleted) entered.complete(); await release.future; }
      final r = id == _old.id ? _old : _mine;
      final d = _detail(r.id, r.number);
      return (result: d, envelope: {'result': d});
    };
    await StandalonePendingQueueStore.append([_old.number]);
    final active = StandaloneAutoSyncService.drainIfPending(sharing: personalOnlyInTest);
    await entered.future.timeout(const Duration(seconds: 10));
    await StandalonePendingQueueStore.append([_mine.number]);
    await StandaloneAutoSyncService.drainIfPending(sharing: personalOnlyInTest, prefer: {_mine.number});
    SyncEngine.stop();
    expect(SyncEngine.stopRequested, isTrue, reason: 'foreground FGS owns an active operation');
    release.complete();
    await active;
    print('stop handover fetched=$fetched pending=${await queue()} stop=${SyncEngine.stopRequested}');
    expect(fetched, [_old.id], reason: 'Stop ends the current run including requests handed to it; no automatic fresh operation');
    expect(await queue(), containsAll([_old.number, _mine.number]));
  });

  test('review r1 (issue 180): a different operation owner is handed over, not dropped', () async {
    await seed(_mine);
    final entered = Completer<void>(), release = Completer<void>();
    var fetched = false;
    StandaloneApiService.detailForTest = (id) async { fetched = true; throw const SocketException('must not be fetched yet'); };
    final owner = SyncOperationAdmission.run(() async {
      entered.complete(); await release.future; return true;
    }, false, openStore: () async => store);
    await entered.future;
    try {
      await StandalonePendingQueueStore.append([_mine.number]);
      final drain = StandaloneAutoSyncService.drainIfPending(sharing: personalOnlyInTest, prefer: {_mine.number});
      final summary = await StandaloneAutoSyncService.waitForOutcomes([_mine.number], drain);
      await drain;
      // The other operation (not this drain) owns the slot: the pick is deferred to after it ends,
      // and nothing is fetched while it runs.
      expect(summary.handedOver, isTrue);
      expect(summary.problem, isFalse);
      expect(summary.message, contains('그 확인이 끝나면 고른 신고를 먼저 확인'));
      expect(fetched, isFalse);
      expect(await queue(), [_mine.number]);

      // The handed-over pick is checked by this engine once the other operation finishes.
      final idle = StandaloneAutoSyncService.idle;
      StandaloneApiService.detailForTest = (id) async {
        fetched = true;
        final d = _detail(_mine.id, _mine.number);
        return (result: d, envelope: {'result': d});
      };
      release.complete();
      final last = await StandaloneAutoSyncService.waitForOutcomes([_mine.number], idle);
      await idle;
      expect(last.problem, isFalse);
      expect(last.message, contains('신고 1건을 확인했어요'));
      expect(fetched, isTrue);
    } finally { if (!release.isCompleted) release.complete(); await owner; }
  });

}
