// 이슈 167: 필수 업데이트 잠금 중에는 ClientNoticeHost가 상단 안내 배너나 필수 안내 창을
// 겹쳐 그리지 않고 표시 기록도 남기지 않아야 한다. 잠금이 풀리면 다시 정상 표시한다.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/client_notice.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/update_requirement.dart';
import 'package:safetyreport/screens/update_required_screen.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/widgets/client_notice_host.dart';
import 'package:safetyreport/widgets/community_account_card.dart'
    show communityAuthNavigatorKey;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../community/fake_account.dart';

/// 트리 구조가 유지되는지 보려고 상태가 있는 표식 위젯을 둔다.
class _Marker extends StatefulWidget {
  const _Marker();

  @override
  State<_Marker> createState() => _MarkerState();
}

class _MarkerState extends State<_Marker> {
  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

Map<String, Object?> _notice(String level, String message) => {
  ...ClientNotice.fallback,
  'level': level,
  'message': message,
  'min_version': {'pc': null, 'mobile': '99.0.0'},
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late CommunityStore store;
  late StubAuthService auth;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    setUpSecureStorage();
    // 저장된 안내가 이 앱 버전(1.0.0)에 적용되도록 최소 버전을 높게 둔다.
    ClientNotice.versionProvider = () async => '1.0.0';
    ClientNotice.current.value = null;
    UpdateRequirement.current.value = UpdateRequirement.unlocked;
    auth = StubAuthService()..setPhase(CommunityAccountPhase.unconfigured);
  });

  tearDown(() {
    UpdateRequirement.current.value = UpdateRequirement.unlocked;
    ClientNotice.current.value = null;
  });

  Future<void> makeStore(WidgetTester tester) async {
    late Directory dir;
    await tester.runAsync(() async {
      dir = await Directory.systemTemp.createTemp('notice_lock');
      store = await CommunityStore.open(
        scopeRoot: '${dir.path}/community.db.scope',
        path: '${dir.path}/community.db',
        factory: databaseFactoryFfi,
      );
    });
    addTearDown(() async {
      await tester.runAsync(() async {
        await CommunityStore.closeForTest('${dir.path}/community.db');
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });
    });
  }

  Future<void> seed(WidgetTester tester, Map<String, Object?> notice) async {
    await tester.runAsync(() async {
      await store.setMeta('client_notice', jsonEncode(notice));
    });
  }

  bool loaded(String message) =>
      ClientNotice.current.value?['message'] == message;

  Future<bool> shown(
    WidgetTester tester,
    Map<String, Object?> notice,
  ) async =>
      await tester.runAsync(() => ClientNotice.shownRecently(store, notice)) ??
      true;

  // 호스트의 저장소 읽기는 실제 SQLite isolate 에서 끝난다. 고정 시간을 기다리지 않고
  // 조건이 만족될 때까지 실제 이벤트 루프와 프레임을 번갈아 돌린다.
  Future<void> settleUntil(
    WidgetTester tester,
    bool Function() done,
    String what,
  ) async {
    for (var i = 0; i < 300 && !done(); i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(done(), isTrue, reason: 'never reached: $what');
  }

  // 표시하지 않아야 하는 경우: 호스트의 비동기 저장소 읽기와 표시 시도가 모두 끝날 시간을 준 뒤에 본다.
  // (억제를 빼면 이 사이에 배너·창이 나타나 시험이 실패한다.)
  Future<void> drainHost(WidgetTester tester) async {
    for (var i = 0; i < 40; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump(const Duration(milliseconds: 10));
    }
  }

  Widget app({required bool suppress, required Widget home}) => MaterialApp(
    navigatorKey: communityAuthNavigatorKey,
    builder: (context, child) => ClientNoticeHost(
      store: store,
      openStoreWhenMissing: false,
      suppressNotice: suppress,
      child: child ?? const SizedBox.shrink(),
    ),
    home: home,
  );

  testWidgets('잠금 중 info 배너는 그리지 않고 표시 기록도 남기지 않는다', (tester) async {
    await makeStore(tester);
    const locked = UpdateRequirement(locked: true, minVersion: '99.0.0');
    await seed(tester, _notice('info', '합성 정보 배너'));
    UpdateRequirement.current.value = locked;

    await tester.pumpWidget(
      app(
        suppress: UpdateRequirement.isLocked,
        home: UpdateRequiredScreen(requirement: locked, auth: auth),
      ),
    );
    await settleUntil(tester, () => loaded('합성 정보 배너'), 'notice load');
    await drainHost(tester);

    expect(find.byKey(const Key('updateRequiredScreen')), findsOneWidget);
    expect(find.text('합성 정보 배너'), findsNothing);
    expect(find.text('스토어 열기'), findsNothing);
    expect(find.byIcon(Icons.close), findsNothing);
    expect(await shown(tester, ClientNotice.current.value!), isFalse);
  });

  testWidgets('잠금 중 required 안내 창을 중복으로 띄우지 않고 기록도 남기지 않는다', (tester) async {
    await makeStore(tester);
    const locked = UpdateRequirement(locked: true, minVersion: '99.0.0');
    await seed(tester, _notice('required', '합성 필수 안내'));
    UpdateRequirement.current.value = locked;

    await tester.pumpWidget(
      app(
        suppress: UpdateRequirement.isLocked,
        home: UpdateRequiredScreen(requirement: locked, auth: auth),
      ),
    );
    await settleUntil(tester, () => loaded('합성 필수 안내'), 'notice load');
    await drainHost(tester);

    expect(find.byKey(const Key('updateRequiredScreen')), findsOneWidget);
    expect(find.text('앱 업데이트 안내'), findsNothing);
    expect(find.byType(AlertDialog), findsNothing);
    expect(await shown(tester, ClientNotice.current.value!), isFalse);
  });

  testWidgets('잠금이 걸리면 배너가 즉시 사라지고 풀리면 다시 보인다', (tester) async {
    await makeStore(tester);
    await seed(tester, _notice('warning', '합성 경고 배너'));
    UpdateRequirement.current.value = UpdateRequirement.unlocked;

    await tester.pumpWidget(
      app(
        suppress: UpdateRequirement.isLocked,
        home: const Scaffold(body: Text('신고내역')),
      ),
    );
    await settleUntil(
      tester,
      () => find.text('합성 경고 배너').evaluate().isNotEmpty,
      'banner',
    );
    expect(find.text('합성 경고 배너'), findsOneWidget);
    expect(find.text('스토어 열기'), findsOneWidget);

    UpdateRequirement.current.value = const UpdateRequirement(
      locked: true,
      minVersion: '99.0.0',
    );
    await tester.pump();
    expect(find.text('합성 경고 배너'), findsNothing);
    expect(find.text('스토어 열기'), findsNothing);

    // 안내 값은 그대로 남아 있으므로 잠금이 풀리면 다시 보여야 한다.
    UpdateRequirement.current.value = UpdateRequirement.unlocked;
    await tester.pump();
    await settleUntil(
      tester,
      () => find.text('합성 경고 배너').evaluate().isNotEmpty,
      'banner again',
    );
    expect(find.text('합성 경고 배너'), findsOneWidget);
    expect(ClientNotice.current.value?['message'], '합성 경고 배너');
  });

  testWidgets('suppressNotice=true도 잠금 없이 숨기고, false로 바꾸면 다시 보인다', (tester) async {
    await makeStore(tester);
    await seed(tester, _notice('info', '합성 억제 배너'));
    UpdateRequirement.current.value = UpdateRequirement.unlocked;

    var suppress = true;
    Widget build() => MaterialApp(
      navigatorKey: communityAuthNavigatorKey,
      builder: (context, child) => ClientNoticeHost(
        store: store,
        openStoreWhenMissing: false,
        suppressNotice: suppress,
        child: child ?? const SizedBox.shrink(),
      ),
      home: const Scaffold(body: Text('신고내역')),
    );

    await tester.pumpWidget(build());
    await settleUntil(tester, () => loaded('합성 억제 배너'), 'notice load');
    await drainHost(tester);
    expect(find.text('합성 억제 배너'), findsNothing);
    expect(find.text('스토어 열기'), findsNothing);

    suppress = false;
    await tester.pumpWidget(build());
    await settleUntil(
      tester,
      () => find.text('합성 억제 배너').evaluate().isNotEmpty,
      'banner after release',
    );
    expect(find.text('합성 억제 배너'), findsOneWidget);
  });

  testWidgets('잠금을 토글해도 ClientNoticeHost 아래 위젯 상태는 그대로다', (tester) async {
    await makeStore(tester);
    UpdateRequirement.current.value = UpdateRequirement.unlocked;

    Widget build() => MaterialApp(
      navigatorKey: communityAuthNavigatorKey,
      builder: (context, child) => ClientNoticeHost(
        store: store,
        openStoreWhenMissing: false,
        suppressNotice: UpdateRequirement.isLocked,
        child: Column(
          children: [
            const _Marker(),
            Expanded(child: child ?? const SizedBox.shrink()),
          ],
        ),
      ),
      home: ValueListenableBuilder<UpdateRequirement>(
        valueListenable: UpdateRequirement.current,
        builder: (context, requirement, _) => requirement.locked
            ? UpdateRequiredScreen(requirement: requirement, auth: auth)
            : const Scaffold(body: Text('신고내역')),
      ),
    );

    await tester.pumpWidget(build());
    final state = tester.state<_MarkerState>(find.byType(_Marker));
    expect(find.text('신고내역'), findsOneWidget);

    UpdateRequirement.current.value = const UpdateRequirement(
      locked: true,
      minVersion: '99.0.0',
    );
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const Key('updateRequiredScreen')), findsOneWidget);
    expect(
      identical(tester.state<_MarkerState>(find.byType(_Marker)), state),
      isTrue,
    );

    UpdateRequirement.current.value = UpdateRequirement.unlocked;
    await tester.pump();
    await tester.pump();
    expect(find.text('신고내역'), findsOneWidget);
    expect(
      identical(tester.state<_MarkerState>(find.byType(_Marker)), state),
      isTrue,
    );
  });
}
