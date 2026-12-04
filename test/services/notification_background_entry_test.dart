// P1-2: 알림(백그라운드) 개인 경로 분리. 개인 알림 수집은 공유 선택·공유
// 성패와 무관하게 항상 개인 경로로 돈다. 공유 확인 실패가 개인 결과를
// 바꾸지 않는다. runNotificationBackground 진입 시험(값 단언).
// 실제 DB를 쓴다(일반 async 시험). 206 HTTP 0 — 테스트 환경은 미설정이라
// 실제 요청이 나갈 수 없고, backgroundCheck 기록으로 actual_http를 단언한다.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:crypto/crypto.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:safetyreport/services/background_login_check.dart';
import 'package:safetyreport/services/standalone_pending_queue_store.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/community/cloud_availability.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/gate_state.dart' show datasetKeyForOfficialId;
import 'package:safetyreport/community/notify/user_action_notifier.dart';
import 'package:safetyreport/community/rebuild/community_rebuild.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/notification_background.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../support/default_community_store.dart';

const _channelName = 'com.fentanest.mysafetyreport/permissions';

Future<void> _resetPersonalDb() async {
  await LocalDbService.closeDb();
  final path = await LocalDbService.getDbPath();
  await deleteDatabase(path);
  for (final ext in ['-wal', '-shm', '-journal']) {
    final f = File('$path$ext');
    if (f.existsSync()) await f.delete();
  }
}

Future<void> _configureOfficial({String username = 'user1'}) async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.setString(AppPrefsKeys.appMode, 'standalone');
  await prefs.setString(AppPrefsKeys.standaloneUsername, username);
  await prefs.setString('official_session_epoch', 'e1');
  await prefs.setBool(AppPrefsKeys.secureStorageV11Initialized, true);
  const storage = FlutterSecureStorage();
  await storage.write(
    key: 'official_session_v1',
    value: const OfficialSession(
      token: 't',
      username: 'user1',
      epoch: 'e1',
      cookies: {'JSESSIONID': 'j'},
    ).encode(),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory dir;
  final reasons = <String>[];
  var sawActualHttp = false;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('notif-entry-');
    await databaseFactory.setDatabasesPath(dir.path);
    await prepareDefaultCommunityStore();
    await _resetPersonalDb();
    try {
      await CommunityStore.closeForTest('${dir.path}/community.db');
    } catch (_) {}
    await _configureOfficial();
    expect(await LocalDbService.adoptOwnerIfEmpty('12345'), 'ok');
    reasons.clear();
    sawActualHttp = false;
    RuntimeDiagnostics.sink = (line) {
      try {
        final body = jsonDecode(line.substring('SR_U2 '.length)) as Map;
        if (body['event'] == 'backgroundCheck') {
          reasons.add(body['reason'] as String);
          if (body['actual_http'] == true) sawActualHttp = true;
        }
      } catch (_) {}
    };
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel(_channelName),
          (call) async {
            switch (call.method) {
              case 'notificationWorkScope':
                return 'scope-1';
              case 'notificationWorkCommitIdentity':
                return 'scope-1';
              case 'notificationWorkCommitGateCache':
                return null;
              case 'notificationWorkPendingCount':
                return 0;
              case 'notificationWorkPending':
                return false;
              case 'notificationWorkUnverifiedCount':
                return 0;
              case 'notificationWorkFinish':
                return null;
              default:
                throw StateError('unexpected ${call.method}');
            }
          },
        );
  });

  tearDown(() async {
    RuntimeDiagnostics.sink = null;
    CloudAvailability.shared = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel(_channelName), null);
    try {
      await CommunityStore.closeForTest('${dir.path}/community.db');
    } catch (_) {}
    await _resetPersonalDb();
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  Future<String> entry() async {
    await runNotificationBackground();
    return reasons.isEmpty ? 'no-checks' : reasons.last;
  }

  Future<bool> communityBlockedActionShown() async => (await UserActionNotifier.load())
      .any((i) => i.reason == UserActionNotifier.reasonCommunityBlocked);

  test('a rebuild judgment deferred by another worker leaves no notice and is retried; a real block still needs the foreground', () async {
    final store = await CommunityStore.open();
    final ns = datasetKeyForOfficialId('user1');
    // 구판이 남긴 완료 기록: 인계(쓰기)가 필요해 배타권이 있어야 판정을 끝낼 수 있다.
    await store.db.insert('rebuild_jobs', {
      'run_id': 'legacy-done',
      'required_version': communityRebuildRequiredVersion,
      'local_dataset_id': await store.localDatasetId(),
      'source_account_namespace': ns,
      'state': 'completed',
      'phase': 'done',
      'list_complete': 1,
      'completed_at': '2026-11-01T00:00:00Z',
      'updated_at': '2026-11-01T00:00:00Z',
    });
    CommunityRebuild.exclusiveWait = const Duration(milliseconds: 200);
    addTearDown(() => CommunityRebuild.exclusiveWait = const Duration(seconds: 3));
    expect(await store.acquireLease('personal_sync', 'other-worker', const Duration(minutes: 5)), isTrue);
    expect(await entry(), 'retry', reason: '일시 경합은 다음 기회에 다시 판정한다');
    expect(await communityBlockedActionShown(), isFalse, reason: '보류는 접근 안내를 남기지 않는다');
    await store.releaseLease('personal_sync', 'other-worker');
    reasons.clear();
    expect(await entry(), 'drained', reason: '경합이 풀리면 인계를 끝내고 정상 수집한다');
    expect(await communityBlockedActionShown(), isFalse);
  });

  test('a real rebuild block (existing reports, nothing rebuilt) still leaves needs_foreground and the notice', () async {
    await LocalDbService.upsertReport(
      Report(
        id: 'B1', reportNumber: 'SPP-2611-B1', name: '(자동차·교통위반) 신호위반', date: '2026-11-01',
        responseDate: '', agency: '', manager: '', status: '처리중', result: '처리중', fineInfo: '',
        penaltyPoints: '', carNumber: '', law: '', location: '', occurrenceDate: '', occurrenceTime: '',
        reportContent: '', processContent: '',
      ),
      'traffic',
      '자동차·교통위반-신호위반',
    );
    expect(await entry(), 'needs_foreground');
    expect(await communityBlockedActionShown(), isTrue);
  });

  test('unselected phone drains personally', () async {
    expect(await entry(), 'drained');
    expect(sawActualHttp, isFalse, reason: '미연동 폰의 206 요청 0');
  });

  test('selected phone with failing shared check still drains personally', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(AppPrefsKeys.sharingSelected, true);
    // 미설정 환경이라 공유 확인은 서버에 닿지 못하고 needs_foreground가 된다.
    // 그래도 개인 수집은 돌아야 한다(지금 코드는 'needs_foreground'로 끝난다).
    expect(await entry(), 'drained');
    expect(sawActualHttp, isFalse);
  });

  test('revoked user still drains personally', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(AppPrefsKeys.sharingSelected, true);
    final store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    await store.setMeta('revoke_pending', jsonEncode({'grant_id': 'g'}));
    expect(await entry(), 'drained');
    expect(sawActualHttp, isFalse);
  });

  test('server wait still drains personally', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(AppPrefsKeys.sharingSelected, true);
    CloudAvailability.shared = _Cooling();
    expect(await entry(), 'drained');
    expect(sawActualHttp, isFalse);
  });

  // 3회차 지적: 대기 작업이 0이면 개인 수집을 부르든 안 부르든 결과가 같았다.
  // 대기 작업 1건을 두고, 알림 진입이 그 신고를 공식 상세로 다시 받아 개인 DB에
  // 저장했는지를 값으로 본다(수집 호출을 지우면 저장이 일어나지 않는다).
  Future<void> seedPendingReport() async {
    // 다시 불러오기를 이미 마친 설치본: 신고가 없을 때 기준선을 먼저 남긴다.
    final prefs = await SharedPreferences.getInstance();
    expect(await headlessRebuildRequired(await CommunityStore.open(), prefs), isFalse);
    await LocalDbService.upsertReport(
      Report(
        id: 'N1',
        reportNumber: 'SPP-2611-N1',
        name: '(자동차·교통위반) 신호위반',
        date: '2026-11-01',
        responseDate: '',
        agency: '',
        manager: '',
        status: '처리중',
        result: '처리중',
        fineInfo: '',
        penaltyPoints: '',
        carNumber: '',
        law: '',
        location: '',
        occurrenceDate: '',
        occurrenceTime: '',
        reportContent: '',
        processContent: '',
      ),
      'traffic',
      '자동차·교통위반-신호위반',
    );
    await StandalonePendingQueueStore.append(['SPP-2611-N1']);
    // 시험 환경에는 앱 문서 폴더(path_provider)가 없다: 재시도 의도 파일과 이름공간만 준다.
    SyncEngine.retryFileForTest = File('${dir.path}/capture_retry.json');
    SyncEngine.projectNamespaceForTest = 'notif-test';
    addTearDown(() {
      SyncEngine.retryFileForTest = null;
      SyncEngine.projectNamespaceForTest = null;
    });
    StandaloneApiService.detailForTest = (id) async {
      final result = <String, dynamic>{
        'C_NO': id,
        'STTEMNT_NO': 'SPP-2611-N1',
        'C_NOW': 10,
        'C_A_TITLE': '(자동차·교통위반) 신호위반',
        'C_DATE': '2026-11-01 09:00:00',
        'C_A_CONTENTS': '신고합니다',
        'answers': [
          {
            'C_MANAGER_TYPE_NM': '수용',
            'C_MANAGE_CONTENTS': '과태료를 부과했어요.',
            'C_MANAGE_ORG_NAME': '시험 경찰서',
            'C_DATE': '2026-11-03',
          },
        ],
      };
      return (result: result, envelope: {'result': result});
    };
    addTearDown(() => StandaloneApiService.detailForTest = null);
  }

  Future<String?> personalResult() async {
    final rows = await (await LocalDbService.db).query(
      'reports',
      where: 'ID=?',
      whereArgs: ['N1'],
    );
    return rows.single['처리상태'] as String?;
  }

  test('unselected phone: the notification drain really saves the pending report', () async {
    await seedPendingReport();
    expect(await personalResult(), isNot('수용'));
    expect(await entry(), 'drained');
    expect(await personalResult(), '수용', reason: '개인 수집이 실제로 돌았다');
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    expect(StandalonePendingQueueStore.read(prefs), isEmpty);
    // 고르지 않은 폰: 공유 쪽 흔적 0.
    final store = await CommunityStore.open();
    expect(await store.db.query('source_journal'), isEmpty);
    expect(sawActualHttp, isFalse);
  });

  test('selected phone without an installed service: the drain keeps the original grant draft (D235)', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(AppPrefsKeys.sharingSelected, true);
    final store = await CommunityStore.open();
    const owner = 'owner-uuid-1';
    final fingerprint = sha256
        .convert(utf8.encode('sr-community-account|v1|$owner'))
        .toString()
        .substring(0, 32);
    await store.setMeta('db_incarnation', 'notif-db-1');
    await store.setMeta(
      localCaptureOriginMetaKey,
      jsonEncode({
        'grant_id': '77777777-7777-4777-8777-777777777777',
        'owner_id': owner,
        'dataset_key': 'b' * 64,
        'local_dataset_id': await store.localDatasetId(),
        'db_incarnation': 'notif-db-1',
        'contributor_fingerprint': fingerprint,
        'revocation_revision': 0,
      }),
    );
    await seedPendingReport();
    expect(await entry(), 'drained');
    expect(await personalResult(), '수용');
    final journal = await store.db.query('source_journal');
    expect(journal, hasLength(1), reason: '연동한 폰의 알림 수집도 공유 관측을 만든다');
    expect(
      journal.single['consent_grant_id'],
      '77777777-7777-4777-8777-777777777777',
    );
    expect(await store.db.query('outbox'), isEmpty, reason: '보내지 않는다');
    expect(sawActualHttp, isFalse);
  });

  test('P2-16: unreadable sharing record after the personal drain keeps the personal outcome', () async {
    // 이 isolate에 공유 판정이 설치돼 있지만 로컬 선택 기록을 읽지 못한다.
    SharingScope.resetForTest();
    SharingScope.install(_UnreadableSharing());
    addTearDown(SharingScope.resetForTest);
    await seedPendingReport();
    expect(await entry(), 'drained', reason: '공유 판정 실패가 개인 결과를 retry로 바꾸지 않는다');
    expect(await personalResult(), '수용');
  });
}

/// 로컬 선택 기록 읽기가 실패하는 판정.
class _UnreadableSharing extends SharingStatusService {
  @override
  Future<bool> mayQueryServer() async => throw StateError('prefs broken');
}

class _Cooling extends CloudAvailability {
  _Cooling() : super(_UnusedStore(), 'https://proj.supabase.test') {
    nextAttemptAt = DateTime.now().add(const Duration(minutes: 10));
    rateLimited = true;
  }
  @override
  Future<bool> coolingDown() async => true;
}

class _UnusedStore implements CommunityStore {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
