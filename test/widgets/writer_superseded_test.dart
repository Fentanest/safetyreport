import '../support/pump_until.dart';
import '../community/sharing_fixture.dart';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:safetyreport/community/capture/reconnect_outbox.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/community_wiring.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/gate/personal_access.dart';
import 'package:safetyreport/screens/settings_screen.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:safetyreport/widgets/auth_status_notice.dart';
import 'package:safetyreport/community/notify/user_action_notifier.dart';
import 'package:safetyreport/community/report/report_env.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/community/upload/community_schedule.dart'
    show CacheGateCheck;
import 'package:safetyreport/community/upload/upload_controller.dart';
import 'package:safetyreport/community/upload_hooks.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/dashboard_screen.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/widgets/community_account_card.dart';
import 'package:safetyreport/widgets/community_upload_panel.dart';
import 'package:safetyreport/widgets/writer_reconnect_notice.dart';

import '../community/fake_account.dart';
import '../community/uploader_test.dart' as u;

class _Reports extends ReportProvider {
  @override
  AppMode get appMode => AppMode.standalone;
  @override
  Future<void> fetchSummary() async {}
  @override
  Future<void> refreshAll() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  late StubAuthService auth;
  late FakeAccountServer server;
  late CommunityGate gate;
  late bool superseded;
  late bool connectionSuspended;
  late int registrations;
  late List<Map<String, Object?>> notifications;

  CommunityGate makeGate() => CommunityGate(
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

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    dir = await Directory.systemTemp.createTemp('d133-');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfiNoIsolate,
    );
    auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
    superseded = true;
    connectionSuspended = false;
    registrations = 0;
    notifications = [];
    ReportEnv.now = () => DateTime.utc(2026, 11, 6, 3);
    UserActionNotifier.permissionGranted = () async => true;
    UserActionNotifier.show = (args) async => notifications.add(args);
    UserActionNotifier.items.value = [];
    FlutterSecureStorage.setMockInitialValues({
      CommunityGate.connectionStorageKey: jsonEncode({
        'connection_id': 'old-connection',
        'connection_secret': 'synthetic',
        'writer_epoch': 2,
        'dataset_key': datasetKeyForOfficialId('official-fixture'),
      }),
    });
    server = FakeAccountServer(
      status: () => statusJson()
        ..['official_account'] = {
          'dataset_key': datasetKeyForOfficialId('official-fixture'),
        }
        ..['active_writer'] = server.registerTakeovers.contains(true)
            ? null
            : {'target_token': takeoverFixtureTarget}
        ..['connection'] = {
          'connection_id': superseded ? 'old-connection' : 'conn-1',
          'writer_epoch': superseded ? 2 : 3,
          'status': connectionSuspended
              ? 'suspended'
              : superseded
              ? 'superseded'
              : 'active',
          'bound_to_current_session': true,
          'last_accepted_revision': 0,
        },
    );
    // When the real registration is accepted the next status sees the new writer.
    server.requests.clear();
    gate = makeGate();
    CommunityWiring.gate = gate;
    CommunityUploadHooks.registerBackgroundJobs = () async {
      registrations++;
    };
    CommunityUploadHooks.wakeUpload = (_) {};
  });
  tearDown(() async {
    gate.dispose();
    CommunityWiring.gate = null;
    CommunityUploadHooks.registerBackgroundJobs = null;
    CommunityUploadHooks.wakeUpload = null;
    CommunityUploadHooks.refreshServerCompleted = null;
    await UserActionNotifier.setWriterSuperseded(false);
    server.client.close();
    ReportEnv.reset();
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  Future<void> discover() async {
    await gate.refreshNow();
    expect(gate.canEnter, isTrue);
    expect(gate.writerSuperseded, isTrue);
    expect(await store.activeContext(), isNull);
    expect(
      server.registerTakeovers,
      isEmpty,
      reason: 'An app upgrade never claims uploading by itself',
    );
  }

  for (final status in [
    PersonalAccessStatus.accountChangePending,
    PersonalAccessStatus.ownerQuarantined,
    PersonalAccessStatus.ownerEmpty,
  ]) {
    test(
      'shared gate cannot bypass a personal database block: ${status.name}',
      () async {
        await databaseFactory.setDatabasesPath(dir.path);
        addTearDown(LocalDbService.closeDb);
        SharedPreferences.setMockInitialValues({
          AppPrefsKeys.appMode: 'standalone',
          AppPrefsKeys.standaloneUsername: 'official-fixture',
          if (status == PersonalAccessStatus.ownerQuarantined)
            AppPrefsKeys.communityOwnerQuarantined: true,
        });
        const storage = FlutterSecureStorage();
        await storage.write(
          key: StandaloneAuthService.sessionStorageKey,
          value: const OfficialSession(
            username: 'official-fixture',
            token: 'fixture',
            epoch: '',
            cookies: {'JSESSIONID': 'fixture'},
          ).encode(),
        );
        await discover();
        if (status == PersonalAccessStatus.accountChangePending) {
          await (await LocalDbService.db).insert('sync_meta', {
            'key': LocalDbService.officialChangePendingKey,
            'value': 'true',
          });
          await gate.refreshPersonal();
        }
        expect(gate.personalStatus, status);
        expect(gate.canEnter, isTrue);
        expect(gate.canBrowse, isFalse);
        await LocalDbService.closeDb();
      },
    );
  }

  testWidgets(
    'configured shared users without a stored session can open relogin from the banner',
    (tester) async {
      const permissions = MethodChannel(
        'com.fentanest.mysafetyreport/permissions',
      );
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        permissions,
        (_) async => false,
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          permissions,
          null,
        ),
      );
      PackageInfo.setMockInitialValues(
        appName: 'safetyreport',
        packageName: 'x',
        version: '1.0.0',
        buildNumber: '1',
        buildSignature: '',
      );
      StandaloneAuthService.status.value = null;
      final reports = _Reports();
      addTearDown(reports.dispose);
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.appMode: 'standalone',
        AppPrefsKeys.standaloneUsername: 'official-fixture',
      });
      await tester.runAsync(() async {
        await databaseFactory.setDatabasesPath(dir.path);
        await reports.init();
        await discover();
        expect(gate.personalStatus, PersonalAccessStatus.noOfficialAccount);
        expect(gate.canBrowse, isTrue);
        await LocalDbService.closeDb();
      });
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<ReportProvider>.value(value: reports),
            ChangeNotifierProvider<CommunityGate>.value(value: gate),
          ],
          child: const MaterialApp(
            home: Scaffold(body: ReloginRequiredBanner()),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('안전신문고에 다시 로그인해야 해요'), findsOneWidget);
      await tester.tap(find.text('재로그인'));
      await tester.pumpAndSettle();
      expect(find.byType(SettingsScreen), findsOneWidget);
      expect(find.text('안전신문고 재로그인'), findsOneWidget);
    },
  );

  test(
    '2.6.4 stored connection on first 2.7.0 check, repeat checks and one daily notification',
    () async {
      // Model the installed v4 database, with its old upload result preserved.
      await store.db.execute(
        "INSERT INTO upload_runs(run_id,trigger,started_at,result) VALUES ('old','manual','t','blocked_gate')",
      );
      final oldRun = await store.db.query('upload_runs');
      final local = await store.localDatasetId();
      final schema =
          (await store.db.rawQuery(
                "SELECT sql FROM sqlite_master WHERE name='upload_runs'",
              )).single['sql']
              as String;
      await store.db.execute('ALTER TABLE upload_runs RENAME TO previous_runs');
      await store.db.execute(schema.replaceAll(",'writer_superseded'", ''));
      await store.db.execute(
        'INSERT INTO upload_runs SELECT * FROM previous_runs',
      );
      await expectLater(
        store.db.execute(
          "INSERT INTO upload_runs(run_id,trigger,started_at,result) VALUES ('unsupported','manual','t','writer_superseded')",
        ),
        throwsA(anything),
      );
      await store.db.execute('DROP TABLE previous_runs');
      await store.setMeta('schema_version', '4');
      await CommunityStore.closeForTest(store.path);
      store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope',
        path: '${dir.path}/community.db',
        factory: databaseFactoryFfiNoIsolate,
      );
      gate.dispose();
      gate = makeGate();
      CommunityWiring.gate = gate;
      await discover();
      expect(await store.meta('schema_version'), '5');
      expect(await store.localDatasetId(), local);
      expect(await store.db.query('upload_runs'), oldRun);
      await gate.refreshNow();
      await UserActionNotifier.setWriterSuperseded(
        true,
      ); // waits for queued evaluations
      await Future.wait(
        List.generate(4, (_) => UserActionNotifier.setWriterSuperseded(true)),
      );
      expect(notifications, hasLength(1));
      expect(notifications.single['body'], contains('다른 휴대폰에서 공유를 시작해'));
      expect(
        notifications.single['event_type'],
        'user_action_writer_superseded',
      );
      ReportEnv.now = () => DateTime.utc(2026, 11, 7, 3);
      await UserActionNotifier.setWriterSuperseded(true);
      expect(notifications, hasLength(2));
      UserActionNotifier.items.value = [];
      expect(
        (await UserActionNotifier.load()).single.reason,
        'writer_superseded',
      );
    },
  );

  test(
    'suspended connection never grants read grace, including after restart',
    () async {
      superseded = false;
      connectionSuspended = true;
      await gate.refreshNow();
      expect(gate.canBrowse, isFalse);
      expect(await gate.requireLocalAccess(), isFalse);
      expect(await store.activeContext(), isNull);
      server.statusFailures = 5;
      await gate.refreshNow();
      expect(gate.canBrowse, isFalse);
      gate.dispose();
      gate = makeGate();
      CommunityWiring.gate = gate;
      await gate.refreshNow();
      expect(gate.canBrowse, isFalse);
      server.statusFailures = 0;
      connectionSuspended = false;
      await gate.refreshNow();
      expect(gate.canBrowse, isTrue);
    },
  );

  test(
    'headless uploader reads superseded flag even if its ordinary gate cache is still fresh',
    () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        CommunityGate.gateCacheKey,
        jsonEncode({
          'state': 'ok',
          'owner': 'fp-32hex',
          'verified_at': DateTime.now().millisecondsSinceEpoch,
        }),
      );
      await UserActionNotifier.setWriterSuperseded(true);
      final cache = CacheGateCheck();
      expect(await cache.requireFresh(), isFalse);
      expect(cache.blockedState, 'writer_superseded');
      await UserActionNotifier.setWriterSuperseded(false);
      expect(await cache.requireFresh(), isTrue);
    },
  );

  test(
    'known superseded notice survives a temporary status outage; failed reconnect preserves reports',
    () async {
      await discover();
      server.statusFailures = 5;
      await gate.refreshNow();
      expect(gate.writerSuperseded, isTrue);
      expect(
        gate.canBrowse,
        isFalse,
        reason: 'known writer refusal must outrank outage grace',
      );
      expect(await gate.requireLocalAccess(), isFalse);
      server.statusFailures = 0;
      await gate.refreshNow();
      server.registerThrows = {'code': 'busy', 'retryable': true};
      final before = await store.db.query('source_journal');
      expect(await gate.requestTakeover(), isFalse);
      expect(gate.writerSuperseded, isTrue);
      expect(await store.db.query('source_journal'), before);
    },
  );

  testWidgets('a registration conflict offers a switch and a normal retry', (
    tester,
  ) async {
    FlutterSecureStorage.setMockInitialValues({});
    server.statusFn = statusJson;
    server.conflictUnlessTakeover = true;
    await tester.runAsync(gate.refreshNow);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: WriterReconnectNotice(gate: gate)),
    ));
    expect(find.text(WriterReconnectNotice.conflictMessage), findsOneWidget);
    await tester.tap(find.text(WriterReconnectNotice.switchButton));
    await pumpUntil(
      tester,
      () => find.text('취소').evaluate().isNotEmpty,
      reason: 'target confirmed',
    );
    await tester.pumpAndSettle();
    expect(find.text('공유할 휴대폰 바꾸기'), findsOneWidget);
    await tester.tapAt(const Offset(1, 1));
    await tester.pumpAndSettle();
    expect(find.text('공유할 휴대폰 바꾸기'), findsNothing);
    await tester.runAsync(gate.refreshNow);
    expect(server.registerTakeovers, [false]);
    expect(gate.writerConflict, isNotNull);

    final retry = find.text('공유 상태 다시 확인');
    expect(retry, findsOneWidget);
    server.conflictUnlessTakeover = false;
    await tester.tap(retry);
    await pumpUntil(
      tester,
      () => server.registerTakeovers.length == 2 && gate.writerConflict == null,
      reason: 'the explicit retry registered a normal connection',
    );
    await tester.pumpAndSettle();
    expect(server.registerTakeovers, [false, false]);
    expect(retry, findsNothing);
    expect(find.text(WriterReconnectNotice.conflictMessage), findsNothing);
  });

  testWidgets(
    'settings, collapsed panel and dashboard show reconnect; cancellation keeps state; confirmation resumes uploads',
    (tester) async {
      await tester.runAsync(discover);
      final reports = _Reports();
      addTearDown(reports.dispose);
      for (final surface in ['card', 'panel', 'dashboard']) {
        final widget = switch (surface) {
          'card' => CommunityAccountCard(
            service: auth,
            gate: gate,
            accountClient: server.accountClient(),
          ),
          'panel' => const CommunityUploadPanel(
            data: CommunityPanelData(clientMode: false),
          ),
          _ => const DashboardScreen(),
        };
        await tester.pumpWidget(
          ChangeNotifierProvider<ReportProvider>.value(
            value: reports,
            child: MaterialApp(
              home: surface == 'dashboard'
                  ? widget
                  : Scaffold(body: SingleChildScrollView(child: widget)),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text(WriterReconnectNotice.message), findsOneWidget);
        final button = find.text(WriterReconnectNotice.button);
        await tester.ensureVisible(button);
        await tester.tap(button);
        await pumpUntil(
          tester,
          () => find.text('취소').evaluate().isNotEmpty,
          reason: 'target confirmed',
        );
        await tester.pumpAndSettle();
        expect(
          find.textContaining('다시 연결하면 다른 휴대폰의 업로드가 멈춰요.'),
          findsOneWidget,
        );
        await tester.tap(find.text('취소'));
        await tester.pumpAndSettle();
        expect(gate.writerSuperseded, isTrue);
        expect(server.registerTakeovers, isEmpty);
        expect(
          await tester.runAsync(() => store.meta(reconnectOutboxKey)),
          isNull,
        );
        if (surface != 'dashboard') continue;
        await tester.tap(button);
        await pumpUntil(
          tester,
          () => find.text('취소').evaluate().isNotEmpty,
          reason: 'target confirmed',
        );
        await tester.pumpAndSettle();
        superseded = false;
        await tester.tap(find.text('다시 연결'));
        // Dialog completion starts in the widget clock; SQLite finishes in the
        // real event loop. Advance both clocks until the actual operation ends.
        await pumpUntil(
          tester,
          () => server.registerTakeovers.isNotEmpty && !gate.takingOver,
          reason: 'writer takeover completed',
        );
        await tester.pumpAndSettle();
        expect(server.registerTakeovers, [true]);
        expect(
          gate.writerSuperseded,
          isFalse,
          reason:
              'busy=${gate.takingOver}, notice=${gate.notice}, state=${gate.state.state}',
        );
        expect(registrations, 1);
        expect(find.text(WriterReconnectNotice.message), findsNothing);
        expect(tester.takeException(), isNull);
        var notificationsDrained = false;
        UserActionNotifier.setWriterSuperseded(
          false,
        ).then((_) => notificationsDrained = true);
        await pumpUntil(
          tester,
          () => notificationsDrained,
          reason: 'notifications drained',
        );
        expect(notificationsDrained, isTrue);
      }
    },
  );

  for (final legacyMismatch in [false, true]) {
    test(
      'writer reconnect uploads once after ACK: context_mismatch=$legacyMismatch',
      () async {
        // This scenario verifies the legacy queue in both compiled flavors.
        CommunityUploader.stagingBranchForTest = false;
        addTearDown(() => CommunityUploader.stagingBranchForTest = null);
        superseded = false;
        await gate.refreshNow();
        // Existing v2.6.4 report and its original connection are kept.
        final captureResult = await capture(
          u.adapter('수용'),
          scope: await UploadScope.read(projectNamespace: u.kNs, store: store),
          sourceReportId: 'R1',
          trigger: 'realtime',
          store: store,
        );
        await markPersonalSave(captureResult.eventId, true, store: store);
        final id = captureResult.eventId!;
        final original = (await store.db.query(
          'source_journal',
          where: 'event_id=?',
          whereArgs: [id],
        )).single;
        var reject = true;
        final bodies = <Map>[];
        final client = MockClient((req) async {
          final body = jsonDecode(req.body) as Map;
          bodies.add(body);
          if (reject) {
            return http.Response(
              jsonEncode({
                'error': {'code': 'writer_superseded', 'retryable': false},
              }),
              403,
            );
          }
          return http.Response(
            jsonEncode({
              'protocol': 1,
              'request_id': 'req-2',
              'results': [
                for (final event in body['events'])
                  u.ackFor(event['event_id'] as String, 'accepted'),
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
        final result = await uploader().requestCommunityUpload('realtime');
        expect(result.result, 'writer_superseded');
        expect(runMessage(result.result), '다른 휴대폰에서 공유 중이라 멈췄어요');
        expect(uploadRunMessage(result), isNot(contains('알 수 없는')));
        expect(
          uploadErrorText('blocked:writer_superseded'),
          contains('다른 휴대폰'),
        );

        expect(gate.writerSuperseded, isTrue);
        expect((await store.db.query('outbox')).single['state'], 'blocked');
        if (legacyMismatch) {
          await store.db.update('outbox', {
            'last_error_code': 'context_mismatch',
          });
          await store.db.update('source_journal', {'blocked_reason': null});
        }
        final blockedOriginal = (await store.db.query('source_journal')).single;
        expect(blockedOriginal['payload_json'], original['payload_json']);
        expect(blockedOriginal['event_id'], id);
        expect(
          blockedOriginal['blocked_reason'],
          legacyMismatch ? null : 'blocked:writer_superseded',
        );
        expect(original['connection_id'], 'old-connection');
        reject = false;
        final controller = CommunityUploadController();
        addTearDown(controller.stop);
        CommunityUploadHooks.registerBackgroundJobs = () async {
          controller.start(() async => uploader(), sharing:AllowedSharing());
        };
        CommunityUploadHooks.wakeUpload = controller.wake;
        expect(await gate.requestTakeover(), isTrue);
        await controller.idle();
        expect(gate.writerSuperseded, isFalse);
        expect(await store.meta(reconnectOutboxKey), isNull);
        final journals = await store.db.query(
          'source_journal',
          orderBy: 'source_revision',
        );
        expect(journals, hasLength(2));
        expect(journals.last['connection_id'], 'conn-1');
        expect(journals.last['writer_epoch'], 3);
        expect(journals.last['payload_json'], original['payload_json']);
        expect(
          journals.last['source_revision'] as int,
          greaterThan(original['source_revision'] as int),
        );
        expect(journals.last['ack_status'], 'accepted');
        expect(await store.db.query('outbox'), isEmpty);
        expect((await uploader().uploadStatus()).blocked, 0);
        expect(
          (await store.db.query(
            'source_journal',
            where: 'event_id=?',
            whereArgs: [id],
          )).single,
          blockedOriginal,
        );
        await gate.refreshNow();
        await uploader().requestCommunityUpload('manual');
        expect(bodies, hasLength(2));
      },
    );
  }
  test(
    'v3 writer rejection uses same result, notification and display state without legacy fallback',
    () async {
      superseded = false;
      await gate.refreshNow();
      CommunityUploader.stagingBranchForTest = true;
      CommunityUploader.v3RuntimeUploadForTest = (_, _, _, _, _) async =>
          throw const V3Failure('writer_superseded', retryable: false);
      addTearDown(() {
        CommunityUploader.stagingBranchForTest = null;
        CommunityUploader.v3RuntimeUploadForTest = null;
      });
      var legacyRequests = 0;
      final client = MockClient((_) async {
        legacyRequests++;
        return http.Response('{}', 500);
      });
      addTearDown(client.close);
      final uploader = CommunityUploader(sharing: AllowedSharing(),
        gate: LiveGateCheck(gate),
        tokens: u.FakeTokens(),
        appMode: () async => AppMode.standalone,
        supabaseUrl: 'https://example.supabase.co',
        publishableKey: 'sb_publishable_test',
        clientVersion: '2.7.0',
        httpClient: client,
        openStore: () async => store,
      );
      final result = await uploader.requestCommunityUpload('manual');
      expect(result.result, 'writer_superseded');
      expect(gate.writerSuperseded, isTrue);
      expect(legacyRequests, 0);
      expect(notifications, hasLength(1));
    },
  );

  // 수동 실행 결과 문구: 같은 fixture에서 outcome만 바꿔 다섯 경우를 비교한다.
  // 빈 정상 종료가 '서버에 저장됨'으로 보이면 안 된다(출시 절차서 저장 확인 기준).
  for (final c in <(String, Map<String, int>, String, String)>[
    ('내구 ACK 뒤 more_pending', {'sent': 1, 'acked': 1, 'blocked': 0, 'waiting': 0, 'published': 0, 'not_public': 0, 'yielded_for_fresh_status': 1}, 'more_pending', '남은 자료를 이어서 보내요 · 공유 상태를 확인하지 못했어요. 잠시 뒤 다시 시도해 주세요.'),
    ('수동 빈 실행', {'sent': 0, 'acked': 0, 'blocked': 0, 'waiting': 0, 'published': 0, 'not_public': 0}, 'no_pending', '보낼 자료가 없어요'),
    ('거절', {'sent': 1, 'acked': 0, 'blocked': 1, 'waiting': 0, 'published': 0, 'not_public': 0}, 'partial', '일부 신고를 보내지 못했어요. 공유 상태를 확인해 주세요.'),
    ('duplicate(이미 저장된 것을 다시 받음)', {'sent': 1, 'acked': 1, 'blocked': 0, 'waiting': 0, 'published': 0, 'not_public': 0}, 'sent', '서버에 저장됨'),
    ('실제 신규 저장 1건', {'sent': 1, 'acked': 1, 'blocked': 0, 'waiting': 0, 'published': 1, 'not_public': 0}, 'sent', '서버에 저장됨'),
  ]) {
    test('수동 실행 문구 — ${c.$1}', () async {
      superseded = false;
      await gate.refreshNow();
      CommunityUploader.stagingBranchForTest = true;
      CommunityUploader.v3RuntimeUploadForTest = (_, _, _, _, _) async => c.$2;
      addTearDown(() {
        CommunityUploader.stagingBranchForTest = null;
        CommunityUploader.v3RuntimeUploadForTest = null;
      });
      final client = MockClient((_) async => http.Response('{}', 500));
      addTearDown(client.close);
      final uploader = CommunityUploader(sharing: AllowedSharing(),
        gate: LiveGateCheck(gate),
        tokens: u.FakeTokens(),
        appMode: () async => AppMode.standalone,
        supabaseUrl: 'https://example.supabase.co',
        publishableKey: 'sb_publishable_test',
        clientVersion: '2.7.0',
        httpClient: client,
        openStore: () async => store,
      );
      final result = await uploader.requestCommunityUpload('manual');
      expect(result.result, c.$3);
      expect(uploadRunMessage(result), c.$4);
    });
  }
}
