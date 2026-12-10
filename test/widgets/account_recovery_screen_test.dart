// 이슈 182(D617·D613·D536): 주인을 확인하지 못해 격리된 예전 자료의 복구 화면.
//
// 상태별 버튼 노출, 경로 A(같은 주인 재로그인), B(서버 백업에서 복원),
// C(예전 자료 비우고 새로 시작), D(문의하기)를 실제 위젯과 실제 SQLite 로 본다.
// 취소·바깥 탭·화면 dispose 에서는 삭제가 절대 실행되지 않는다.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart'
    show RecentFailureBuffer, RuntimeDiagnostics;
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/gate/personal_access.dart';
import 'package:safetyreport/community/v3/wire.dart' show v3Hash;
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/setup_screen.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/file_storage.dart' show DatabaseStorageBusy;
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:safetyreport/services/safepeople_adapter.dart';
import 'package:safetyreport/services/server_restore_client.dart';
import 'package:safetyreport/services/server_restore_entry.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../community/fake_account.dart';
import '../support/kakao_owner.dart';
import '../support/pump_until.dart';

class _Reports extends ReportProvider {
  int activations = 0;
  int refreshes = 0;

  @override
  AppMode get appMode => AppMode.standalone;

  @override
  String get standaloneUsername => 'user1';

  @override
  String get standalonePhoneNumber => '01012345678';

  @override
  Future<void> setStandaloneConfig(
    String username, {
    required String phoneNumber,
    bool isDemoMode = false,
    Future<bool> Function()? confirmAccountReset,
  }) async {
    activations++;
  }

  @override
  Future<void> refreshAll() async {
    refreshes++;
  }
}

class _FailingReports extends _Reports {
  _FailingReports({this.throwOnRefresh = false});
  final bool throwOnRefresh;

  @override
  Future<void> refreshAll() async {
    refreshes++;
    if (throwOnRefresh) throw StateError('provider_refresh_failed');
  }
}

class _PostCommitGate extends CommunityGate {
  _PostCommitGate({this.throwOnRefresh = false})
    : super(configStatus: () => 'ok');

  final bool throwOnRefresh;
  int refreshCalls = 0;

  @override
  Future<GateState> refreshNow({bool silent = false}) async {
    refreshCalls++;
    if (throwOnRefresh) throw StateError('gate_refresh_failed');
    return state;
  }
}

const _permissions = MethodChannel('com.fentanest.mysafetyreport/permissions');

Widget _app(
  _Reports provider,
  Widget screen,
) => MultiProvider(
  providers: [ChangeNotifierProvider<ReportProvider>.value(value: provider)],
  child: MaterialApp(home: screen),
);

Future<void> _waitFor(
  WidgetTester tester,
  bool Function() ready, {
  required String reason,
}) => pumpUntil(tester, ready, reason: reason, timeout: const Duration(seconds: 20));

Future<void> _pumpIdle(WidgetTester tester) async {
  for (var i = 0; i < 5; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
}

/// 스크롤 화면에서도 버튼이 실제로 눌리게 만든다(넉넉한 시험 화면).
Future<void> _tapVisible(WidgetTester tester, Finder finder) async {
  await tester.tap(finder);
}

/// 시험 화면을 넓게 잡아 긴 설정 화면의 버튼이 잘리지 않게 한다.
void recoveryTest(
  String description,
  Future<void> Function(WidgetTester tester) body,
) {
  testWidgets(description, (tester) async {
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    await body(tester);
  });
}

Future<void> _seedPersonal(
  WidgetTester tester, {
  String? owner = '910001',
  bool quarantine = true,
  String? watchlist = 'SPP-2609-000012',
  String? reportId = 'local-old',
}) async {
  await tester.runAsync(() async {
    if (owner != null) {
      await LocalDbService.setMeta(LocalDbService.kakaoMemberMetaKey, owner);
    }
    if (watchlist != null) {
      await LocalDbService.setMeta('watchlist', watchlist);
    }
    if (reportId != null) {
      final db = await LocalDbService.db;
      await db.insert('reports', {
        'ID': reportId,
        '신고번호': 'SPP-$reportId',
        '신고명': '예전 신고',
        '상태': '답변완료',
        '종결여부': 'Y',
        '감시목록': 'N',
        'category': 'traffic',
        'raw_content': '',
        'synced_at': 1,
      });
    }
  });
  final prefs = await SharedPreferences.getInstance();
  if (quarantine) {
    await prefs.setBool(AppPrefsKeys.communityOwnerQuarantined, true);
  }
}

Future<int> _reportCount() async {
  final db = await LocalDbService.db;
  return (await db.rawQuery('SELECT COUNT(*) AS n FROM reports'))
      .first['n']! as int;
}

// 서버 복원 응답 fixture(계약 벡터). ServerRestoreService 가 실제로 파싱한다.
Map<String, dynamic>? _contractBaseCache;

Map<String, dynamic> _contractBase() => _contractBaseCache ??= () {
  final contract =
      jsonDecode(File('contracts/safepeople-read-vectors.json').readAsStringSync())
          as Map;
  return jsonDecode(jsonEncode(contract['base'])) as Map<String, dynamic>;
}();

Map<String, dynamic> _envelope(String id) {
  final base = jsonDecode(jsonEncode(_contractBase())) as Map<String, dynamic>;
  base['report_id'] = id;
  (base['detail'] as Map)['singoList']['cNo'] = id;
  (base['vehicle'] as Map)['C_NO'] = id;
  (base['detail'] as Map)['singoList']['cNow'] = '20';
  (base['vehicle'] as Map)['C_NOW'] = '20';
  return normalizeNativeDetail(
    reportId: id,
    detail: base['detail'] as Map<String, dynamic>,
    vehicle: base['vehicle'] as Map<String, dynamic>,
    supplement: base['supplement'] as Map<String, dynamic>?,
    previous: base['previous'] as Map<String, dynamic>?,
  );
}

Map<String, Object?> _item(String id) {
  final body = jsonEncode(_envelope(id));
  final bytes = utf8.encode(body);
  final supp = <String, Object?>{
    'rating': 4,
    'rating_cause': '처리 완료',
    'survey_state': '참여 완료',
    'photo_first_at': '2026-03-01T01:10:00Z',
    'photo_last_at': '2026-03-01T01:12:00Z',
    'photo_count': 2,
    'list': <String, Object?>{
      'title': '신고 $id',
      'report_date': '2026-03-01',
      'status': '답변완료',
      'entry_value': '교통위반신고',
      'ssnpc_cd': 'TV',
      'ssnpc_type': '01',
    },
  };
  return {
    'source_report_id': id,
    'report_number': 'SPP-$id',
    'captured_at': '2026-03-01T01:00:00.000Z',
    'raw': {
      'body': body,
      'sha256': sha256.convert(bytes).toString(),
      'size': bytes.length,
      'fetched_at': '2026-03-01T01:00:05.000Z',
      'source': 'safetyreport',
    },
    'supplement': supp,
    'supplement_sha256': v3Hash(supp),
  };
}

http.Response _nonceResponse() => http.Response(
  jsonEncode({
    'protocol': 1,
    'nonce': 'server-nonce-1',
    'expires_at': '2026-12-07T03:10:00.000Z',
    'server_time': '2026-12-07T03:00:00.000Z',
  }),
  200,
  headers: {'content-type': 'application/json'},
);

http.Response _pageResponse(
  List<Map<String, Object?>> items, {
  String? next,
  int? total,
}) => http.Response(
  jsonEncode({
    'protocol': 1,
    'total': total ?? items.length,
    'items': items,
    'next_cursor': next,
    'restore_token': 'restore-token-1',
    'restore_token_expires_at': '2026-12-07T03:15:00.000Z',
    'server_time': '2026-12-07T03:00:00.000Z',
  }),
  200,
  headers: {'content-type': 'application/json'},
);

ServerRestoreClient _restoreClient(MockClientHandler handler) =>
    ServerRestoreClient(
      origin: Uri.parse('https://example.test'),
      client: MockClient(handler),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late _Reports provider;
  late StubAuthService auth;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('sr_account_recovery_screen_');
    await databaseFactory.setDatabasesPath(dir.path);
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: 'user1',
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
        .setMockMethodCallHandler(_permissions, (_) async => null);
    auth = StubAuthService()..setPhase(CommunityAccountPhase.disconnected);
    CommunityAuthService.instance = auth;
    provider = _Reports();
    RecentFailureBuffer.resetForTest();
    SetupScreen.standaloneLoginOverride = null;
    SetupScreen.ownerCheckOverride = null;
    SetupScreen.ownerAdoptOverride = null;
    SetupScreen.restoreNonceOverride = null;
    SetupScreen.restoreClientOverride = null;
    SetupScreen.wipeReportDataOverride = null;
    SetupScreen.openUrlOverride = null;
    await testerlessReset();
  });

  tearDown(() async {
    SetupScreen.standaloneLoginOverride = null;
    SetupScreen.ownerCheckOverride = null;
    SetupScreen.ownerAdoptOverride = null;
    SetupScreen.restoreNonceOverride = null;
    SetupScreen.restoreClientOverride = null;
    SetupScreen.wipeReportDataOverride = null;
    SetupScreen.openUrlOverride = null;
    RecentFailureBuffer.resetForTest();
    provider.dispose();
    auth.state.dispose();
    await LocalDbService.closeDb();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_permissions, null);
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  recoveryTest('first run (not recovery) hides every recovery action', (t) async {
    await t.pumpWidget(
      _app(
        provider,
        SetupScreen(
          initialMode: AppMode.standalone,
          localOwnerIdentity: FakeLocalOwnerIdentity(memberId: '910001'),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.byKey(const Key('recoveryServerRestore')), findsNothing);
    expect(find.byKey(const Key('recoveryWipeAndStart')), findsNothing);
    expect(find.byKey(const Key('recoveryInquiry')), findsNothing);
  });

  recoveryTest('recovery without quarantine shows only the inquiry action', (t) async {
    SetupScreen.ownerCheckOverride = (_) async => 'ok';
    await t.pumpWidget(
      _app(
        provider,
        SetupScreen(
          initialMode: AppMode.standalone,
          accountRecovery: true,
          ownerQuarantined: false,
          initialNotice: personalAccessMessage(
            PersonalAccessStatus.ownerEmpty,
          ),
          localOwnerIdentity: FakeLocalOwnerIdentity(memberId: '910001'),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.byKey(const Key('recoveryInquiry')), findsOneWidget);
    expect(find.byKey(const Key('recoveryServerRestore')), findsNothing);
    expect(find.byKey(const Key('recoveryWipeAndStart')), findsNothing);
  });

  recoveryTest('quarantined recovery shows the notice and all three actions', (t) async {
    SetupScreen.ownerCheckOverride = (_) async => 'ok';
    await t.pumpWidget(
      _app(
        provider,
        SetupScreen(
          initialMode: AppMode.standalone,
          accountRecovery: true,
          ownerQuarantined: true,
          initialNotice: personalAccessMessage(
            PersonalAccessStatus.ownerQuarantined,
          ),
          localOwnerIdentity: FakeLocalOwnerIdentity(memberId: '910001'),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(
      find.text(personalAccessMessage(PersonalAccessStatus.ownerQuarantined)),
      findsOneWidget,
    );
    expect(find.byKey(const Key('recoveryServerRestore')), findsOneWidget);
    expect(find.text('서버 백업에서 복원'), findsOneWidget);
    expect(find.byKey(const Key('recoveryWipeAndStart')), findsOneWidget);
    expect(find.text('예전 자료 비우고 새로 시작'), findsOneWidget);
    expect(find.byKey(const Key('recoveryInquiry')), findsOneWidget);
    expect(find.text('문의하기'), findsOneWidget);
  });

  recoveryTest('a quarantined login verdict shows the recovery actions immediately', (t) async {
    SetupScreen.ownerCheckOverride = (_) async => 'quarantined';
    SetupScreen.standaloneLoginOverride = (_, _) async {};
    final owner = DirectKakaoOwner(
      backend: FakeDirectKakaoBackend(memberId: 910001),
      nativeAppKey: 'test-key',
    );
    await t.pumpWidget(
      _app(
        provider,
        SetupScreen(
          initialMode: AppMode.standalone,
          accountRecovery: true,
          ownerQuarantined: false,
          localOwnerIdentity: owner,
        ),
      ),
    );
    await t.pumpAndSettle();
    await t.enterText(find.widgetWithText(TextField, '아이디'), 'user1');
    await t.enterText(find.widgetWithText(TextField, '비밀번호'), 'pw');
    await t.enterText(find.widgetWithText(TextField, '휴대폰번호'), '01012345678');
    await _tapVisible(t, find.text('로그인'));
    await _waitFor(
      t,
      () => find.text('카카오계정 직접 입력').evaluate().isNotEmpty,
      reason: '카카오 로그인 방식 선택',
    );
    await t.tap(find.text('카카오계정 직접 입력'));
    await _waitFor(
      t,
      () => find.text('이 계정 연결하기').evaluate().isNotEmpty,
      reason: '카카오 계정 확인',
    );
    await t.tap(find.text('이 계정 연결하기'));
    await _waitFor(
      t,
      () => find
          .text(
            '예전 자료에 연결된 카카오 계정을 확인하지 못해 바로 로그인할 수 없어요. '
            '아래에서 서버 백업으로 복원하거나, 예전 자료를 비우고 새로 시작해 주세요.',
          )
          .evaluate()
          .isNotEmpty,
      reason: 'quarantined 안내 문구',
    );
    expect(find.byKey(const Key('recoveryServerRestore')), findsOneWidget);
    expect(find.byKey(const Key('recoveryWipeAndStart')), findsOneWidget);
    expect(find.byKey(const Key('recoveryInquiry')), findsOneWidget);
  });

  recoveryTest(
    'path A: the same owner re-login clears quarantine and reopens the gate',
    (t) async {
      await _seedPersonal(t);
      SetupScreen.restoreNonceOverride = () async => null;
      SetupScreen.standaloneLoginOverride = (username, _) async {
        await _saveOfficialSession(username);
      };
      final owner = DirectKakaoOwner(
        backend: FakeDirectKakaoBackend(memberId: 910001),
        nativeAppKey: 'test-key',
      );
      await t.pumpWidget(
        _app(
          provider,
          SetupScreen(
            initialMode: AppMode.standalone,
            accountRecovery: true,
            ownerQuarantined: true,
            initialNotice: personalAccessMessage(
              PersonalAccessStatus.ownerQuarantined,
            ),
            localOwnerIdentity: owner,
          ),
        ),
      );
      await _pumpIdle(t);
      await t.enterText(find.widgetWithText(TextField, '아이디'), 'user1');
      await t.enterText(find.widgetWithText(TextField, '비밀번호'), 'pw');
      await t.enterText(
        find.widgetWithText(TextField, '휴대폰번호'),
        '01012345678',
      );
      await _tapVisible(t, find.text('로그인'));
      await _waitFor(
        t,
        () => find.text('카카오계정 직접 입력').evaluate().isNotEmpty,
        reason: '카카오 로그인 방식 선택',
      );
      await t.runAsync(() => t.tap(find.text('카카오계정 직접 입력')));
      await _waitFor(
        t,
        () => find.text('이 계정 연결하기').evaluate().isNotEmpty,
        reason: '카카오 계정 확인',
      );
      await t.runAsync(() => t.tap(find.text('이 계정 연결하기')));
      await _waitFor(
        t,
        () => provider.activations == 1,
        reason: '설정 적용',
      );

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(AppPrefsKeys.communityOwnerQuarantined), isNull);
      expect(await t.runAsync(LocalDbService.dbOwner), '910001');
      final access = await t.runAsync(
        () => checkPersonalAccess(
          officialAccountId: () async => 'user1',
        ),
      );
      expect(access!.status, PersonalAccessStatus.ok);
      expect(await t.runAsync(_reportCount), 1);
    },
  );

  recoveryTest(
    'path A: a different Kakao account keeps the old owner and quarantine',
    (t) async {
      await _seedPersonal(t);
      SetupScreen.restoreNonceOverride = () async => null;
      SetupScreen.standaloneLoginOverride = (username, _) async {
        await _saveOfficialSession(username);
      };
      final owner = DirectKakaoOwner(
        backend: FakeDirectKakaoBackend(memberId: 910002),
        nativeAppKey: 'test-key',
      );
      await t.pumpWidget(
        _app(
          provider,
          SetupScreen(
            initialMode: AppMode.standalone,
            accountRecovery: true,
            ownerQuarantined: true,
            initialNotice: personalAccessMessage(
              PersonalAccessStatus.ownerQuarantined,
            ),
            localOwnerIdentity: owner,
          ),
        ),
      );
      await _pumpIdle(t);
      await t.enterText(find.widgetWithText(TextField, '아이디'), 'user1');
      await t.enterText(find.widgetWithText(TextField, '비밀번호'), 'pw');
      await t.enterText(
        find.widgetWithText(TextField, '휴대폰번호'),
        '01012345678',
      );
      await _tapVisible(t, find.text('로그인'));
      await _waitFor(
        t,
        () => find.text('카카오계정 직접 입력').evaluate().isNotEmpty,
        reason: '카카오 로그인 방식 선택',
      );
      await t.runAsync(() => t.tap(find.text('카카오계정 직접 입력')));
      await _waitFor(
        t,
        () => find.text('이 계정 연결하기').evaluate().isNotEmpty,
        reason: '카카오 계정 확인',
      );
      await t.runAsync(() => t.tap(find.text('이 계정 연결하기')));
      await _waitFor(
        t,
        () => find
            .text(
              '지금 로그인한 카카오 계정은 이 휴대폰에 연결된 계정과 달라요. '
              '연결된 카카오 계정으로 다시 로그인해 주세요.',
            )
            .evaluate()
            .isNotEmpty,
        reason: '다른 계정 안내',
      );

      expect(provider.activations, 0);
      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getBool(AppPrefsKeys.communityOwnerQuarantined),
        isTrue,
      );
      expect(await t.runAsync(LocalDbService.dbOwner), '910001');
      expect(await t.runAsync(_reportCount), 1);
      expect(find.byKey(const Key('recoveryServerRestore')), findsOneWidget);
      expect(find.byKey(const Key('recoveryWipeAndStart')), findsOneWidget);
      expect(find.byKey(const Key('recoveryInquiry')), findsOneWidget);
    },
  );

  recoveryTest(
    'a quarantined verdict outside recovery shows all three recovery actions',
    (t) async {
      SetupScreen.ownerCheckOverride = (_) async => 'quarantined';
      SetupScreen.standaloneLoginOverride = (_, _) async {};
      final owner = DirectKakaoOwner(
        backend: FakeDirectKakaoBackend(memberId: 910001),
        nativeAppKey: 'test-key',
      );
      await t.pumpWidget(
        _app(
          provider,
          SetupScreen(
            initialMode: AppMode.standalone,
            localOwnerIdentity: owner,
          ),
        ),
      );
      await _pumpIdle(t);
      await t.enterText(find.widgetWithText(TextField, '아이디'), 'user1');
      await t.enterText(find.widgetWithText(TextField, '비밀번호'), 'pw');
      await t.enterText(
        find.widgetWithText(TextField, '휴대폰번호'),
        '01012345678',
      );
      await _tapVisible(t, find.text('로그인'));
      await _waitFor(
        t,
        () => find.text('카카오계정 직접 입력').evaluate().isNotEmpty,
        reason: '카카오 로그인 방식 선택',
      );
      await t.tap(find.text('카카오계정 직접 입력'));
      await _waitFor(
        t,
        () => find.text('이 계정 연결하기').evaluate().isNotEmpty,
        reason: '카카오 계정 확인',
      );
      await t.tap(find.text('이 계정 연결하기'));
      await _waitFor(
        t,
        () => find
            .text(
              '예전 자료에 연결된 카카오 계정을 확인하지 못해 바로 로그인할 수 없어요. '
              '아래에서 서버 백업으로 복원하거나, 예전 자료를 비우고 새로 시작해 주세요.',
            )
            .evaluate()
            .isNotEmpty,
        reason: 'quarantined 안내 문구',
      );
      expect(find.byKey(const Key('recoveryServerRestore')), findsOneWidget);
      expect(find.byKey(const Key('recoveryWipeAndStart')), findsOneWidget);
      expect(find.byKey(const Key('recoveryInquiry')), findsOneWidget);
    },
  );

  group('path B: server backup overwrite', () {
    Future<void> startRestore(
      WidgetTester t, {
      List<Map<String, Object?>>? serverItems,
    }) async {
      final items = serverItems ?? [_item('R-1')];
      SetupScreen.restoreClientOverride = () => _restoreClient((request) async {
        if (request.url.path.endsWith('/nonce')) return _nonceResponse();
        return _pageResponse(items, total: items.length);
      });
      final owner = DirectKakaoOwner(
        backend: FakeDirectKakaoBackend(memberId: 910001),
        nativeAppKey: 'test-key',
      );
      await t.pumpWidget(
        _app(
          provider,
          SetupScreen(
            initialMode: AppMode.standalone,
            accountRecovery: true,
            ownerQuarantined: true,
            initialNotice: personalAccessMessage(
              PersonalAccessStatus.ownerQuarantined,
            ),
            localOwnerIdentity: owner,
          ),
        ),
      );
      await _pumpIdle(t);
      await _tapVisible(t, find.byKey(const Key('recoveryServerRestore')));
      await _waitFor(
        t,
        () => find.text('카카오계정 직접 입력').evaluate().isNotEmpty,
        reason: '복원 카카오 로그인 방식 선택',
      );
      await t.runAsync(() => t.tap(find.text('카카오계정 직접 입력')));
      await _waitFor(
        t,
        () => find.text('이 계정 연결하기').evaluate().isNotEmpty,
        reason: '복원 카카오 계정 확인',
      );
      await t.runAsync(() => t.tap(find.text('이 계정 연결하기')));
    }

    recoveryTest('success replaces reports, writes a .bak, and reopens the gate', (t) async {
      await _seedPersonal(t);
      await _saveOfficialSession('user1');
      await startRestore(t);
      await _waitFor(
        t,
        () => find.text('통째로 덮어쓰기 전에 확인해 주세요').evaluate().isNotEmpty,
        reason: '덮어쓰기 확인 창',
      );
      // 방식 선택(「없는 신고만 채우기」) 창은 뜨지 않는다.
      expect(find.text('없는 신고만 채우기 (추천)'), findsNothing);
      expect(find.text('서버에서 복원할 신고: 1건'), findsOneWidget);
      expect(
        find.text('서버에 백업된 신고가 없어 이 휴대폰의 신고가 모두 비워져요.'),
        findsNothing,
      );
      expect(find.text('• 감시 목록: 0건'), findsOneWidget);
      await t.runAsync(() => t.tap(find.text('덮어쓰기')));
      await _waitFor(
        t,
        () => find.text('서버 백업으로 복원했어요.').evaluate().isNotEmpty,
        reason: '복원 성공 안내',
      );

      final dbPath = await t.runAsync(LocalDbService.getDbPath);
      final backups = dir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.contains('.before_import.'))
          .toList();
      expect(backups, hasLength(1));
      final oldIds = await t.runAsync(() async {
        final old = await databaseFactory.openDatabase(
          backups.single.path,
          options: OpenDatabaseOptions(
            readOnly: true,
            singleInstance: false,
          ),
        );
        try {
          return (await old.query('reports'))
              .map((r) => r['ID'])
              .toList();
        } finally {
          await old.close();
        }
      });
      expect(oldIds, ['local-old']);

      final newRows = await t.runAsync(
        () async => (await LocalDbService.db).query('reports'),
      );
      expect(newRows!.map((r) => r['ID']), ['R-1']);
      expect(await t.runAsync(LocalDbService.dbOwner), '910001');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(AppPrefsKeys.communityOwnerQuarantined), isNull);
      final access = await t.runAsync(
        () => checkPersonalAccess(officialAccountId: () async => 'user1'),
      );
      expect(access!.status, PersonalAccessStatus.ok);
      expect(dbPath, contains('standalone_reports.db'));
    });

    recoveryTest(
      'empty server backup shows 0 count and wipe warning before overwrite',
      (t) async {
        await _seedPersonal(t);
        await _saveOfficialSession('user1');
        await startRestore(t, serverItems: const []);
        await _waitFor(
          t,
          () => find.text('통째로 덮어쓰기 전에 확인해 주세요').evaluate().isNotEmpty,
          reason: '0건 덮어쓰기 확인 창',
        );
        expect(find.text('서버에서 복원할 신고: 0건'), findsOneWidget);
        expect(
          find.text('서버에 백업된 신고가 없어 이 휴대폰의 신고가 모두 비워져요.'),
          findsOneWidget,
        );
        expect(find.text('• 서버에 없는 신고: 1건'), findsOneWidget);

        await t.runAsync(() => t.tap(find.text('취소')));
        await _pumpIdle(t);
        final dbPath = await t.runAsync(LocalDbService.getDbPath);
        await _waitFor(
          t,
          () => !File('$dbPath.restore-stage.db').existsSync(),
          reason: '0건 확인 취소 후 스테이징 정리',
        );
        await _waitFor(
          t,
          () =>
              !LocalDbService.serverRestoreInProgress &&
              !LocalDbService.fileOperationInProgress,
          reason: '0건 확인 취소 후 복원 잠금 해제',
        );
        expect(File('$dbPath.restore-stage.db').existsSync(), isFalse);
        expect(await t.runAsync(_reportCount), 1);
        final prefs = await SharedPreferences.getInstance();
        expect(
          prefs.getBool(AppPrefsKeys.communityOwnerQuarantined),
          isTrue,
        );
      },
    );

    recoveryTest('cancelling the Kakao confirmation changes nothing', (t) async {
      await _seedPersonal(t);
      SetupScreen.restoreClientOverride = () => _restoreClient((request) async {
        if (request.url.path.endsWith('/nonce')) return _nonceResponse();
        return _pageResponse([_item('R-1')]);
      });
      final owner = DirectKakaoOwner(
        backend: FakeDirectKakaoBackend(memberId: 910001),
        nativeAppKey: 'test-key',
      );
      await t.pumpWidget(
        _app(
          provider,
          SetupScreen(
            initialMode: AppMode.standalone,
            accountRecovery: true,
            ownerQuarantined: true,
            initialNotice: personalAccessMessage(
              PersonalAccessStatus.ownerQuarantined,
            ),
            localOwnerIdentity: owner,
          ),
        ),
      );
      await _pumpIdle(t);
      await _tapVisible(t, find.byKey(const Key('recoveryServerRestore')));
      await _waitFor(
        t,
        () => find.text('카카오계정 직접 입력').evaluate().isNotEmpty,
        reason: '복원 카카오 로그인 방식 선택',
      );
      await t.tap(find.text('취소'));
      await _pumpIdle(t);
      expect(find.text('통째로 덮어쓰기 전에 확인해 주세요'), findsNothing);
      expect(await t.runAsync(_reportCount), 1);
      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getBool(AppPrefsKeys.communityOwnerQuarantined),
        isTrue,
      );
    });

    recoveryTest('cancel at the confirmation keeps the database and quarantine', (t) async {
      await _seedPersonal(t);
      await startRestore(t);
      await _waitFor(
        t,
        () => find.text('통째로 덮어쓰기 전에 확인해 주세요').evaluate().isNotEmpty,
        reason: '덮어쓰기 확인 창',
      );
      await t.runAsync(() => t.tap(find.text('취소')));
      await _pumpIdle(t);

      expect(await t.runAsync(_reportCount), 1);
      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getBool(AppPrefsKeys.communityOwnerQuarantined),
        isTrue,
      );
      final dbPath = await t.runAsync(LocalDbService.getDbPath);
      await _waitFor(
        t,
        () => !File('$dbPath.restore-stage.db').existsSync(),
        reason: '스테이징 정리',
      );
      await _waitFor(
        t,
        () =>
            !LocalDbService.serverRestoreInProgress &&
            !LocalDbService.fileOperationInProgress,
        reason: '복원 잠금 해제',
      );
      expect(File('$dbPath.restore-stage.db').existsSync(), isFalse);
    });

    recoveryTest('a server 503 leaves the database and quarantine untouched', (t) async {
      await _seedPersonal(t);
      SetupScreen.restoreClientOverride = () => _restoreClient(
        (_) async => http.Response(
          jsonEncode({'error': 'service_unavailable'}),
          503,
        ),
      );
      final owner = DirectKakaoOwner(
        backend: FakeDirectKakaoBackend(memberId: 910001),
        nativeAppKey: 'test-key',
      );
      await t.pumpWidget(
        _app(
          provider,
          SetupScreen(
            initialMode: AppMode.standalone,
            accountRecovery: true,
            ownerQuarantined: true,
            initialNotice: personalAccessMessage(
              PersonalAccessStatus.ownerQuarantined,
            ),
            localOwnerIdentity: owner,
          ),
        ),
      );
      await _pumpIdle(t);
      await _tapVisible(t, find.byKey(const Key('recoveryServerRestore')));
      await _waitFor(
        t,
        () => find
            .text('지금은 서버 백업을 받아올 수 없어요. 잠시 뒤 다시 시도해 주세요.')
            .evaluate()
            .isNotEmpty,
        reason: '503 오류 안내',
      );
      expect(await t.runAsync(_reportCount), 1);
      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getBool(AppPrefsKeys.communityOwnerQuarantined),
        isTrue,
      );
    });

    recoveryTest('a Kakao owner failure shows the error and keeps everything', (
      t,
    ) async {
      await _seedPersonal(t);
      SetupScreen.restoreClientOverride = () => _restoreClient((request) async {
        if (request.url.path.endsWith('/nonce')) return _nonceResponse();
        return _pageResponse([_item('R-1')]);
      });
      final owner = DirectKakaoOwner(
        backend: FakeDirectKakaoBackend(memberId: 910001),
        nativeAppKey: '',
      );
      await t.pumpWidget(
        _app(
          provider,
          SetupScreen(
            initialMode: AppMode.standalone,
            accountRecovery: true,
            ownerQuarantined: true,
            initialNotice: personalAccessMessage(
              PersonalAccessStatus.ownerQuarantined,
            ),
            localOwnerIdentity: owner,
          ),
        ),
      );
      await _pumpIdle(t);
      await _tapVisible(t, find.byKey(const Key('recoveryServerRestore')));
      await _waitFor(
        t,
        () => find
            .textContaining('앱 설정 오류로 카카오 확인을 할 수 없어요')
            .evaluate()
            .isNotEmpty,
        reason: '카카오 확인 실패 안내',
      );
      expect(find.text('통째로 덮어쓰기 전에 확인해 주세요'), findsNothing);
      expect(await t.runAsync(_reportCount), 1);
      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getBool(AppPrefsKeys.communityOwnerQuarantined),
        isTrue,
      );
    });

    recoveryTest(
      'a 401 re-authentication still records the confirmed owner marker',
      (t) async {
        await _seedPersonal(t);
        await _saveOfficialSession('user1');
        var reportsCalls = 0;
        SetupScreen.restoreClientOverride = () => _restoreClient((request) async {
          if (request.url.path.endsWith('/nonce')) return _nonceResponse();
          reportsCalls++;
          if (reportsCalls == 1) {
            return _pageResponse([_item('R-1')], next: 'c1', total: 2);
          }
          if (reportsCalls == 2) {
            return http.Response(
              jsonEncode({'error': 'auth_required'}),
              401,
            );
          }
          return _pageResponse([_item('R-2')], total: 2);
        });
        final owner = DirectKakaoOwner(
          backend: FakeDirectKakaoBackend(memberId: 910001),
          nativeAppKey: 'test-key',
        );
        await t.pumpWidget(
          _app(
            provider,
            SetupScreen(
              initialMode: AppMode.standalone,
              accountRecovery: true,
              ownerQuarantined: true,
              initialNotice: personalAccessMessage(
                PersonalAccessStatus.ownerQuarantined,
              ),
              localOwnerIdentity: owner,
            ),
          ),
        );
        await _pumpIdle(t);
        await _tapVisible(t, find.byKey(const Key('recoveryServerRestore')));
        await _waitFor(
          t,
          () => find.text('카카오계정 직접 입력').evaluate().isNotEmpty,
          reason: '복원 첫 카카오 로그인 방식 선택',
        );
        await t.runAsync(() => t.tap(find.text('카카오계정 직접 입력')));
        await _waitFor(
          t,
          () => find.text('이 계정 연결하기').evaluate().isNotEmpty,
          reason: '복원 첫 카카오 계정 확인',
        );
        await t.runAsync(() => t.tap(find.text('이 계정 연결하기')));

        // 둘째 페이지가 401 이면 새 nonce 로 다시 확인한다.
        await _waitFor(
          t,
          () => find.text('카카오계정 직접 입력').evaluate().isNotEmpty,
          reason: '재인증 카카오 로그인 방식 선택',
        );
        await t.runAsync(() => t.tap(find.text('카카오계정 직접 입력')));
        await _waitFor(
          t,
          () => find.text('이 계정 연결하기').evaluate().isNotEmpty,
          reason: '재인증 카카오 계정 확인',
        );
        await t.runAsync(() => t.tap(find.text('이 계정 연결하기')));

        await _waitFor(
          t,
          () => find.text('통째로 덮어쓰기 전에 확인해 주세요').evaluate().isNotEmpty,
          reason: '덮어쓰기 확인 창',
        );
        await t.runAsync(() => t.tap(find.text('덮어쓰기')));
        await _waitFor(
          t,
          () => find.text('서버 백업으로 복원했어요.').evaluate().isNotEmpty,
          reason: '복원 성공 안내',
        );

        final prefs = await SharedPreferences.getInstance();
        expect(
          prefs.getString(DirectKakaoOwner.prefsMemberIdKey),
          '910001',
        );
        expect(
          prefs.getBool(AppPrefsKeys.communityOwnerQuarantined),
          isNull,
        );
        expect(await t.runAsync(LocalDbService.dbOwner), '910001');
        final rows = await t.runAsync(
          () async => (await LocalDbService.db).query('reports', orderBy: 'ID'),
        );
        expect(rows!.map((r) => r['ID']), ['R-1', 'R-2']);
      },
    );

    group('post-commit two-stage exception handling', () {
      List<Map<String, dynamic>> decodeDiag(List<String> lines) => lines
          .where((l) => l.startsWith('${RuntimeDiagnostics.tag} '))
          .map(
            (l) =>
                jsonDecode(l.substring(RuntimeDiagnostics.tag.length + 1))
                    as Map<String, dynamic>,
          )
          .toList();

      Future<bool?> runDirectPostCommit(
        WidgetTester t, {
        required _FailingReports reports,
        required _PostCommitGate gate,
        DirectKakaoOwner? owner,
        Future<bool> Function(String?)? clearQuarantine,
        Future<bool> Function(LocalOwnerVerified)? acceptRestoreOwner,
        Future<int> Function()? countLiveReports,
      }) async {
        final effectiveOwner =
            owner ??
            DirectKakaoOwner(
              backend: FakeDirectKakaoBackend(memberId: 910001),
              nativeAppKey: 'test-key',
            );
        final client = _restoreClient((request) async {
          if (request.url.path.endsWith('/nonce')) return _nonceResponse();
          return _pageResponse([_item('R-1')], total: 1);
        });
        bool? result;
        var done = false;
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () async {
                    result = await runQuarantinedOverwriteRestore(
                      context,
                      provider: reports,
                      gate: gate,
                      officialUsername: 'user1',
                      ownerIdentity: effectiveOwner,
                      client: client,
                      clearQuarantine: clearQuarantine,
                      acceptRestoreOwner: acceptRestoreOwner,
                      countLiveReports: countLiveReports,
                    );
                    done = true;
                  },
                  child: const Text('run-quarantined-restore'),
                ),
              ),
            ),
          ),
        );
        await _pumpIdle(t);
        await t.tap(find.text('run-quarantined-restore'));
        await _waitFor(
          t,
          () => find.text('카카오계정 직접 입력').evaluate().isNotEmpty,
          reason: '카카오 로그인 방식 선택',
        );
        await t.runAsync(() => t.tap(find.text('카카오계정 직접 입력')));
        await _waitFor(
          t,
          () => find.text('이 계정 연결하기').evaluate().isNotEmpty,
          reason: '카카오 계정 확인',
        );
        await t.runAsync(() => t.tap(find.text('이 계정 연결하기')));
        await _waitFor(
          t,
          () => find.text('통째로 덮어쓰기 전에 확인해 주세요').evaluate().isNotEmpty,
          reason: '덮어쓰기 확인 창',
        );
        await t.runAsync(() => t.tap(find.text('덮어쓰기')));
        await _waitFor(t, () => done, reason: '복원 완료');
        await t.pump(const Duration(milliseconds: 200));
        return result;
      }

      recoveryTest(
        'stage A: clearQuarantineIfOwnerMatches failure records post_commit_owner, returns false, shows re-login snackbar',
        (t) async {
          await _seedPersonal(t);
          await _saveOfficialSession('user1');
          final lines = <String>[];
          final prevSink = RuntimeDiagnostics.sink;
          RuntimeDiagnostics.sink = lines.add;
          addTearDown(() => RuntimeDiagnostics.sink = prevSink);

          final reports = _FailingReports();
          final gate = _PostCommitGate();
          addTearDown(() {
            reports.dispose();
            gate.dispose();
          });

          final restored = await runDirectPostCommit(
            t,
            reports: reports,
            gate: gate,
            clearQuarantine: (_) async => throw StateError('clear_failed'),
          );

          expect(restored, isFalse);
          expect(
            find.text('서버 백업으로 복원했지만 계정 확인 마무리에 실패했어요. 다시 로그인해 주세요.'),
            findsOneWidget,
          );
          expect(find.text('서버 백업으로 복원했어요.'), findsNothing);
          expect(
            find.text('복원 자료를 처리하지 못했어요. 잠시 뒤 다시 시도해 주세요.'),
            findsNothing,
          );
          final records = decodeDiag(lines);
          expect(
            records.any(
              (r) =>
                  r['code'] == 'restore_post_commit_failed' &&
                  r['phase'] == 'post_commit_owner' &&
                  r['error'] == 'state',
            ),
            isTrue,
            reason: 'expected post_commit_owner diagnostic: $records',
          );
        },
      );

      recoveryTest(
        'stage A: acceptForRestore failure records post_commit_owner, returns false, shows re-login snackbar',
        (t) async {
          await _seedPersonal(t);
          await _saveOfficialSession('user1');
          final lines = <String>[];
          final prevSink = RuntimeDiagnostics.sink;
          RuntimeDiagnostics.sink = lines.add;
          addTearDown(() => RuntimeDiagnostics.sink = prevSink);

          final reports = _FailingReports();
          final gate = _PostCommitGate();
          addTearDown(() {
            reports.dispose();
            gate.dispose();
          });

          final restored = await runDirectPostCommit(
            t,
            reports: reports,
            gate: gate,
            acceptRestoreOwner: (_) async =>
                throw StateError('accept_for_restore_failed'),
          );

          expect(restored, isFalse);
          expect(
            find.text('서버 백업으로 복원했지만 계정 확인 마무리에 실패했어요. 다시 로그인해 주세요.'),
            findsOneWidget,
          );
          expect(find.text('서버 백업으로 복원했어요.'), findsNothing);
          final records = decodeDiag(lines);
          expect(
            records.any(
              (r) =>
                  r['code'] == 'restore_post_commit_failed' &&
                  r['phase'] == 'post_commit_owner' &&
                  r['error'] == 'state',
            ),
            isTrue,
            reason: 'expected post_commit_owner diagnostic: $records',
          );
        },
      );

      recoveryTest(
        'stage B: liveReportCount failure records post_commit_count, returns true, still shows success snackbar and refreshes',
        (t) async {
          await _seedPersonal(t);
          await _saveOfficialSession('user1');
          final lines = <String>[];
          final prevSink = RuntimeDiagnostics.sink;
          RuntimeDiagnostics.sink = lines.add;
          addTearDown(() => RuntimeDiagnostics.sink = prevSink);

          final reports = _FailingReports();
          final gate = _PostCommitGate();
          addTearDown(() {
            reports.dispose();
            gate.dispose();
          });

          final restored = await runDirectPostCommit(
            t,
            reports: reports,
            gate: gate,
            countLiveReports: () async => throw StateError('count_failed'),
          );

          expect(restored, isTrue);
          expect(find.text('서버 백업으로 복원했어요.'), findsOneWidget);
          expect(
            find.text('복원 자료를 처리하지 못했어요. 잠시 뒤 다시 시도해 주세요.'),
            findsNothing,
          );
          expect(reports.refreshes, 1);
          expect(gate.refreshCalls, 1);
          final records = decodeDiag(lines);
          expect(
            records.any(
              (r) =>
                  r['code'] == 'restore_post_commit_failed' &&
                  r['phase'] == 'post_commit_count' &&
                  r['error'] == 'state',
            ),
            isTrue,
            reason: 'expected post_commit_count diagnostic: $records',
          );
        },
      );

      recoveryTest(
        'stage B: provider.refreshAll failure records post_commit_refresh, returns true, keeps success snackbar and runs gate.refreshNow',
        (t) async {
          await _seedPersonal(t);
          await _saveOfficialSession('user1');
          final lines = <String>[];
          final prevSink = RuntimeDiagnostics.sink;
          RuntimeDiagnostics.sink = lines.add;
          addTearDown(() => RuntimeDiagnostics.sink = prevSink);

          final reports = _FailingReports(throwOnRefresh: true);
          final gate = _PostCommitGate();
          addTearDown(() {
            reports.dispose();
            gate.dispose();
          });

          final restored = await runDirectPostCommit(
            t,
            reports: reports,
            gate: gate,
          );

          expect(restored, isTrue);
          expect(find.text('서버 백업으로 복원했어요.'), findsOneWidget);
          expect(
            find.text('복원 자료를 처리하지 못했어요. 잠시 뒤 다시 시도해 주세요.'),
            findsNothing,
          );
          expect(reports.refreshes, 1);
          expect(gate.refreshCalls, 1);
          final records = decodeDiag(lines);
          expect(
            records.any(
              (r) =>
                  r['code'] == 'restore_post_commit_failed' &&
                  r['phase'] == 'post_commit_refresh' &&
                  r['error'] == 'state',
            ),
            isTrue,
            reason: 'expected post_commit_refresh diagnostic: $records',
          );
        },
      );

      recoveryTest(
        'stage B: gate.refreshNow failure records post_commit_refresh, returns true, keeps success snackbar',
        (t) async {
          await _seedPersonal(t);
          await _saveOfficialSession('user1');
          final lines = <String>[];
          final prevSink = RuntimeDiagnostics.sink;
          RuntimeDiagnostics.sink = lines.add;
          addTearDown(() => RuntimeDiagnostics.sink = prevSink);

          final reports = _FailingReports();
          final gate = _PostCommitGate(throwOnRefresh: true);
          addTearDown(() {
            reports.dispose();
            gate.dispose();
          });

          final restored = await runDirectPostCommit(
            t,
            reports: reports,
            gate: gate,
          );

          expect(restored, isTrue);
          expect(find.text('서버 백업으로 복원했어요.'), findsOneWidget);
          expect(
            find.text('복원 자료를 처리하지 못했어요. 잠시 뒤 다시 시도해 주세요.'),
            findsNothing,
          );
          expect(reports.refreshes, 1);
          expect(gate.refreshCalls, 1);
          final records = decodeDiag(lines);
          expect(
            records.any(
              (r) =>
                  r['code'] == 'restore_post_commit_failed' &&
                  r['phase'] == 'post_commit_refresh' &&
                  r['error'] == 'state',
            ),
            isTrue,
            reason: 'expected post_commit_refresh diagnostic: $records',
          );
        },
      );
    });
  });

  group('path C: wipe and start over', () {
    Widget quarantinedScreen() => SetupScreen(
      initialMode: AppMode.standalone,
      accountRecovery: true,
      ownerQuarantined: true,
      initialNotice: personalAccessMessage(
        PersonalAccessStatus.ownerQuarantined,
      ),
      localOwnerIdentity: FakeLocalOwnerIdentity(memberId: '910001'),
    );

    recoveryTest('cancel never calls wipe and preserves reports and quarantine', (t) async {
      SetupScreen.ownerCheckOverride = (_) async => 'ok';
      await _seedPersonal(t);
      var calls = 0;
      SetupScreen.wipeReportDataOverride = (reason) async {
        calls++;
        return const {};
      };
      await t.pumpWidget(_app(provider, quarantinedScreen()));
      await _pumpIdle(t);
      await _tapVisible(t, find.byKey(const Key('recoveryWipeAndStart')));
      await _waitFor(
        t,
        () => find.text('예전 자료를 비우고 새로 시작할까요?').evaluate().isNotEmpty,
        reason: '비우기 확인 창',
      );
      expect(
        find.text(
          '이 휴대폰에 남아 있던 예전 신고 자료를 지우고 새로 시작해요. 감시 목록은 남아요. '
          '비운 뒤 로그인하면 안전신문고에서 신고를 다시 불러오거나 서버 백업에서 복원할 수 있어요.',
        ),
        findsOneWidget,
      );
      await t.tap(find.text('취소'));
      await _pumpIdle(t);
      expect(calls, 0);
      expect(await t.runAsync(_reportCount), 1);
      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getBool(AppPrefsKeys.communityOwnerQuarantined),
        isTrue,
      );
    });

    recoveryTest('barrier dismissal never calls wipe', (t) async {
      SetupScreen.ownerCheckOverride = (_) async => 'ok';
      await _seedPersonal(t);
      var calls = 0;
      SetupScreen.wipeReportDataOverride = (reason) async {
        calls++;
        return const {};
      };
      await t.pumpWidget(_app(provider, quarantinedScreen()));
      await _pumpIdle(t);
      await _tapVisible(t, find.byKey(const Key('recoveryWipeAndStart')));
      await _waitFor(
        t,
        () => find.text('예전 자료를 비우고 새로 시작할까요?').evaluate().isNotEmpty,
        reason: '비우기 확인 창',
      );
      await t.tapAt(const Offset(4, 4));
      await _pumpIdle(t);
      expect(calls, 0);
      expect(await t.runAsync(_reportCount), 1);
      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getBool(AppPrefsKeys.communityOwnerQuarantined),
        isTrue,
      );
    });

    recoveryTest('disposing the screen with the dialog open never calls wipe', (t) async {
      SetupScreen.ownerCheckOverride = (_) async => 'ok';
      await _seedPersonal(t);
      var calls = 0;
      SetupScreen.wipeReportDataOverride = (reason) async {
        calls++;
        return const {};
      };
      await t.pumpWidget(_app(provider, quarantinedScreen()));
      await _pumpIdle(t);
      await _tapVisible(t, find.byKey(const Key('recoveryWipeAndStart')));
      await _waitFor(
        t,
        () => find.text('예전 자료를 비우고 새로 시작할까요?').evaluate().isNotEmpty,
        reason: '비우기 확인 창',
      );
      await t.pumpWidget(const SizedBox.shrink());
      await _pumpIdle(t);
      expect(calls, 0);
      expect(await t.runAsync(_reportCount), 1);
      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getBool(AppPrefsKeys.communityOwnerQuarantined),
        isTrue,
      );
    });

    recoveryTest('confirming wipes reports, keeps the watchlist, and clears quarantine', (t) async {
      SetupScreen.ownerCheckOverride = (_) async => 'ok';
      await _seedPersonal(t);
      await _saveOfficialSession('user1');
      String? reason;
      SetupScreen.wipeReportDataOverride = (value) {
        reason = value;
        return LocalDbService.wipeReportData(
          value,
          scopeRoot: '${dir.path}/scope',
        );
      };
      await t.pumpWidget(_app(provider, quarantinedScreen()));
      await _pumpIdle(t);
      await _tapVisible(t, find.byKey(const Key('recoveryWipeAndStart')));
      await _waitFor(
        t,
        () => find.text('예전 자료를 비우고 새로 시작할까요?').evaluate().isNotEmpty,
        reason: '비우기 확인 창',
      );
      await t.runAsync(() => t.tap(find.text('비우고 새로 시작')));
      await _waitFor(
        t,
        () => find
            .text('예전 신고 자료를 비웠어요. 안전신문고에 로그인해 새로 시작해 주세요.')
            .evaluate()
            .isNotEmpty,
        reason: '비우기 성공 안내',
      );
      expect(reason, 'owner_quarantine_reset');
      expect(await t.runAsync(_reportCount), 0);
      expect(await t.runAsync(() => LocalDbService.getMeta('watchlist')), 'SPP-2609-000012');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(AppPrefsKeys.communityOwnerQuarantined), isNull);
      final access = await t.runAsync(
        () => checkPersonalAccess(officialAccountId: () async => 'user1'),
      );
      expect(access!.status, PersonalAccessStatus.ownerEmpty);
    });

    recoveryTest('a busy database keeps quarantine and shows the reason', (t) async {
      SetupScreen.ownerCheckOverride = (_) async => 'ok';
      await _seedPersonal(t);
      SetupScreen.wipeReportDataOverride =
          (reason) async => throw DbBusyException('자료 저장이 끝나기를 기다려 주세요.');
      await t.pumpWidget(_app(provider, quarantinedScreen()));
      await _pumpIdle(t);
      await _tapVisible(t, find.byKey(const Key('recoveryWipeAndStart')));
      await _waitFor(
        t,
        () => find.text('예전 자료를 비우고 새로 시작할까요?').evaluate().isNotEmpty,
        reason: '비우기 확인 창',
      );
      await t.tap(find.text('비우고 새로 시작'));
      await _waitFor(
        t,
        () => find.text('자료 저장이 끝나기를 기다려 주세요.').evaluate().isNotEmpty,
        reason: '바쁨 안내',
      );
      expect(await t.runAsync(_reportCount), 1);
      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getBool(AppPrefsKeys.communityOwnerQuarantined),
        isTrue,
      );
    });

    recoveryTest('a busy storage keeps quarantine and shows the reason', (t) async {
      SetupScreen.ownerCheckOverride = (_) async => 'ok';
      await _seedPersonal(t);
      SetupScreen.wipeReportDataOverride =
          (_) async => throw const DatabaseStorageBusy();
      await t.pumpWidget(_app(provider, quarantinedScreen()));
      await _pumpIdle(t);
      await _tapVisible(t, find.byKey(const Key('recoveryWipeAndStart')));
      await _waitFor(
        t,
        () => find.text('예전 자료를 비우고 새로 시작할까요?').evaluate().isNotEmpty,
        reason: '비우기 확인 창',
      );
      await t.tap(find.text('비우고 새로 시작'));
      await _waitFor(
        t,
        () => find.text('다른 작업이 끝난 뒤 다시 시도해 주세요.').evaluate().isNotEmpty,
        reason: '저장 바쁨 안내',
      );
      expect(await t.runAsync(_reportCount), 1);
      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getBool(AppPrefsKeys.communityOwnerQuarantined),
        isTrue,
      );
    });
  });

  group('path D: inquiry', () {
    Widget inquiryScreen() => SetupScreen(
      initialMode: AppMode.standalone,
      accountRecovery: true,
      ownerQuarantined: false,
      localOwnerIdentity: FakeLocalOwnerIdentity(memberId: '910001'),
    );

    recoveryTest('without a failure summary it opens the form directly', (t) async {
      SetupScreen.ownerCheckOverride = (_) async => 'ok';
      final opened = <Uri>[];
      SetupScreen.openUrlOverride = (uri) async {
        opened.add(uri);
        return true;
      };
      await t.pumpWidget(_app(provider, inquiryScreen()));
      await _pumpIdle(t);
      await _tapVisible(t, find.byKey(const Key('recoveryInquiry')));
      await _waitFor(t, () => opened.isNotEmpty, reason: '제보 양식 열기');
      expect(opened, hasLength(1));
      expect(opened.single.path, contains('/issues/new'));
      expect(opened.single.queryParameters['template'], 'bug_report.yml');
      expect(opened.single.queryParameters.containsKey('symptom'), isFalse);
    });

    recoveryTest('with a summary the three choices are honoured', (t) async {
      SetupScreen.ownerCheckOverride = (_) async => 'ok';
      RecentFailureBuffer.record({
        'event': 'uploadStall',
        'stage': 'error',
        'phase': 'preflight',
        'code': 'timeout',
      });
      final summary = RecentFailureBuffer.summary();
      expect(summary, isNotEmpty);
      final opened = <Uri>[];
      SetupScreen.openUrlOverride = (uri) async {
        opened.add(uri);
        return true;
      };
      await t.pumpWidget(_app(provider, inquiryScreen()));
      await _pumpIdle(t);

      // 취소: 열지 않는다.
      await _tapVisible(t, find.byKey(const Key('recoveryInquiry')));
      await _waitFor(
        t,
        () => find.text('오류 요약을 함께 보낼까요?').evaluate().isNotEmpty,
        reason: '오류 요약 확인 창',
      );
      await t.tap(find.text('취소'));
      await _pumpIdle(t);
      expect(opened, isEmpty);

      // 요약 없이 열기.
      await _tapVisible(t, find.byKey(const Key('recoveryInquiry')));
      await _waitFor(
        t,
        () => find.text('요약 없이 열기').evaluate().isNotEmpty,
        reason: '오류 요약 확인 창',
      );
      await t.tap(find.text('요약 없이 열기'));
      await _waitFor(t, () => opened.isNotEmpty, reason: '요약 없이 열기');
      expect(opened.single.queryParameters.containsKey('symptom'), isFalse);

      // 요약 포함해서 열기.
      await _tapVisible(t, find.byKey(const Key('recoveryInquiry')));
      await _waitFor(
        t,
        () => find.text('요약 포함해서 열기').evaluate().isNotEmpty,
        reason: '오류 요약 확인 창',
      );
      await t.tap(find.text('요약 포함해서 열기'));
      await _waitFor(t, () => opened.length == 2, reason: '요약 포함 열기');
      expect(
        opened.last.queryParameters['symptom'],
        contains(summary),
      );
    });
  });
}

/// setUp 에서 실제 DB 를 비운다(위젯 시험 사이에 남은 파일 제거).
Future<void> testerlessReset() async {
  await LocalDbService.closeDb();
  final path = await LocalDbService.getDbPath();
  await deleteDatabase(path);
  for (final suffix in ['-wal', '-shm', '-journal']) {
    final file = File('$path$suffix');
    if (file.existsSync()) await file.delete();
  }
}

Future<void> _saveOfficialSession(String username) async {
  await StandaloneAuthService.saveToken(
    'fixture-token',
    username: username,
    cookies: const {'JSESSIONID': 'fixture'},
  );
}
