import 'dart:async' show FutureOr;
// D219: 설정 카드는 연동 진입이 아니라 안내·철회만 한다.
// 미연동 — 버튼 없이 안내만, 화면 진입만으로 206 요청 0.
// 연동 — "동의 철회"만. 철회 성공 뒤 앱 계속 + 요청 0. 철회 실패 표시 + 다시 시도.
// "카카오 로그아웃"·옛 동의 화면 진입이 화면 트리에 없음.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/widgets/community_account_card.dart';
import 'package:safetyreport/widgets/writer_reconnect_notice.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../community/fake_account.dart';

class _FakeGate extends CommunityGate {
  _FakeGate() : super(config: testAuthConfig(), configStatus: () => 'ok');

  bool enter = false;
  bool superseded = false;
  String forcedState = 'sharing_unselected';
  CommunityAccountStatus? canned;

  int records = 0;
  int retries = 0;
  bool failRetry = false;
  Object? retryError;

  @override
  bool get canEnter => enter;

  @override
  bool get writerSuperseded => superseded;

  @override
  FutureOr<GateState> get deviceSharingVerdict => superseded
      ? super.deviceSharingVerdict
      : GateState(
          state: forcedState,
          canEnter: enter && forcedState == 'ok',
        );

  @override
  void startPolling() {}

  @override
  GateState get state => GateState(state: forcedState, canEnter: enter);

  @override
  CommunityAccountStatus? get lastStatus => canned;

  @override
  Future<void> recordLocalRevocation({CommunityAccountClient? client}) async {
    records++;
  }

  @override
  Future<void> retryRevocation({CommunityAccountClient? client}) async {
    retries++;
    if (failRetry) throw retryError ?? StateError('revoke failed');
    enter = false;
    forcedState = 'kakao_required';
    invalidate('revoked');
  }

  int refreshes = 0;

  @override
  Future<GateState> refreshNow({bool silent = false}) async {
    refreshes++;
    return state;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeGate gate;
  late FakeAccountServer server;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.fentanest.mysafetyreport/permissions'),
          (call) async => 'test-device',
        );
    gate = _FakeGate();
    addTearDown(gate.dispose);
    server = FakeAccountServer();
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.fentanest.mysafetyreport/permissions'),
          null,
        );
  });

  Future<void> pumpCard(WidgetTester tester) async {
    final auth = StubAuthService()..setPhase(CommunityAccountPhase.disconnected);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: CommunityAccountCard(
              service: auth,
              gate: gate,
              accountClient: server.accountClient(),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('unselected phone shows guidance only, no login or consent entry', (
    tester,
  ) async {
    gate.enter = false;
    await pumpCard(tester);
    expect(find.textContaining('지도 탭의 "지도에 자료 공유하기"'), findsOneWidget);
    expect(find.text('카카오 계정으로 연결'), findsNothing);
    expect(find.text('다른 카카오 계정으로 로그인'), findsNothing);
    expect(find.text('카카오 로그아웃'), findsNothing);
    expect(find.text('다시 로그인'), findsNothing);
    expect(find.text('공유 동의 확인'), findsNothing);
    expect(find.text('동의 내용 보기'), findsNothing);
    expect(find.text('동의 철회'), findsNothing);
    expect(find.text('다시 시도'), findsNothing);
    expect(server.requests, isEmpty, reason: '화면 진입만으로 206 요청 0');
  });

  testWidgets('active sharing shows only revoke', (tester) async {
    gate.enter = true;
    gate.forcedState = 'ok';
    gate.canned = CommunityAccountStatus.parse(statusJson());
    await pumpCard(tester);
    expect(find.text('동의 철회'), findsOneWidget);
    expect(find.text('공유 중'), findsOneWidget);
    expect(find.text('카카오 로그아웃'), findsNothing);
    expect(find.text('공유 동의 확인'), findsNothing);
    expect(find.text('동의 내용 보기'), findsNothing);
    expect(server.requests, isEmpty);
  });

  testWidgets('read-only Fold and an unknown check do not claim this phone is sharing', (tester) async {
    gate.enter = true;
    gate.forcedState = 'ok';
    gate.superseded = true;
    gate.canned = CommunityAccountStatus.parse(statusJson());
    await pumpCard(tester);
    expect(find.text('공유 중'), findsNothing);
    // 안내 줄도 지도·대시보드와 같은 문구를 쓴다(b41). 공유 섹션의 같은 안내가 함께
    // 보일 때는 문장을 두 번 적지 않는다.
    expect(find.text(WriterReconnectNotice.message), findsOneWidget);
    expect(find.textContaining('이 휴대폰에서 보내려면 지도 탭에서'), findsNothing);
    gate.superseded = false;
    gate.forcedState = 'verification_required';
    gate.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.text('공유 중'), findsNothing);
    expect(find.text('이 휴대폰의 공유 상태를 확인하고 있어요.'), findsOneWidget);
    expect(find.text(WriterReconnectNotice.message), findsNothing);
    expect(server.requests, isEmpty);
  });

  testWidgets('revoke asks, runs, and returns to guidance without login', (
    tester,
  ) async {
    gate.enter = true;
    gate.forcedState = 'ok';
    gate.canned = CommunityAccountStatus.parse(statusJson());
    await pumpCard(tester);
    await tester.tap(find.text('동의 철회'));
    await tester.pumpAndSettle();
    // 새 동작 문구. 옛 "카카오 로그인부터 다시 시작"이 없다.
    expect(find.text('동의를 철회할까요?'), findsOneWidget);
    expect(find.textContaining('앱도 계속 쓸 수 있어요'), findsOneWidget);
    expect(find.textContaining('카카오 로그인부터 다시 시작'), findsNothing);
    await tester.tap(find.text('철회'));
    await tester.pumpAndSettle();
    expect(gate.records, 1);
    expect(gate.retries, 1);
    // 철회 뒤: 안내로 돌아가고 로그인 화면으로 가지 않는다.
    expect(find.textContaining('지도 탭의 "지도에 자료 공유하기"'), findsOneWidget);
    expect(find.text('동의 철회'), findsNothing);
  });

  testWidgets('revoke failure is shown and retried', (tester) async {
    gate.enter = true;
    gate.forcedState = 'ok';
    gate.canned = CommunityAccountStatus.parse(statusJson());
    gate.failRetry = true;
    await pumpCard(tester);
    await tester.tap(find.text('동의 철회'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('철회'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('공유 끊기에 실패했어요'),
      findsOneWidget,
    );
    // P2-17: 연결 문제가 아닌 실패에 "인터넷을 확인"을 권하지 않는다.
    expect(find.textContaining('인터넷'), findsNothing);
    expect(find.text('다시 시도'), findsOneWidget);
    await tester.tap(find.text('다시 시도'));
    await tester.pumpAndSettle();
    expect(gate.retries, 2, reason: '다시 시도할 수 있다');
  });

  testWidgets('revoke network failure asks to check the connection', (tester) async {
    gate.enter = true;
    gate.forcedState = 'ok';
    gate.canned = CommunityAccountStatus.parse(statusJson());
    gate.failRetry = true;
    gate.retryError = const SocketException('offline fixture');
    await pumpCard(tester);
    await tester.tap(find.text('동의 철회'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('철회'));
    await tester.pumpAndSettle();
    expect(
      find.text('공유 끊기에 실패했어요. 인터넷을 확인하고 다시 시도해 주세요.'),
      findsOneWidget,
    );
  });

  testWidgets('missing consent info refreshes once and shows no pointless retry', (
    tester,
  ) async {
    gate.enter = true;
    gate.forcedState = 'ok';
    final json = statusJson();
    (json['consent'] as Map).remove('grant_id');
    gate.canned = CommunityAccountStatus.parse(json);
    expect(gate.canned!.consentGrantId, anyOf(isNull, isEmpty));
    await pumpCard(tester);
    final before = gate.refreshes;
    await tester.tap(find.text('동의 철회'));
    await tester.pumpAndSettle();
    expect(gate.refreshes, before + 1, reason: '동의 정보를 다시 받아 본다');
    expect(find.text('동의를 철회할까요?'), findsNothing);
    expect(find.textContaining('동의 정보를 불러오지 못했어요'), findsOneWidget);
    expect(find.text('다시 시도'), findsNothing, reason: '다시 시도할 철회가 없다');
    expect(gate.records, 0);
  });

  test('settings card has no login or consent entry points', () {
    // D219: 연동 진입은 지도 탭 버튼 하나뿐. 카드에 로그인·옛 동의 화면 진입이 없다.
    final src = File(
      'lib/widgets/community_account_card.dart',
    ).readAsStringSync();
    expect(src.contains('startLogin('), isFalse);
    expect(src.contains('CommunityOnboardingScreen('), isFalse);
    expect(src.contains('KakaoLogout.'), isFalse);
    expect(src.contains('카카오 계정으로 연결'), isFalse);
    expect(src.contains('카카오 로그아웃'), isFalse);
    expect(src.contains('공유 동의 확인'), isFalse);
    expect(src.contains('동의 내용 보기'), isFalse);
  });
}
