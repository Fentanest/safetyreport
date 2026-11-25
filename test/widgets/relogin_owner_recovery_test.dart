import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/settings_screen.dart';
import 'package:safetyreport/screens/sharing_setup_screen.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../community/fake_account.dart';
import '../community/sharing_fixture.dart';
import '../support/kakao_owner.dart';
import '../support/pump_until.dart';

class _Reports extends ReportProvider {
  int applied = 0;
  CommunityAccountError? failure;

  @override
  AppMode get appMode => AppMode.standalone;
  @override
  String get standaloneUsername => 'account-a';
  @override
  String get standalonePhoneNumber => '01012345678';

  @override
  Future<void> setStandaloneConfig(
    String username, {
    required String phoneNumber,
    bool isDemoMode = false,
    Future<bool> Function()? confirmAccountReset,
  }) async {
    if (failure case final error?) throw error;
    applied++;
  }
}

class _UnselectedSharing extends AllowedSharing {
  _UnselectedSharing() : super(allowed: false);

  @override
  Future<bool> hadValidConsent() async => false;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const permissions = MethodChannel('com.fentanest.mysafetyreport/permissions');
  const storage = FlutterSecureStorage();
  const acceptedKey = 'local_owner_kakao_accepted_v1';
  late Directory dir;
  late StubAuthService auth;
  late FakeDirectKakaoBackend backend;
  late DirectKakaoOwner owner;
  late _Reports reports;
  late int logins;

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = Directory.systemTemp.createTempSync('sr_relogin_owner_');
    await databaseFactory.setDatabasesPath(dir.path);
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: 'account-a',
      AppPrefsKeys.standalonePhoneNumber: '01012345678',
    });
    FlutterSecureStorage.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'safetyreport',
      packageName: 'x',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(permissions, (_) async => false);
    auth = StubAuthService()..setPhase(CommunityAccountPhase.disconnected);
    CommunityAuthService.instance = auth;
    backend = FakeDirectKakaoBackend();
    owner = DirectKakaoOwner(backend: backend, nativeAppKey: 'test-key');
    reports = _Reports();
    logins = 0;
    SettingsScreen.standaloneLoginOverride = (_, _) async {
      logins++;
      return 'fixture';
    };
    SettingsScreen.ownerCheckOverride = (member) async =>
        member == testKakaoId ? 'ok' : 'mismatch';
  });

  tearDown(() async {
    SettingsScreen.standaloneLoginOverride = null;
    SettingsScreen.ownerCheckOverride = null;
    SharingScope.resetForTest();
    reports.dispose();
    auth.state.dispose();
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest('${dir.path}/community.db');
    await dir.delete(recursive: true);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(permissions, null);
  });

  Future<void> open(
    WidgetTester tester, {
    ReportProvider? provider,
    CommunityGate? gate,
  }) async {
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<ReportProvider>.value(
            value: provider ?? reports,
          ),
          if (gate != null)
            ChangeNotifierProvider<CommunityGate>.value(value: gate),
        ],
        child: MaterialApp(
          home: SettingsScreen(
            openReloginOnStart: true,
            localOwnerIdentity: owner,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, '비밀번호'), 'fixture');
  }

  Future<void> confirm(WidgetTester tester) async {
    await tester.tap(find.text('카카오계정 직접 입력'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.tap(find.text('이 계정을 자료 주인으로 사용'));
    await tester.pumpAndSettle();
  }

  Future<void> failOwnerCheck(WidgetTester tester, {required bool cancel}) async {
    if (cancel) {
      final choose = find.ancestor(
        of: find.text('이 휴대폰 자료의 주인을 확인해 주세요.'),
        matching: find.byType(AlertDialog),
      );
      await tester.tap(find.descendant(of: choose, matching: find.text('취소')));
    } else {
      await tester.tap(find.text('카카오계정 직접 입력'));
    }
    await tester.pumpAndSettle();
    expect(
      find.textContaining(
        cancel ? '카카오 로그인을 취소했어요' : '카카오에 연결하지 못했어요',
      ),
      findsOneWidget,
    );
  }

  testWidgets(
    'upgraded database owner is verified and durably accepted before retry succeeds',
    (tester) async {
      expect(await storage.read(key: acceptedKey), isNull);
      await open(tester);
      await tester.tap(find.text('로그인'));
      await tester.pump();
      expect(find.text('카카오로 자료 주인을 확인하고 있어요.'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 300));
      expect(reports.applied, 0);
      await confirm(tester);
      expect(await storage.read(key: acceptedKey), isNotNull);
      expect(await owner.currentKakaoId(), testKakaoId);
      expect(reports.applied, 1);
      expect(find.text('안전신문고 재로그인'), findsNothing);
      expect(find.text('다시 로그인했어요'), findsOneWidget);
    },
  );

  testWidgets('another Kakao account cannot replace the database owner', (
    tester,
  ) async {
    backend.memberId = 910002;
    await open(tester);
    await tester.tap(find.text('로그인'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));
    await confirm(tester);
    expect(find.textContaining('이 휴대폰 자료의 주인과 달라요'), findsOneWidget);
    expect(await storage.read(key: acceptedKey), isNull);
    expect(reports.applied, 0);
    expect(find.text('안전신문고 재로그인'), findsOneWidget);
  });

  for (final cancel in [true, false]) {
    testWidgets(
      'retry after ${cancel ? 'cancellation' : 'network failure'} reuses the official login',
      (tester) async {
        if (!cancel) backend.loginError = const SocketException('fixture');
        await open(tester);
        await tester.tap(find.text('로그인'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await failOwnerCheck(tester, cancel: cancel);
        backend.loginError = null;
        expect(find.text('카카오로 주인 확인'), findsOneWidget);
        await tester.tap(find.text('카카오로 주인 확인'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await confirm(tester);
        expect(logins, 1);
        expect(reports.applied, 1);
      },
    );

    testWidgets(
      'different official account restarts login after owner ${cancel ? 'cancellation' : 'network failure'}',
      (tester) async {
        const sessionKey = StandaloneAuthService.sessionStorageKey;
        SettingsScreen.standaloneLoginOverride = (username, _) async {
          logins++;
          await StandaloneAuthService.saveToken('fixture', username: username);
          return 'fixture';
        };
        if (!cancel) backend.loginError = const SocketException('fixture');
        await open(tester);
        await tester.enterText(find.widgetWithText(TextField, '아이디'), 'account-b');
        await tester.tap(find.text('로그인'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(await storage.read(key: sessionKey), isNotNull);

        await failOwnerCheck(tester, cancel: cancel);
        expect(await storage.read(key: sessionKey), isNull);
        expect(find.text('카카오로 주인 확인'), findsNothing);
        expect(find.widgetWithText(FilledButton, '로그인'), findsOneWidget);
        expect(logins, 1);
        expect(reports.applied, 0);

        backend.loginError = null;
        await tester.tap(find.text('로그인'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await confirm(tester);
        expect(logins, 2);
        expect(reports.applied, 1);
      },
    );
  }

  testWidgets('a matching accepted owner skips the Kakao prompt', (
    tester,
  ) async {
    final verified =
        await owner.verify(interaction: acceptTestOwner, current: () => true)
            as LocalOwnerVerified;
    expect(await owner.accept(verified, current: () async => true), isTrue);
    backend.attempts.clear();
    await open(tester);
    await tester.tap(find.text('로그인'));
    await tester.pumpAndSettle();
    expect(backend.attempts, isEmpty);
    expect(reports.applied, 1);
  });

  testWidgets('a final shared auth error opens the sharing recovery screen', (
    tester,
  ) async {
    final verified =
        await owner.verify(interaction: acceptTestOwner, current: () => true)
            as LocalOwnerVerified;
    expect(await owner.accept(verified, current: () async => true), isTrue);
    reports.failure = const CommunityAccountError(
      code: 'auth_required',
      message: '카카오 인증을 먼저 마쳐 주세요.',
    );
    final gate = CommunityGate(
      config: testAuthConfig(),
      auth: auth,
      appMode: () => 'standalone',
    );
    addTearDown(gate.dispose);
    await open(tester, gate: gate);
    await tester.tap(find.text('로그인'));
    await tester.pumpAndSettle();
    expect(find.textContaining('카카오 인증을 먼저 마쳐 주세요'), findsOneWidget);
    await tester.tap(find.text('카카오 다시 로그인'));
    await tester.pumpAndSettle();
    expect(find.byType(SharingSetupScreen), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('안전신문고 재로그인'), findsOneWidget);
    reports.failure = null;
    await tester.tap(find.text('로그인'));
    await tester.pumpAndSettle();
    expect(reports.applied, 1);
  });

  testWidgets(
    'real SQLite and provider recover an old database without the secure owner credential',
    (tester) async {
      SettingsScreen.ownerCheckOverride = null;
      SettingsScreen.standaloneLoginOverride = (username, _) async {
        await StandaloneAuthService.saveToken(
          'fixture',
          username: username,
          cookies: const {'JSESSIONID': 'fixture'},
        );
        return 'fixture';
      };
      SharingScope.install(_UnselectedSharing());
      final provider = ReportProvider();
      addTearDown(provider.dispose);
      await tester.runAsync(() async {
        await CommunityStore.open(scopeRoot: '${dir.path}/scope');
        await provider.init();
        final db = await LocalDbService.db;
        await db.insert('sync_meta', {
          'key': LocalDbService.kakaoMemberMetaKey,
          'value': testKakaoId,
        });
        await db.insert('reports', {
          'ID': 'fixture-report',
          '신고번호': 'SPP-FIXTURE',
          'category': 'traffic',
        });
        expect(await owner.currentKakaoId(), isNull);
        expect(await LocalDbService.dbOwner(), testKakaoId);
      });
      await open(tester, provider: provider);
      await tester.runAsync(() => tester.tap(find.text('로그인')));
      await pumpUntil(
        tester,
        () => find.text('카카오계정 직접 입력').hitTestable().evaluate().isNotEmpty,
        reason: 'the direct owner method selection',
      );
      await tester.tap(find.text('카카오계정 직접 입력'));
      await pumpUntil(
        tester,
        () => find.text('이 계정을 자료 주인으로 사용').hitTestable().evaluate().isNotEmpty,
        reason: 'the direct account confirmation',
      );
      await tester.runAsync(() => tester.tap(find.text('이 계정을 자료 주인으로 사용')));
      await pumpUntil(
        tester,
        () =>
            find.text('다시 로그인했어요').evaluate().isNotEmpty ||
            find.text('로그인').hitTestable().evaluate().isNotEmpty ||
            find.text('카카오로 주인 확인').hitTestable().evaluate().isNotEmpty,
        reason: 'successful relogin after real SQLite account preparation',
      );
      expect(
        find.text('다시 로그인했어요'),
        findsOneWidget,
        reason: find
            .descendant(
              of: find.byType(AlertDialog),
              matching: find.byType(Text),
            )
            .evaluate()
            .map((element) => (element.widget as Text).data)
            .join(' / '),
      );
      await tester.pumpAndSettle();
      expect(find.text('안전신문고 재로그인'), findsNothing);
      await tester.runAsync(() async {
        expect(await storage.read(key: acceptedKey), isNotNull);
        expect(
          (await StandaloneAuthService.storedSession())?.username,
          'account-a',
        );
        expect(await LocalDbService.dbOwner(), testKakaoId);
        expect(await (await LocalDbService.db).query('reports'), hasLength(1));
      });
    },
  );
}
