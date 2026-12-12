import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/notify/user_action_notifier.dart';
import 'package:safetyreport/services/community_auth_service.dart';

import '../fake_account.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  group('community gate refresh', () {
    late Directory directory;
    late String path;
    late CommunityStore store;
    late StubAuthService auth;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      setUpSecureStorage();
      directory = await Directory.systemTemp.createTemp('gate_refresh_test');
      path = '${directory.path}/community.db';
      store = await CommunityStore.open(
        scopeRoot: '$path.scope',
        path: path,
        factory: databaseFactoryFfi,
      );
      auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
    });
    tearDown(() async {
      await CommunityStore.closeForTest(path);
      await directory.delete(recursive: true);
    });

    CommunityGate gate(FakeAccountServer server) {
      final value = CommunityGate(
        checkDataOwner: ownerOk,
        serverGate: pcGateOk,
        config: testAuthConfig(),
        auth: auth,
        store: store,
        accountClient: server.accountClient(),
        configStatus: () => 'ok',
        appMode: () => 'standalone',
        officialAccountId: () async => 'User@Example.com',
      );
      addTearDown(() async {
        value.dispose();
        await value.idleForTest();
      });
      return value;
    }

    Map<String, Object?> allowedStatus() {
      final value = statusJson();
      value['gate'] = {
        'kakao': true,
        'consent': true,
        'can_enter': true,
        'reasons': <Object?>[],
      };
      return value;
    }

    test('an allowed status opens the gate and a repeated silent refresh '
        'keeps the same result without notifying', () async {
      final server = FakeAccountServer(status: allowedStatus);
      final value = gate(server);

      final first = await value.refreshNow();
      expect(first.state, 'ok');
      expect(first.canEnter, isTrue);
      expect(value.canEnter, isTrue);
      expect(server.statusCalls, 1);

      var notified = 0;
      value.addListener(() => notified++);
      await value.refreshNow(silent: true);
      expect(server.statusCalls, 2);
      expect(notified, 0);

      value.invalidate('poll');
      await value.refreshNow(silent: true);
      expect(server.statusCalls, 3);
      expect(value.canEnter, isTrue);
    });

    test('an explicit invalidate forces a new server read and a changed state '
        'notifies', () async {
      var current = allowedStatus();
      final server = FakeAccountServer(status: () => current);
      final value = gate(server);
      await value.refreshNow();

      var notified = 0;
      value.addListener(() => notified++);
      current = statusJson(consentState: 'revoked');
      current['gate'] = {
        'kakao': true,
        'consent': false,
        'can_enter': false,
        'reasons': ['consent_required'],
      };
      value.invalidate('revoked');
      final next = await value.refreshNow();

      expect(server.statusCalls, 2);
      expect(next.canEnter, isFalse);
      expect(value.canEnter, isFalse);
      expect(notified, greaterThan(0));
    });

    test('one service-unavailable status keeps the gate closed, and the next '
        'read opens it', () async {
      final server = FakeAccountServer(status: allowedStatus)
        ..statusFailures = 1;
      final value = gate(server);

      final failed = await value.refreshNow();
      expect(failed.canEnter, isFalse);
      expect(server.statusCalls, 1);

      final recovered = await value.refreshNow();
      expect(recovered.canEnter, isTrue);
      expect(server.statusCalls, 2);
    });

    test('takeover outcomes and the unknown-outcome notice are fixed values',
        () {
      expect(TakeoverOutcome.values, [
        TakeoverOutcome.succeeded,
        TakeoverOutcome.rejectedBeforeCommit,
        TakeoverOutcome.ambiguousAfterSend,
        TakeoverOutcome.scopeChanged,
        TakeoverOutcome.superseded,
      ]);
      expect(
        takeoverCheckingMessage,
        '공유를 옮겼는지 확인하고 있어요. 서버에는 이미 반영됐을 수 있어요. '
        '같은 휴대폰에서 다시 눌러 확인해 주세요.',
      );
    });
  });

  group('user action notifier', () {
    late Future<bool> Function() previousPermission;
    late Future<void> Function(Map<String, Object?>) previousShow;
    late bool granted;
    late List<Map<String, Object?>> shown;

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      previousPermission = UserActionNotifier.permissionGranted;
      previousShow = UserActionNotifier.show;
      granted = true;
      shown = [];
      UserActionNotifier.permissionGranted = () async => granted;
      UserActionNotifier.show = (args) async => shown.add(args);
    });
    tearDown(() {
      UserActionNotifier.permissionGranted = previousPermission;
      UserActionNotifier.show = previousShow;
    });

    test('the reason table, event prefix and daily prefs keys are fixed', () {
      expect(UserActionNotifier.reasons, [
        'update_required',
        'writer_superseded',
        'official_login_required',
        'stale_holds',
        'optimize_blocked_background',
        'community_check_required',
        'community_login_required',
        'community_consent_required',
        'community_account_blocked',
      ]);
      expect(
        UserActionNotifier.eventType('community_login_required'),
        'user_action_community_login_required',
      );
      expect(UserActionNotifier.prefsLastDay('stale_holds'),
          'user_action.last_day.stale_holds');
      expect(UserActionNotifier.prefsItems, 'user_action.items');
      expect(UserActionNotifier.prefsAlert, 'user_action_alert');
      expect(
        UserActionNotifier.notificationText('stale_holds', count: 0),
        '30일 넘게 공유하지 못한 신고가 0건 있어요. 앱에서 확인해 주세요.',
      );
      expect(
        UserActionNotifier.notificationText('writer_superseded'),
        '다른 휴대폰에서 공유를 시작해 이 휴대폰은 공유를 멈췄어요. 앱에서 다시 연결해 주세요.',
      );
      expect(
        UserActionNotifier.notificationText('optimize_blocked_background'),
        '신고 공유를 이어 가려면 앱을 한 번 열어 주세요.',
      );
      expect(UserActionNotifier.notificationText('unknown'), '');
    });

    test('one notification per reason per day, in the approved arg shape',
        () async {
      await UserActionNotifier.evaluate(
        backfillReason: UserActionNotifier.reasonOfficialLogin,
        officialLoginManual: true,
        optimizeBlockedInBackground: false,
        staleHolds: 3,
        updateRequired: false,
      );

      expect(UserActionNotifier.items.value, [
        const UserActionItem(UserActionNotifier.reasonOfficialLogin),
        const UserActionItem(UserActionNotifier.reasonStaleHolds, count: 3),
      ]);
      expect(shown, [
        {
          'title': '나만의 안전신문고',
          'body': '안전신문고 로그인이 필요해요. 앱에서 다시 로그인해 주세요.',
          'nav_tab': 0,
          'event_type': 'user_action_official_login_required',
          'scope': '',
        },
        {
          'title': '나만의 안전신문고',
          'body': '30일 넘게 공유하지 못한 신고가 3건 있어요. 앱에서 확인해 주세요.',
          'nav_tab': 0,
          'event_type': 'user_action_stale_holds',
          'scope': '',
        },
      ]);

      await UserActionNotifier.evaluate(
        backfillReason: UserActionNotifier.reasonOfficialLogin,
        officialLoginManual: true,
        optimizeBlockedInBackground: false,
        staleHolds: 3,
        updateRequired: false,
      );
      expect(shown, hasLength(2));

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('user_action.last_day.stale_holds'), isNotEmpty);
      expect(prefs.getString('user_action.items'), isNotEmpty);
      expect(await UserActionNotifier.load(), UserActionNotifier.items.value);
    });

    test('a withdrawn permission keeps the in-app items but posts nothing',
        () async {
      granted = false;
      await UserActionNotifier.evaluate(
        backfillReason: null,
        officialLoginManual: false,
        optimizeBlockedInBackground: true,
        staleHolds: 0,
        updateRequired: true,
      );
      expect(UserActionNotifier.items.value, [
        const UserActionItem(UserActionNotifier.reasonUpdateRequired),
        const UserActionItem(UserActionNotifier.reasonOptimizeBlocked),
      ]);
      expect(shown, isEmpty);
    });

    test('clearing every reason empties the items and sends clear notices',
        () async {
      await UserActionNotifier.evaluate(
        backfillReason: null,
        officialLoginManual: false,
        optimizeBlockedInBackground: true,
        staleHolds: 0,
        updateRequired: false,
      );
      await UserActionNotifier.clear();
      expect(UserActionNotifier.items.value, isEmpty);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(UserActionNotifier.prefsItems), isNull);
    });

    test('a writer superseded notice is not posted anonymously', () async {
      await UserActionNotifier.setWriterSuperseded(true);
      expect(UserActionNotifier.items.value, [
        const UserActionItem(UserActionNotifier.reasonWriterSuperseded),
      ]);
      expect(shown, isEmpty);
    });
  });
}
