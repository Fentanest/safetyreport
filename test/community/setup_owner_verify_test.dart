// 첫 실행 순서: 실제 안전신문고 로그인 → 직접 카카오 주인 확인 → 주인 기록 → 설정 적용.
// 취소·실패는 그 단계에서 다시 시도한다(건너뛰기 없음, 기존 자료 삭제 0).
// 206·카카오 SDK를 쓰지 않는다(FakeLocalOwnerIdentity + loginOverride + 주인 대조 주입).
// 실제 DB 동작은 test/storage/account_owner_test.dart가 맡는다 — 위젯 시험(FakeAsync
// zone)에서 실제 SQLite I/O가 멈추는 것을 피한다(3X-NEWINSTALL-TEST-HANG과 같은 부류).
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../support/kakao_owner.dart';
import '../support/pump_until.dart';

import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/setup_screen.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:safetyreport/services/pending_standalone_credentials.dart';
import 'package:safetyreport/services/server_restore_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Provider extends ReportProvider {
  _Provider(this.events);

  final List<String> events;

  @override
  Future<void> setStandaloneConfig(
    String username, {
    required String phoneNumber,
    bool isDemoMode = false,
    Future<bool> Function()? confirmAccountReset,
  }) async {
    events.add('activate:$username:$phoneNumber:demo=$isDemoMode');
  }

  @override
  Future<void> refreshAll() async {}
}

/// 메모리 주인 DB: check/adopt의 실제 동작과 같은 판정만 한다.
class _MemoryOwner {
  String? owner;
  bool quarantined = false;

  Future<String> check(String memberId) async {
    if (quarantined) return 'quarantined';
    if (owner == null) return 'empty';
    return owner == memberId ? 'ok' : 'mismatch';
  }

  Future<String> adopt(String memberId) async {
    if (quarantined) return 'quarantined';
    if (owner == null) {
      owner = memberId;
      return 'ok';
    }
    return owner == memberId ? 'ok' : 'mismatch';
  }
}

class _FailingOwnerCredentialStorage extends FlutterSecureStorage {
  bool failOwnerWrite = true;

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) {
    if (failOwnerWrite && key == 'local_owner_kakao_accepted_v1') {
      throw StateError('fixture storage failure');
    }
    return super.write(key: key, value: value);
  }
}

/// 공식 로그인·주인 확인 흐름이 다음 단계에 닿을 때까지 기다린다.
/// 완료 신호: 로그인 버튼이 '로그인 중...'을 벗어나거나(흐름 종료),
/// 카카오 확인 대화상자가 떠서(다음 입력 대기) 화면이 멈춘다.
Future<void> _waitLoginStep(WidgetTester tester, {required String reason}) async {
  await pumpUntil(
    tester,
    () =>
        find.byType(AlertDialog).evaluate().isNotEmpty ||
        find.text('로그인 중...').evaluate().isEmpty,
    reason: reason,
  );
}

Future<void> _settleLogin(WidgetTester tester) async {
  await tester.tap(find.text('로그인'));
  await _waitLoginStep(tester, reason: '로그인 뒤 주인 확인 단계');
}

Future<void> _enterLogin(WidgetTester tester) async {
  await tester.enterText(find.widgetWithText(TextField, '아이디'), 'user');
  await tester.enterText(find.widgetWithText(TextField, '비밀번호'), 'pw1');
  await tester.enterText(
    find.widgetWithText(TextField, '휴대폰번호'),
    '010-1234-5678',
  );
  await _settleLogin(tester);
}

Future<void> _tapRetry(WidgetTester tester) async {
  await tester.tap(find.byKey(const Key('setupOwnerRetry')));
  await _waitLoginStep(tester, reason: '주인 확인 다시 시도 결과');
}

void main() {
  late List<String> events;
  late _Provider provider;
  late _MemoryOwner db;

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    events = [];
    provider = _Provider(events);
    db = _MemoryOwner();
    SetupScreen.standaloneLoginOverride = (u, p) async =>
        events.add('login:$u:$p');
    SetupScreen.ownerCheckOverride = db.check;
    SetupScreen.ownerAdoptOverride = db.adopt;
    SetupScreen.lastOwnerWasEmptyForTest = null;
    SetupScreen.lastRestoreIdTokenPresentForTest = null;
    SetupScreen.restoreNonceOverride = null;
    addTearDown(() {
      SetupScreen.standaloneLoginOverride = null;
      SetupScreen.ownerCheckOverride = null;
      SetupScreen.ownerAdoptOverride = null;
      SetupScreen.restoreNonceOverride = null;
    });
  });

  Widget app({
    LocalOwnerIdentity? owner,
    PendingStandaloneCredentials? carried,
    void Function(AppMode)? onModeSelected,
    AppMode? initialMode,
  }) {
    return MultiProvider(
      providers: [ChangeNotifierProvider<ReportProvider>.value(value: provider)],
      child: MaterialApp(
        home: SetupScreen(
          initialMode:
              initialMode ?? (onModeSelected == null ? AppMode.standalone : null),
          credentials: carried,
          onModeSelected: onModeSelected,
          localOwnerIdentity: owner,
        ),
      ),
    );
  }

  testWidgets('official login then owner check then activate', (tester) async {
    await tester.pumpWidget(
      app(owner: FakeLocalOwnerIdentity(memberId: '12345')),
    );
    await tester.pumpAndSettle();
    await _enterLogin(tester);
    expect(events, [
      'login:user:pw1',
      'activate:user:01012345678:demo=false',
    ]);
    expect(db.owner, '12345');
  });

  testWidgets('empty owner DB keeps the pre-adopt empty verdict (P0-1)', (
    tester,
  ) async {
    await tester.pumpWidget(
      app(owner: FakeLocalOwnerIdentity(memberId: '12345')),
    );
    await tester.pumpAndSettle();
    await _enterLogin(tester);
    expect(db.owner, '12345');
    // adoptOwnerIfEmpty 가 verdict 를 'ok' 로 바꾸기 전의 'empty' 를 기록해야
    // 첫 실행 서버 복원 제안이 뜬다. 수리를 빼면 false 가 되어 실패한다.
    expect(SetupScreen.lastOwnerWasEmptyForTest, isTrue);
  });

  for (final alreadyAuthorized in [true, false]) {
    testWidgets(
      'Talk requires app confirmation, already authorized=$alreadyAuthorized',
      (tester) async {
        final backend = FakeDirectKakaoBackend()..nickname = '같은 이름';
        final authorization = Completer<void>();
        final owner = DirectKakaoOwner(
          backend: backend,
          nativeAppKey: 'test-key',
        );
        // Both the immediate return and the longer Kakao authorization return
        // converge on the same on-device confirmation.
        backend.beforeLogin = alreadyAuthorized
            ? null
            : () => authorization.future;
        await tester.pumpWidget(app(owner: owner));
        await _enterLogin(tester);
        expect(find.text('카카오톡으로 로그인'), findsOneWidget);
        expect(find.text('카카오계정 직접 입력'), findsOneWidget);
        await tester.tap(find.text('카카오톡으로 로그인'));
        if (alreadyAuthorized) {
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
        } else {
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
        }
        expect(db.owner, isNull);
        expect(await owner.currentKakaoId(), isNull);
        if (!alreadyAuthorized) {
          expect(find.text('이 카카오 계정을 이 휴대폰에 연결할까요?'), findsNothing);
          authorization.complete();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
        }
        expect(find.text('이 카카오 계정을 이 휴대폰에 연결할까요?'), findsOneWidget);
        expect(find.text('같은 이름'), findsNothing);
        expect(find.textContaining('앱 회원번호 $testKakaoId'), findsOneWidget);
        expect(db.owner, isNull);
        expect(await owner.currentKakaoId(), isNull);
        await tester.tap(find.text('이 계정 연결하기'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(db.owner, testKakaoId);
        expect(await owner.currentKakaoId(), testKakaoId);
      },
    );
  }

  testWidgets(
    'restore accept keeps the id token and stores no Kakao credential (r2 P0)',
    (tester) async {
      final backend = FakeDirectKakaoBackend();
      final owner = DirectKakaoOwner(
        backend: backend,
        nativeAppKey: 'test-key',
      );
      SetupScreen.restoreNonceOverride = () async => ServerRestoreNonce(
        nonce: 'server-nonce',
        expiresAt: DateTime.utc(2099),
        serverTime: DateTime.utc(2026),
      );
      await tester.pumpWidget(app(owner: owner));
      await tester.pumpAndSettle();
      await _enterLogin(tester);
      await tester.tap(find.text('카카오톡으로 로그인'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('이 계정 연결하기'));
      await _waitLoginStep(tester, reason: '복원 accept 뒤 주인 기록');
      // 빈 DB 신규 채택이므로 복원용 accept 가 타야 하고, 로그인 id_token 은
      // 메모리 홀더에 살아 있어야 한다. 수리를 빼면 accept 가 토큰을 지워 false.
      expect(SetupScreen.lastOwnerWasEmptyForTest, isTrue);
      expect(SetupScreen.lastRestoreIdTokenPresentForTest, isTrue);
      expect(db.owner, testKakaoId);
      // acceptForRestore 는 보안 저장소에 카카오 교환 자격을 쓰지 않는다(F2).
      // 다만 확인된 주인 표식은 남겨 두 번째 화면이 같은 주인을 확인하게 한다(F1).
      expect(await owner.currentKakaoId(), testKakaoId);
      expect(await owner.acceptedCredential(testKakaoId), isNull);
    },
  );

  // F1: 실제 첫 실행은 두 화면 흐름이다(첫 화면 로그인 → 권한 → 둘째 화면).
  // 복원 경로로 확인한 주인이 표식을 남기지 않으면 둘째 화면이 같은 주인을
  // 확인하지 못해 공식·카카오 로그인을 다시 하고 복원 제안도 사라진다.
  testWidgets(
    'the real two-screen first run keeps one login and still offers the backup (F1)',
    (tester) async {
      final backend = FakeDirectKakaoBackend();
      final owner = DirectKakaoOwner(
        backend: backend,
        nativeAppKey: 'test-key',
      );
      SetupScreen.restoreNonceOverride = () async => ServerRestoreNonce(
        nonce: 'server-nonce',
        expiresAt: DateTime.utc(2099),
        serverTime: DateTime.utc(2026),
      );
      SetupScreen.restoreClientOverride = () => ServerRestoreClient(
        origin: Uri.parse('https://example.test'),
        client: MockClient((_) async => http.Response('{}', 503)),
      );
      addTearDown(() => SetupScreen.restoreClientOverride = null);
      final carried = PendingStandaloneCredentials();
      AppMode? selected;

      // 첫 화면: 공식 로그인 1회 → 카카오 로그인 1회 → 주인 채택 → 모드 선택.
      await tester.pumpWidget(
        app(
          owner: owner,
          carried: carried,
          onModeSelected: (mode) => selected = mode,
        ),
      );
      await tester.pumpAndSettle();
      await _enterLogin(tester);
      await tester.tap(find.text('카카오톡으로 로그인'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('이 계정 연결하기'));
      await _waitLoginStep(tester, reason: '첫 화면의 모드 선택 전환');
      expect(selected, AppMode.standalone);
      expect(events.where((e) => e.startsWith('login:')), hasLength(1));
      expect(backend.attempts, hasLength(1));
      expect(await owner.currentKakaoId(), testKakaoId);
      expect(await owner.acceptedCredential(testKakaoId), isNull);
      // 둘째 화면: 같은 입력을 이어받아 다시 로그인하지 않고 설정을 적용하며,
      // 빈 DB 복원 제안 대화상자까지 실제로 도달한다.
      // 실제 앱은 _SetupFlow(권한 화면)를 거쳐 새 State 로 다시 연다. 위젯 시험도
      // 같은 State 재사용을 피하려고 한 번 비운 뒤 새 화면을 세운다.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.pumpWidget(
        app(
          owner: owner,
          carried: carried,
          initialMode: AppMode.standalone,
        ),
      );
      await tester.pump();
      // 완료 신호: 둘째 화면이 빈 DB 복원 제안을 띄운다.
      await pumpUntil(
        tester,
        () => find.text('서버에 백업된 신고를 받아올까요?').evaluate().isNotEmpty,
        reason: '빈 DB 복원 제안 대화상자',
      );
      expect(
        find.text('서버에 백업된 신고를 받아올까요?'),
        findsOneWidget,
        reason:
            'events=$events present=${SetupScreen.lastRestoreIdTokenPresentForTest} '
            'carriedEmpty=${carried.isEmpty}',
      );
      await tester.tap(find.text('건너뛰기'));
      await tester.pumpAndSettle();

      // 값 단언: 공식 로그인 1회, 카카오 로그인 1회, 제안 1회.
      expect(events.where((e) => e.startsWith('login:')), hasLength(1));
      expect(backend.attempts, hasLength(1));
      expect(find.text('서버에 백업된 신고를 받아올까요?'), findsNothing);
      expect(events.last, 'activate:user:01012345678:demo=false');
      expect(await owner.currentKakaoId(), testKakaoId);
      expect(await owner.acceptedCredential(testKakaoId), isNull);
    },
  );

  testWidgets(
    'failed protected save cannot stamp a blank DB or block the next choice',
    (tester) async {
      final storage = _FailingOwnerCredentialStorage();
      final backend = FakeDirectKakaoBackend();
      final owner = DirectKakaoOwner(
        backend: backend,
        nativeAppKey: 'test-key',
        storage: storage,
      );
      await tester.pumpWidget(app(owner: owner));
      await _enterLogin(tester);
      await tester.tap(find.text('카카오톡으로 로그인'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('이 계정 연결하기'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(db.owner, isNull);
      expect(await owner.currentKakaoId(), isNull);
      expect(events, ['login:user:pw1']);
      expect(find.text('로그인 방법 선택'), findsOneWidget);

      storage.failOwnerWrite = false;
      backend.memberId++;
      await _tapRetry(tester);
      await tester.tap(find.text('카카오계정 직접 입력'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('이 계정 연결하기'));
      await tester.pumpAndSettle();
      expect(db.owner, '${backend.memberId}');
      expect(await owner.currentKakaoId(), db.owner);
    },
  );

  testWidgets(
    'direct choice can replace the pending account or go back with zero writes',
    (tester) async {
      final backend = FakeDirectKakaoBackend()..talkInstalled = false;
      final owner = DirectKakaoOwner(
        backend: backend,
        nativeAppKey: 'test-key',
      );
      await tester.pumpWidget(app(owner: owner));
      await _enterLogin(tester);
      expect(find.text('카카오톡으로 로그인'), findsNothing);
      await tester.tap(find.text('카카오계정 직접 입력'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.textContaining('앱 회원번호 $testKakaoId'), findsOneWidget);
      await tester.tap(find.text('다시 선택'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      backend.memberId++;
      await tester.tap(find.text('카카오계정 직접 입력'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.textContaining('앱 회원번호 ${backend.memberId}'), findsOneWidget);
      expect(backend.attempts.map((a) => a.$1), [
        KakaoLoginMethod.account,
        KakaoLoginMethod.account,
      ]);
      expect(backend.attempts.first.$2 == backend.attempts.last.$2, isFalse);
      await tester.binding.handlePopRoute();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(db.owner, isNull);
      expect(await owner.currentKakaoId(), isNull);
    },
  );

  testWidgets('leaving the confirmation before acceptance leaves no owner', (
    tester,
  ) async {
    final owner = DirectKakaoOwner(
      backend: FakeDirectKakaoBackend(),
      nativeAppKey: 'test-key',
    );
    await tester.pumpWidget(app(owner: owner));
    await _enterLogin(tester);
    await tester.tap(find.text('카카오톡으로 로그인'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('이 카카오 계정을 이 휴대폰에 연결할까요?'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(db.owner, isNull);
    final restarted = DirectKakaoOwner(nativeAppKey: 'test-key');
    expect(await restarted.currentKakaoId(), isNull);
  });

  testWidgets('owner cancel stays and retry continues', (tester) async {
    final fake = FakeLocalOwnerIdentity();
    fake.answer(const LocalOwnerCancelled());
    await tester.pumpWidget(app(owner: fake));
    await tester.pumpAndSettle();
    await _enterLogin(tester);
    expect(events, ['login:user:pw1']);
    expect(find.textContaining('취소했어요'), findsOneWidget);
    expect(find.byKey(const Key('setupOwnerRetry')), findsOneWidget);
    expect(find.text('로그인 방법 선택'), findsOneWidget);

    fake.answer(const LocalOwnerVerified('12345'));
    await _tapRetry(tester);
    expect(events.last, 'activate:user:01012345678:demo=false');
    expect(db.owner, '12345');
  });

  testWidgets('owner network failure stays and retry continues', (tester) async {
    final fake = FakeLocalOwnerIdentity();
    fake.answer(const LocalOwnerFailure(LocalOwnerFailureKind.network));
    await tester.pumpWidget(app(owner: fake));
    await tester.pumpAndSettle();
    await _enterLogin(tester);
    expect(events, ['login:user:pw1']);
    expect(find.textContaining('연결하지 못했어요'), findsOneWidget);

    fake.answer(const LocalOwnerVerified('12345'));
    await _tapRetry(tester);
    expect(events.last, 'activate:user:01012345678:demo=false');
  });

  testWidgets('owner mismatch does not activate or overwrite owner', (
    tester,
  ) async {
    db.owner = '99999';
    await tester.pumpWidget(
      app(owner: FakeLocalOwnerIdentity(memberId: '12345')),
    );
    await tester.pumpAndSettle();
    await _enterLogin(tester);
    expect(events, ['login:user:pw1']);
    expect(find.textContaining('연결된 계정과 달라요'), findsOneWidget);
    expect(events.where((e) => e.startsWith('activate:')), isEmpty);
    expect(db.owner, '99999');
  });

  testWidgets('quarantined owner stays without wiping data', (tester) async {
    db.quarantined = true;
    await tester.pumpWidget(
      app(owner: FakeLocalOwnerIdentity(memberId: '12345')),
    );
    await tester.pumpAndSettle();
    await _enterLogin(tester);
    expect(events, ['login:user:pw1']);
    expect(find.textContaining('바로 로그인할 수 없어요'), findsOneWidget);
    expect(
      find.textContaining('아래에서 서버 백업으로 복원하거나, 예전 자료를 비우고 새로 시작해 주세요.'),
      findsOneWidget,
    );
    expect(events.where((e) => e.startsWith('activate:')), isEmpty);
  });

  // 확인자 인자를 비우면 제품 확인자(DirectKakaoOwner.instance)가 쓰인다.
  // 시험 빌드에는 카카오 앱 키가 없어 그 확인자가 '준비 중'으로 멈춘다 —
  // 주인 단계를 건너뛰고 모드를 켜지 않는다.
  testWidgets('default Kakao owner without an app key stops without skipping', (
    tester,
  ) async {
    SetupScreen.ownerCheckOverride = null;
    SetupScreen.ownerAdoptOverride = null;
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    await _enterLogin(tester);
    expect(events, ['login:user:pw1']);
    // 키 없음은 다시 눌러도 풀리지 않는 앱 설정 오류다(총괄 지시 2026-11-15): 사실대로 알린다.
    expect(find.textContaining('앱 설정 오류'), findsOneWidget);
    expect(find.textContaining('다시 눌러 주세요'), findsNothing);
    expect(events.where((e) => e.startsWith('activate:')), isEmpty);
  });

  testWidgets('first screen logs in for real and carries verified login', (
    tester,
  ) async {
    final carried = PendingStandaloneCredentials();
    AppMode? selected;
    await tester.pumpWidget(
      app(
        owner: FakeLocalOwnerIdentity(memberId: '12345'),
        carried: carried,
        onModeSelected: (mode) => selected = mode,
      ),
    );
    await tester.pumpAndSettle();
    await _enterLogin(tester);
    expect(events, ['login:user:pw1']);
    expect(selected, AppMode.standalone);
    expect(carried.officialLoginDone, isTrue);
    expect(carried.ownerMemberId, '12345');
  });

  testWidgets('carried verified login applies config without logging in again', (
    tester,
  ) async {
    final carried = PendingStandaloneCredentials();
    carried.set(
      username: 'user',
      password: 'pw1',
      phone: '010-1234-5678',
      officialLoginDone: true,
      ownerMemberId: '12345',
    );
    await tester.pumpWidget(
      app(owner: FakeLocalOwnerIdentity(memberId: '12345'), carried: carried),
    );
    await tester.pumpAndSettle();
    // 자동 진행: 공식 로그인을 되풀이하지 않고 설정을 적용한다.
    expect(events.where((e) => e.startsWith('login:')), isEmpty);
    expect(events, ['activate:user:01012345678:demo=false']);
  });

  test('PendingStandaloneCredentials matches verified login only', () {
    final carried = PendingStandaloneCredentials();
    expect(carried.isEmpty, isTrue);
    carried.set(
      username: 'user',
      password: 'pw1',
      phone: '010-1234-5678',
      officialLoginDone: true,
      ownerMemberId: '12345',
    );
    expect(carried.matchesVerified('user', '12345'), isTrue);
    expect(carried.matchesVerified('other', '12345'), isFalse);
    expect(carried.matchesVerified('user', '99999'), isFalse);
    expect(carried.matchesVerified('user', null), isFalse);
    carried.clear();
    expect(carried.isEmpty, isTrue);
    expect(carried.matchesVerified('user', '12345'), isFalse);
  });
}
