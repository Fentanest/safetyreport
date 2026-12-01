import '../support/pump_until.dart';
import '../community/sharing_fixture.dart';
// ignore_for_file: depend_on_referenced_packages
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:safetyreport/community/capture/reconnect_outbox.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/community_wiring.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/notify/user_action_notifier.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/community/upload/upload_controller.dart';
import 'package:safetyreport/community/upload_hooks.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/widgets/community_upload_panel.dart';
import 'package:safetyreport/widgets/writer_reconnect_notice.dart';

import '../community/fake_account.dart';
import '../community/uploader_test.dart' as u;

class _Auth extends StubAuthService {
  _Auth() {
    _publishSession();
  }

  String? fingerprint = 'fp-32hex';
  int _login = 0;

  void _publishSession() {
    state.value = CommunityAuthState(
      CommunityAccountPhase.connected,
      account: const CommunityAccountInfo(displayName: '테스터'),
      settledSessionStamp: 'fixture-login-$_login',
    );
  }

  void confirmFixtureLogin() {
    setPhase(CommunityAccountPhase.confirmRequired);
    _login++;
    _publishSession();
  }

  @override
  Future<String?> sessionFingerprint() async => fingerprint;
}

class _CountingPrefs extends InMemorySharedPreferencesStore {
  _CountingPrefs() : super.empty();
  int supersededWrites = 0;
  @override
  Future<bool> setValue(String type, String key, Object value) {
    if (key.endsWith(UserActionNotifier.prefsWriterSuperseded)) {
      supersededWrites++;
    }
    return super.setValue(type, key, value);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  late _Auth auth;
  late FakeAccountServer server;
  late CommunityGate gate;
  late _CountingPrefs prefsStore;
  late DebugPrintCallback originalPrint;
  late List<String> logs;
  late bool superseded;
  String? grant;

  Future<void> notificationsIdle() => UserActionNotifier.evaluate(
    backfillReason: null,
    officialLoginManual: false,
    optimizeBlockedInBackground: false,
    staleHolds: 0,
    updateRequired: false,
  );

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefsStore = _CountingPrefs();
    SharedPreferencesStorePlatform.instance = prefsStore;
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    dir = await Directory.systemTemp.createTemp('d133-followup-');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfiNoIsolate,
    );
    auth = _Auth();
    superseded = false;
    grant = 'grant-1';
    logs = [];
    originalPrint = debugPrint;
    debugPrint = (message, {wrapWidth}) {
      if (message != null) logs.add(message);
    };
    UserActionNotifier.permissionGranted = () async => false;
    UserActionNotifier.items.value = [];
    FlutterSecureStorage.setMockInitialValues({
      CommunityGate.connectionStorageKey: jsonEncode({
        'connection_id': 'old-connection',
        'connection_secret': 'synthetic-private-value',
        'writer_epoch': 2,
        'dataset_key': datasetKeyForOfficialId('official-fixture'),
      }),
    });
    server = FakeAccountServer(
      status: () {
        final registered =
            server.registerTakeovers.isNotEmpty &&
            server.registerThrows == null;
        final data = statusJson();
        (data['consent'] as Map)['grant_id'] = grant;
        data['official_account'] = {
          'dataset_key': datasetKeyForOfficialId('official-fixture'),
        };
        if (!registered) {
          data['active_writer'] = {'target_token': takeoverFixtureTarget};
        }
        data['connection'] = {
          'connection_id': registered ? 'conn-1' : 'old-connection',
          'writer_epoch': registered ? 3 : 2,
          'status': superseded && !registered ? 'superseded' : 'active',
          'bound_to_current_session': true,
          'last_accepted_revision': 0,
        };
        return data;
      },
    );
    gate = CommunityGate(
      config: testAuthConfig(),
      projectNamespace: () => u.kNs,
      auth: auth,
      takeoverProofForTest: fakeTakeoverProof,
      store: store,
      accountClient: server.accountClient(),
      configStatus: () => 'ok',
      appMode: () => 'standalone',
      checkDataOwner: ownerOk,
      officialAccountId: () async => 'official-fixture',
      deviceLabel: () => 'fixture',
      platformName: () => 'android',
    );
    CommunityWiring.gate = gate;
  });
  tearDown(() async {
    gate.dispose();
    CommunityWiring.gate = null;
    CommunityUploadHooks.registerBackgroundJobs = null;
    CommunityUploadHooks.wakeUpload = null;
    CommunityUploadHooks.refreshServerCompleted = null;
    await notificationsIdle();
    await UserActionNotifier.setWriterSuperseded(false);
    debugPrint = originalPrint;
    server.client.close();
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  Future<String> blockedReport() async {
    await gate.refreshNow();
    final result = await capture(
      u.adapter('수용'),
      scope: await UploadScope.read(projectNamespace: u.kNs, store: store),
      sourceReportId: 'R1',
      trigger: 'realtime',
      store: store,
    );
    final id = result.eventId!;
    await markPersonalSave(id, true, store: store);
    await store.db.update('outbox', {
      'state': 'blocked',
      'last_error_code': 'writer_superseded',
    });
    await store.db.update('source_journal', {
      'blocked_reason': 'blocked:writer_superseded',
    });
    superseded = true;
    await gate.refreshNow();
    expect(gate.writerSuperseded, isTrue);
    return id;
  }

  test(
    'explicit transfer after Kakao login reissues and uploads the blocked report',
    () async {
      // This test exercises the pre-v3 blocked outbox, in either compiled flavor.
      CommunityUploader.stagingBranchForTest = false;
      addTearDown(() => CommunityUploader.stagingBranchForTest = null);
      final oldId = await blockedReport();
      final old = (await store.db.query('source_journal')).single;
      final controller = CommunityUploadController();
      addTearDown(controller.stop);
      final resumed = Completer<void>();
      var registrations = 0;
      var requests = 0;
      final client = MockClient((request) async {
        requests++;
        final body = jsonDecode(request.body) as Map;
        final events = body['events'] as List;
        expect(body['connection_id'], 'conn-1');
        expect(events, hasLength(1));
        expect(events.single['event_id'], isNot(oldId));
        expect(events.single['writer_epoch'], 3);
        return http.Response(
          jsonEncode({
            'protocol': 1,
            'request_id': 'request-1',
            'results': [
              u.ackFor(events.single['event_id'] as String, 'accepted'),
            ],
          }),
          200,
        );
      });
      addTearDown(client.close);
      CommunityUploader uploader() => CommunityUploader(sharing: AllowedSharing(),
        gate: LiveGateCheck(gate),
        tokens: u.FakeTokens(),
        appMode: () async => AppMode.standalone,
        supabaseUrl: 'https://example.supabase.co',
        publishableKey: 'sb_publishable_test',
        clientVersion: '2.7.0',
        httpClient: client,
        openStore: () async => store,
      );
      CommunityUploadHooks.registerBackgroundJobs = () async {
        registrations++;
        controller.start(() async => uploader(), sharing:AllowedSharing());
        if (!resumed.isCompleted) resumed.complete();
      };
      CommunityUploadHooks.wakeUpload = controller.wake;
      auth.confirmFixtureLogin();
      await gate.refreshNow();
      expect(server.registerTakeovers, isEmpty);
      expect(await gate.requestTakeover(), isTrue);
      await resumed.future.timeout(const Duration(seconds: 3));
      await controller.idle();
      expect(server.registerTakeovers, [true]);
      expect(registrations, 1);
      expect(requests, 1);
      expect(gate.writerSuperseded, isFalse);
      expect(await store.meta(reconnectOutboxKey), isNull);
      final after = await store.db.query(
        'source_journal',
        orderBy: 'source_revision',
      );
      expect(after, hasLength(2));
      expect(after.first, old);
      expect(after.last['ack_status'], 'accepted');
      expect(after.last['payload_json'], old['payload_json']);
      expect(await store.db.query('outbox'), isEmpty);
      expect((await uploader().uploadStatus()).blocked, 0);
      await gate.refreshNow();
      expect(await store.db.query('source_journal'), hasLength(2));
      expect(server.registerTakeovers, [true]);
    },
  );

  test('cancelling a candidate keeps the settled writer decision', () async {
    await blockedReport();
    final settled = auth.state.value;
    auth.setPhase(CommunityAccountPhase.confirmRequired);
    auth.state.value = settled;
    await gate.refreshNow();
    expect(gate.writerSuperseded, isTrue);
    expect(server.registerTakeovers, isEmpty);
    expect(await store.activeContext(), isNull);
  });

  test(
    'transfer registration refusal leaves old blocked journal and queue unchanged',
    () async {
      await blockedReport();
      final before = await store.db.query('source_journal');
      final boxes = await store.db.query('outbox');
      server.registerThrows = {'code': 'writer_conflict'};
      expect(await gate.requestTakeover(), isFalse);
      expect(await store.db.query('source_journal'), before);
      expect(await store.db.query('outbox'), boxes);
      expect(await store.meta(reconnectOutboxKey), isNotNull);
      expect(await store.activeContext(), isNull);
    },
  );

  for (final path in ['button', 'sharing start']) {
    for (final failure in ['fingerprint', 'grant', 'write']) {
      test(
        '$path: missing $failure preparation blocks registration with a safe log and visible state',
        () async {
          await blockedReport();
          if (failure == 'fingerprint') auth.fingerprint = null;
          if (failure == 'grant') {
            grant = null;
            await gate.refreshNow();
          }
          if (failure == 'write') {
            await store.db.execute(
              "CREATE TRIGGER deny_reconnect BEFORE INSERT ON meta WHEN NEW.key='$reconnectOutboxKey' BEGIN SELECT RAISE(ABORT, 'synthetic-write-failure'); END",
            );
          }
          final before = await store.db.query('source_journal');
          final boxes = await store.db.query('outbox');
          if (path == 'button') {
            expect(await gate.requestTakeover(), isFalse);
          } else {
            await gate.refreshForSharingStart();
          }
          expect(gate.reconnectPreparationFailed, isTrue);
          expect(server.registerTakeovers, isEmpty);
          expect(await store.meta(reconnectOutboxKey), isNull);
          expect(await store.db.query('source_journal'), before);
          expect(await store.db.query('outbox'), boxes);
          expect(
            logs.where((s) => s.startsWith('SR_RECONNECT prepare_failed')),
            hasLength(1),
          );
          expect(logs.join(), isNot(contains('synthetic-private-value')));
          expect(logs.join(), isNot(contains('fp-32hex')));
          // Correct the failure and verify the same explicit retry can recover.
          auth.fingerprint = 'fp-32hex';
          grant = 'grant-1';
          if (failure == 'write') {
            await store.db.execute('DROP TRIGGER deny_reconnect');
          }
          await gate.refreshNow();
          expect(await gate.requestTakeover(), isTrue);
          expect(gate.reconnectPreparationFailed, isFalse);
        },
      );
    }
  }

  testWidgets('upload panel shows the preparation failure while collapsed', (
    tester,
  ) async {
    debugPrint = originalPrint;
    await tester.runAsync(() async {
      await blockedReport();
      auth.fingerprint = null;
      expect(await gate.requestTakeover(), isFalse);
    });
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: CommunityUploadPanel(
            data: CommunityPanelData(clientMode: false),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.text(CommunityGate.reconnectPreparationMessage),
      findsOneWidget,
    );
    expect(find.text(WriterReconnectNotice.button), findsOneWidget);
    expect(find.textContaining('fingerprint'), findsNothing);
    expect(tester.takeException(), isNull);
    // Let all preference work finish in this widget's clock before teardown.
    var drained = false;
    notificationsIdle().then((_) => drained = true);
    await pumpUntil(
      tester,
      () => drained,
      reason: 'reconnect notifications drained',
    );
    expect(drained, isTrue);
  });

  test(
    'unchanged true/false checks do not write notifier preferences',
    () async {
      await gate.refreshNow();
      await notificationsIdle();
      expect(prefsStore.supersededWrites, 0);
      superseded = true;
      await gate.refreshNow();
      await notificationsIdle();
      expect(prefsStore.supersededWrites, 1);
      await gate.refreshNow();
      await gate.refreshNow();
      await notificationsIdle();
      expect(prefsStore.supersededWrites, 1);
      superseded = false;
      await gate.refreshNow();
      await notificationsIdle();
      expect(prefsStore.supersededWrites, 2);
      gate.invalidate('repeat-check');
      await gate.refreshNow();
      await gate.refreshNow();
      await notificationsIdle();
      expect(prefsStore.supersededWrites, 2);
    },
  );

  test(
    'active recheck clears a background flag written after the first check',
    () async {
      await gate.refreshNow();
      await notificationsIdle();
      expect(gate.writerSuperseded, isFalse);
      await UserActionNotifier.setWriterSuperseded(true);
      final seeded = prefsStore.supersededWrites;
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(UserActionNotifier.prefsWriterSuperseded), isTrue);
      expect(gate.writerSuperseded, isFalse);
      await gate.refreshNow();
      await notificationsIdle();
      expect(prefs.getBool(UserActionNotifier.prefsWriterSuperseded), isFalse);
      expect(
        UserActionNotifier.items.value.map((i) => i.reason),
        isNot(contains('writer_superseded')),
      );
      expect(prefsStore.supersededWrites, seeded + 1);
      await gate.refreshNow();
      await notificationsIdle();
      expect(prefsStore.supersededWrites, seeded + 1);
    },
  );

  test(
    'first active check clears a superseded flag saved by a background engine only once',
    () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(UserActionNotifier.prefsWriterSuperseded, true);
      final seeded = prefsStore.supersededWrites;
      await gate.refreshNow();
      await notificationsIdle();
      expect(prefs.getBool(UserActionNotifier.prefsWriterSuperseded), isFalse);
      expect(prefsStore.supersededWrites, seeded + 1);
      await gate.refreshNow();
      await notificationsIdle();
      expect(prefsStore.supersededWrites, seeded + 1);
    },
  );
}
