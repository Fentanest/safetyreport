// 실기기 F1 실패 회귀: 앱 시작이 먼저 만든 중립 community.db 는 복원 제안을
// 막지 않는다. restoreNonceOverride 없이 실제 _tryRestoreNonce() 가 /nonce 를
// 호출하고, 두 화면 첫 실행이 복원 제안 대화상자까지 가는지 본다.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/setup_screen.dart';
import 'package:safetyreport/services/control_bootstrap_inspection.dart'
    show hasCommunityStoreSharedHistory;
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:safetyreport/services/pending_standalone_credentials.dart';
import 'package:safetyreport/services/server_restore_client.dart';

import '../support/community_shared_history.dart';
import '../support/kakao_owner.dart';

class _Provider extends ReportProvider {
  _Provider(this.events);

  final List<String> events;

  @override
  Future<void> prepareStandaloneAccount(
    String username, {
    Future<bool> Function()? confirmAccountReset,
  }) async {
    events.add('prepare:$username');
  }

  @override
  Future<void> setStandaloneConfig(
    String username, {
    required String phoneNumber,
    bool isDemoMode = false,
    Future<bool> Function()? confirmAccountReset,
  }) async {
    events.add('activate:$username');
  }

  @override
  Future<void> refreshAll() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late String communityPath;
  late String scopeRoot;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('sr_restore_nonce_');
    await databaseFactory.setDatabasesPath(dir.path);
    communityPath = p.join(dir.path, communityStoreFileName);
    scopeRoot = p.join(dir.path, 'creation-scope');
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(communityPath);
  });

  tearDown(() async {
    SetupScreen.standaloneLoginOverride = null;
    SetupScreen.ownerCheckOverride = null;
    SetupScreen.ownerAdoptOverride = null;
    SetupScreen.restoreNonceOverride = null;
    SetupScreen.restoreClientOverride = null;
    RuntimeDiagnostics.sink = null;
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(communityPath);
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  /// 실기기처럼 CommunityStore 를 WAL 로 열어 둔 채 중립 파일을 만든다.
  Future<void> openNeutral(WidgetTester tester) async {
    await tester.runAsync(() async {
      await CommunityStore.open(path: communityPath, scopeRoot: scopeRoot);
    });
  }

  /// 실제 I/O(runAsync)와 가짜 시간을 함께 보낸다.
  Future<void> settle(
    WidgetTester tester,
    bool Function() done, {
    int rounds = 400,
  }) async {
    for (var i = 0; i < rounds && !done(); i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Widget app({
    required LocalOwnerIdentity owner,
    required PendingStandaloneCredentials carried,
    AppMode? initialMode,
    void Function(AppMode)? onModeSelected,
  }) {
    return ChangeNotifierProvider<ReportProvider>.value(
      value: _Provider([]),
      child: MaterialApp(
        home: SetupScreen(
          key: UniqueKey(),
          initialMode: initialMode,
          credentials: carried,
          onModeSelected: onModeSelected,
          localOwnerIdentity: owner,
        ),
      ),
    );
  }

  Future<void> enterLogin(WidgetTester tester) async {
    await tester.enterText(find.widgetWithText(TextField, '아이디'), 'user');
    await tester.enterText(find.widgetWithText(TextField, '비밀번호'), 'pw1');
    await tester.enterText(
      find.widgetWithText(TextField, '휴대폰번호'),
      '010-1234-5678',
    );
    await tester.pump();
    await tester.tap(find.text('로그인'));
  }

  Future<void> driveFirstScreen(
    WidgetTester tester, {
    required LocalOwnerIdentity owner,
    required PendingStandaloneCredentials carried,
    required void Function(AppMode) onSelected,
  }) async {
    await tester.pumpWidget(
      app(owner: owner, carried: carried, onModeSelected: onSelected),
    );
    await tester.pump();
    await enterLogin(tester);
    await settle(tester, () => find.text('카카오톡으로 로그인').evaluate().isNotEmpty);
    await tester.tap(find.text('카카오톡으로 로그인'));
    await settle(tester, () => find.text('이 계정 연결하기').evaluate().isNotEmpty);
    await tester.tap(find.text('이 계정 연결하기'));
    await settle(tester, () => !carried.isEmpty);
  }

  Future<void> resetStorage(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await tester.runAsync(() async {
      await LocalDbService.closeDb();
      await CommunityStore.closeForTest(communityPath);
      if (dir.existsSync()) {
        for (final entity in dir.listSync()) {
          entity.deleteSync(recursive: true);
        }
      }
    });
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  }

  ServerRestoreClient countingClient(void Function() onNonce) =>
      ServerRestoreClient(
        origin: Uri.parse('https://example.test'),
        client: MockClient((request) async {
          if (request.url.path.endsWith('/nonce')) {
            onNonce();
            return http.Response(
              '{"protocol":1,"nonce":"server-nonce",'
              '"expires_at":"2099-01-01T00:00:00Z",'
              '"server_time":"2026-12-07T00:00:00Z"}',
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          return http.Response('{}', 503);
        }),
      );

  testWidgets(
    'a neutral community.db lets the real setup flow call /nonce and offer the backup',
    (tester) async {
      await openNeutral(tester);
      // 실기기처럼 CommunityStore 가 열린 WAL 상태에서도 중립으로 읽는다.
      expect(
        await tester.runAsync(
          () => hasCommunityStoreSharedHistory(communityPath),
        ),
        isFalse,
      );
      final backend = FakeDirectKakaoBackend();
      final owner = DirectKakaoOwner(
        backend: backend,
        nativeAppKey: 'test-key',
      );
      var nonceCalls = 0;
      SetupScreen.standaloneLoginOverride = (u, p) async {};
      SetupScreen.restoreClientOverride = () =>
          countingClient(() => nonceCalls++);
      final carried = PendingStandaloneCredentials();
      AppMode? selected;
      await tester.binding.setSurfaceSize(const Size(900, 2400));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        app(
          owner: owner,
          carried: carried,
          onModeSelected: (mode) => selected = mode,
        ),
      );
      await tester.pump();
      await enterLogin(tester);
      await settle(tester, () => find.text('카카오톡으로 로그인').evaluate().isNotEmpty);
      await tester.tap(find.text('카카오톡으로 로그인'));
      await settle(tester, () => find.text('이 계정 연결하기').evaluate().isNotEmpty);
      await tester.tap(find.text('이 계정 연결하기'));
      await settle(tester, () => selected == AppMode.standalone);
      expect(selected, AppMode.standalone);
      // 실제 _tryRestoreNonce() 가 중립 파일을 공유 이력으로 보지 않고 요청했다.
      expect(nonceCalls, 1);
      expect(carried.restoreNonce, 'server-nonce');
      expect(carried.restoreEligible, isTrue);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.pumpWidget(
        app(owner: owner, carried: carried, initialMode: AppMode.standalone),
      );
      await tester.pump();
      await settle(
        tester,
        () => find.text('서버에 백업된 신고를 받아올까요?').evaluate().isNotEmpty,
      );
      expect(find.text('서버에 백업된 신고를 받아올까요?'), findsOneWidget);
      await tester.tap(find.text('건너뛰기'));
      await tester.pump();
    },
  );

  testWidgets(
    'the real app start with 429/503 server waits still calls /nonce and '
    'offers the backup',
    (tester) async {
      final start = await tester.runAsync(() async {
        final started = await startNeutralCommunityForeground(
          communityPath: communityPath,
          scopeRoot: scopeRoot,
        );
        await started.cloud.failed(statusCode: 503);
        await started.cloud.failed(statusCode: 429, retryAfterSeconds: 120);
        return started;
      });
      addTearDown(start!.cleanup);
      expect(
        await tester.runAsync(
          () => hasCommunityStoreSharedHistory(communityPath),
        ),
        isFalse,
      );

      final owner = DirectKakaoOwner(
        backend: FakeDirectKakaoBackend(),
        nativeAppKey: 'test-key',
      );
      var nonceCalls = 0;
      SetupScreen.standaloneLoginOverride = (u, p) async {};
      SetupScreen.restoreClientOverride = () =>
          countingClient(() => nonceCalls++);
      final carried = PendingStandaloneCredentials();
      AppMode? selected;
      await tester.binding.setSurfaceSize(const Size(900, 2400));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        app(
          owner: owner,
          carried: carried,
          onModeSelected: (mode) => selected = mode,
        ),
      );
      await tester.pump();
      await enterLogin(tester);
      await settle(
        tester,
        () => find.text('카카오톡으로 로그인').evaluate().isNotEmpty,
      );
      await tester.tap(find.text('카카오톡으로 로그인'));
      await settle(
        tester,
        () => find.text('이 계정 연결하기').evaluate().isNotEmpty,
      );
      await tester.tap(find.text('이 계정 연결하기'));
      await settle(tester, () => selected == AppMode.standalone);
      expect(selected, AppMode.standalone);
      expect(nonceCalls, 1);
      expect(carried.restoreNonce, 'server-nonce');
      expect(carried.restoreEligible, isTrue);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.pumpWidget(
        app(owner: owner, carried: carried, initialMode: AppMode.standalone),
      );
      await tester.pump();
      await settle(
        tester,
        () => find.text('서버에 백업된 신고를 받아올까요?').evaluate().isNotEmpty,
      );
      expect(find.text('서버에 백업된 신고를 받아올까요?'), findsOneWidget);
      await tester.tap(find.text('건너뛰기'));
      await tester.pump();
    },
  );

  testWidgets(
    'a partial cloud_availability key from the real app start closes the '
    'nonce gate without a request',
    (tester) async {
      final start = await tester.runAsync(
        () => startNeutralCommunityForeground(
          communityPath: communityPath,
          scopeRoot: scopeRoot,
        ),
      );
      addTearDown(start!.cleanup);
      await tester.runAsync(
        () => editCommunityDb(
          communityPath,
          (db) => db.insert('meta', {
            'key': 'cloud_availability:0123456789abcdef',
            'value': '2026-12-07T00:00:00.000Z',
          }),
        ),
      );
      expect(
        await tester.runAsync(
          () => hasCommunityStoreSharedHistory(communityPath),
        ),
        isTrue,
      );

      final lines = <String>[];
      RuntimeDiagnostics.sink = lines.add;
      final owner = DirectKakaoOwner(
        backend: FakeDirectKakaoBackend(),
        nativeAppKey: 'test-key',
      );
      var nonceCalls = 0;
      SetupScreen.standaloneLoginOverride = (u, p) async {};
      SetupScreen.restoreClientOverride = () =>
          countingClient(() => nonceCalls++);
      final carried = PendingStandaloneCredentials();
      AppMode? selected;
      await tester.binding.setSurfaceSize(const Size(900, 2400));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await driveFirstScreen(
        tester,
        owner: owner,
        carried: carried,
        onSelected: (mode) => selected = mode,
      );
      expect(selected, AppMode.standalone);
      expect(nonceCalls, 0);
      expect(carried.restoreNonce, isNull);
      expect(
        lines.any((line) => line.contains('restore_nonce_shared_history')),
        isTrue,
      );
    },
  );

  testWidgets(
    'every shared history trace closes the real _tryRestoreNonce gate',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(900, 2400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      SetupScreen.standaloneLoginOverride = (u, p) async {};
      for (final entry in communitySharedHistoryVariants.entries) {
        await resetStorage(tester);
        await tester.runAsync(() async {
          await CommunityStore.open(path: communityPath, scopeRoot: scopeRoot);
          await CommunityStore.closeForTest(communityPath);
          await entry.value(communityPath);
        });
        var nonceCalls = 0;
        SetupScreen.restoreClientOverride = () =>
            countingClient(() => nonceCalls++);
        final owner = DirectKakaoOwner(
          backend: FakeDirectKakaoBackend(),
          nativeAppKey: 'test-key',
        );
        final carried = PendingStandaloneCredentials();
        AppMode? selected;
        await driveFirstScreen(
          tester,
          owner: owner,
          carried: carried,
          onSelected: (mode) => selected = mode,
        );
        expect(selected, AppMode.standalone, reason: entry.key);
        expect(nonceCalls, 0, reason: entry.key);
        expect(carried.restoreNonce, isNull, reason: entry.key);
      }
    },
  );
}
