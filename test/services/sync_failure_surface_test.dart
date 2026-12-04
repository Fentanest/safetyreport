import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/services/maintenance_service.dart';
import 'package:flutter/foundation.dart';
import 'package:safetyreport/services/official_ios_transport.dart';
import 'package:safetyreport/services/safepeople_client_identity.dart';
import 'package:safetyreport/services/server_error_message.dart';
import 'dart:async';
import 'dart:io';
import 'package:safetyreport/services/network_request_exception.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import '../community/upload_control_test.dart' as fixture;
import '../support/kakao_owner.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/sync_engine.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useTestKakaoAccount();
  late Directory dir;
  late CommunityStore store;
  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = await Directory.systemTemp.createTemp('sr_inventory_');
    await databaseFactory.setDatabasesPath(dir.path);
    SharedPreferences.setMockInitialValues({});
    store = await CommunityStore.open(
      scopeRoot: '${dir.path}/community.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    SyncEngine.openCommunityStoreForTest = () async => store;
    SyncEngine.projectNamespaceForTest = fixture.kNs;
    SyncEngine.retryFileForTest = File('${dir.path}/retry.json');
    SyncEngine.backfillForTest = () async => const PhotoBackfillResult();
    StandaloneApiService.detailForTest = (_) async =>
        throw const SocketException('synthetic offline');
    final db = await LocalDbService.db;
    await stampOwner(db);
    await db.insert('reports', {
      'ID': '001',
      '신고번호': 'SPP-synthetic',
      'category': 'traffic',
    });
    await db.insert('report_raw', {
      'ID': '001',
      'raw_content': '합성\n원문',
      'raw_type': 'json',
      'saved_at': 1,
    });
    await db.insert('report_override', {
      'ID': '001',
      'column_name': '신고명',
      'value': '',
      'updated_at': 1,
    });
  });
  tearDown(() async {
    debugDefaultTargetPlatformOverride = null;
    StandaloneApiService.listForTest = null;
    StandaloneApiService.detailForTest = null;
    SyncEngine.openCommunityStoreForTest = null;
    SyncEngine.projectNamespaceForTest = null;
    SyncEngine.retryFileForTest = null;
    SyncEngine.backfillForTest = null;
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });
  final failures = <String, Object Function()>{
    for (final code in [
      'interrupted',
      'tls',
      'locked',
      'future_unknown_code',
      'invalid_request',
      'body_limit',
    ])
      'T($code)': () => OfficialIosTransportException(code),
    'P': () => OfficialIosIdentityPending(),
  };
  for (final stage in ['total', 'page', 'detail']) {
    for (final entry in failures.entries) {
      test(
        entry.key == 'P' && stage == 'detail'
            ? 'iOS detail pending stops before the following report'
            : 'iPhone ${entry.key} at $stage stops the run with its own notice',
        () async {
          debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
          var listCalls = 0, detailCalls = 0;
          StandaloneApiService.listForTest = (_, _) async {
            listCalls++;
            if (stage == 'total' || (stage == 'page' && listCalls > 1)) {
              throw entry.value();
            }
            return {
              'totalCnt': 2,
              'result': [
                {'C_NO': '002'},
                {'C_NO': '003'},
              ],
            };
          };
          StandaloneApiService.detailForTest = (_) async {
            detailCalls++;
            throw entry.value();
          };
          final result = await SyncEngine.start(
            sharing: backgroundCaptureJudge(store: store),
            backgroundWorker: true,
          );
          final notice = (entry.value() as UserFacingError).userMessage;
          expect(result.failed, isTrue);
          expect(result.errorMessage, contains(notice));
          expect(result.officialFailure.runtimeType, entry.value().runtimeType);
          // 다음 쪽·다음 신고로 넘어가거나 같은 요청을 다시 보내지 않는다.
          expect(detailCalls, stage == 'detail' ? 1 : 0);
          expect(listCalls, stage == 'total' ? 1 : 2);
        },
      );
    }
  }
  test(
    'iOS item detail failures retain kinds and continue to the next report',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final calls = <String>[];
      final failures = <Object>[];
      final sub = SyncEngine.events.listen((e) {
        if (e.officialFailure != null) failures.add(e.officialFailure!);
      });
      StandaloneApiService.listForTest = (_, _) async => {
        'totalCnt': 2,
        'result': [
          {'C_NO': '002'},
          {'C_NO': '003'},
        ],
      };
      const failure = OfficialIosTransportException('buffer_limit');
      StandaloneApiService.detailForTest = (id) async {
        calls.add(id);
        throw failure;
      };
      final result = await SyncEngine.start(
        sharing: backgroundCaptureJudge(store: store),
        backgroundWorker: true,
      );
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();
      expect(calls, ['002', '003']);
      expect(result.errors, 2);
      expect(failures, [same(failure), same(failure)]);
      expect(
        await (await LocalDbService.db).query(
          'reports',
          where: "ID IN ('002','003')",
        ),
        isEmpty,
      );
    },
  );

  // Android: 실패 예외의 타입이 SyncRunResult.failureKind에 실린다(글자 메시지는 읽지 않는다).
  for (final stage in ['total', 'page', 'detail']) {
    for (final (name, make, kind) in <(String, Object Function(), SyncFailureKind?)>[
      ('SocketException', () => const SocketException('offline'), SyncFailureKind.network),
      ('TimeoutException', () => TimeoutException('slow'), SyncFailureKind.network),
      ('TokenExpired', () => const TokenExpiredException(), SyncFailureKind.authentication),
      ('StateError', () => StateError('x'), null),
    ]) {
      test('Android $name at $stage → failureKind ${kind?.name}', () async {
        var listCalls = 0;
        StandaloneApiService.listForTest = (_, _) async {
          listCalls++;
          if (stage == 'total' || (stage == 'page' && listCalls > 1)) {
            throw make();
          }
          return {
            'totalCnt': 2,
            'result': [
              {'C_NO': '002'},
              {'C_NO': '003'},
            ],
          };
        };
        StandaloneApiService.detailForTest = (_) async => throw make();
        final result = await SyncEngine.start(
          sharing: backgroundCaptureJudge(store: store),
          backgroundWorker: true,
        );
        expect(result.failed, isTrue);
        expect(result.failureKind, kind);
      });
    }
  }

  test('classifySyncFailure reads exception types only', () {
    expect(classifySyncFailure(const LoginRejectedException('x')), SyncFailureKind.authentication);
    expect(classifySyncFailure(const OfficialNetworkException()), SyncFailureKind.network);
    expect(
      classifySyncFailure(const NetworkRequestException('글자', cause: null)),
      SyncFailureKind.network,
    );
    expect(classifySyncFailure(const AuthTemporarilyUnavailableException('연결하지 못했어요')), isNull);
    expect(classifySyncFailure(const OfficialSessionRejectedException()), isNull);
    expect(classifySyncFailure(Exception('연결하지 못했어요 로그인이 만료됐어요')), isNull);
  });
}
