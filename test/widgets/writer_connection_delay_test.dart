// D131 P2-1: connection transport errors preserve local access and never adopt an owner.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/cloud_availability.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/native_work_scheduler.dart';
import 'package:safetyreport/community/upload/community_schedule.dart'
    as schedule;
import 'package:safetyreport/widgets/cloud_delay_banner.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../community/fake_account.dart';

class _ForegroundTimer implements Timer {
  _ForegroundTimer(this._callback);

  final void Function() _callback;

  @override
  bool isActive = true;

  @override
  int tick = 0;

  @override
  void cancel() => isActive = false;

  void fire() {
    expect(isActive, isTrue);
    isActive = false;
    tick++;
    _callback();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  late StubAuthService auth;
  CommunityGate? activeGate;
  CloudAvailability? previousCloud;
  late DateTime now;
  final recoveryCalls = <Map<dynamic, dynamic>>[];

  setUp(() async {
    recoveryCalls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(NativeWorkScheduler.channel, (call) async {
          if (call.method == 'scheduleWork') {
            final args = call.arguments as Map;
            if (args['task'] == schedule.communityRecoveryTaskName) {
              recoveryCalls.add(args);
            }
            return {'registered': true};
          }
          return null;
        });
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    SharedPreferences.setMockInitialValues({});
    setUpSecureStorage();
    dir = await Directory.systemTemp.createTemp('d131-transient-');
    await databaseFactory.setDatabasesPath(dir.path);
    store = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
    previousCloud = CloudAvailability.shared;
    now = DateTime.now();
    CloudAvailability.shared = CloudAvailability(
      store,
      testAuthConfig().supabaseUrl,
      now: () => now,
    );
    auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
    await LocalDbService.adoptOwnerIfEmpty(auth.kakaoId);
    await (await LocalDbService.db).insert('reports', {
      'ID': 'synthetic-report',
      'category': 'traffic',
    });
  });

  tearDown(() async {
    activeGate?.dispose();
    activeGate = null;
    CloudAvailability.shared?.dispose();
    CloudAvailability.shared = previousCloud;
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest('${dir.path}/community.db');
    await dir.delete(recursive: true);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(NativeWorkScheduler.channel, null);
  });

  for (final (code, statusCode, rebind, notice) in [
    ('timeout', 408, false, '서버 응답이 늦어요. 다시 시도해 주세요.'),
    ('server_error', 503, false, '지금은 서버에 연결하기 어려워요. 잠시 뒤 다시 시도해 주세요.'),
    ('busy', 503, true, '지금은 서버에 연결하기 어려워요. 잠시 뒤 다시 시도해 주세요.'),
    ('rate_limited', 429, false, '요청이 너무 많아요. 잠시 뒤 다시 시도해 주세요.'),
    ('rate_limited', 429, true, '요청이 너무 많아요. 잠시 뒤 다시 시도해 주세요.'),
  ]) {
    testWidgets(
      '$code keeps reports open (rebind=$rebind) until connection retry succeeds',
      (tester) async {
        final initialOwner = auth.kakaoId;
        var failing = true;
        var attempts = 0;
        if (rebind) {
          FlutterSecureStorage.setMockInitialValues({
            CommunityGate.connectionStorageKey: jsonEncode({
              'connection_id': 'conn-1',
              'connection_secret': 'synthetic-secret',
              'dataset_key': datasetKeyForOfficialId('official-fixture'),
            }),
          });
        }
        final server = FakeAccountServer(
          status: () => statusJson()
            ..['connection'] = rebind
                ? {
                    'status': 'active',
                    'bound_to_current_session': false,
                    'last_accepted_revision': 0,
                  }
                : null,
        );
        addTearDown(server.client.close);
        final transport = MockClient((request) async {
          final route = rebind ? '/connections-rebind' : '/connections';
          if (request.url.path.endsWith(route)) {
            attempts++;
            if (failing) {
              if (code == 'timeout') {
                throw TimeoutException('synthetic timeout');
              }
              return http.Response(
                jsonEncode({
                  'error': {'code': code, 'message': 'upstream failure'},
                }),
                statusCode,
              );
            }
          }
          return server.client.post(
            request.url,
            headers: request.headers,
            body: request.body,
          );
        });
        addTearDown(transport.close);
        final gate = activeGate = CommunityGate(
          config: testAuthConfig(),
          auth: auth,
          store: store,
          accountClient: CommunityAccountClient(
            supabaseUrl: testAuthConfig().supabaseUrl,
            publishableKey: testAuthConfig().publishableKey,
            client: transport,
          ),
          configStatus: () => 'ok',
          appMode: () => 'standalone',
          officialAccountId: () async => 'official-fixture',
          deviceLabel: () => 'fixture',
          platformName: () => 'android',
        );
        await tester.runAsync(gate.refreshNow);
        expect(attempts, 1);
        expect(gate.canEnter, isTrue);
        expect(gate.canBrowse, isTrue);
        expect(await tester.runAsync(gate.requireLocalAccess), isTrue);
        expect(gate.state.state, isNot('verification_required'));
        expect(gate.writerConnectionDelayed, isTrue);
        expect(gate.notice, notice);
        expect(recoveryCalls, hasLength(1));
        expect(recoveryCalls.single['delay_ms'], greaterThan(0));
        expect(recoveryCalls.single['policy'], 'replace');
        expect(await tester.runAsync(LocalDbService.dbOwner), initialOwner);
        expect(
          (await tester.runAsync(store.context))?['state'],
          isNot('active'),
        );
        expect(
          await tester.runAsync(
            () async => (await LocalDbService.db).query('reports'),
          ),
          hasLength(1),
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: CloudDelayBanner(gate: gate)),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining(notice), findsOneWidget);
        if (gate.serverWaitActive) {
          expect(find.textContaining('잠시 후 다시 시도할 수 있어요.'), findsOneWidget);
          expect(
            tester
                .widget<TextButton>(find.widgetWithText(TextButton, '재시도'))
                .onPressed,
            isNull,
          );
        } else {
          expect(
            tester
                .widget<TextButton>(find.widgetWithText(TextButton, '재시도'))
                .onPressed,
            isNotNull,
            reason:
                'ordinary connection timeouts do not suppress a manual real probe',
          );
        }
        expect(find.text('재시도'), findsOneWidget);
        expect(find.textContaining('주인'), findsNothing);

        // Only an actual server wait suppresses another HTTP request. A plain
        // timeout permits the user's explicit real probe without locking reports.
        final extraProbe = gate.serverWaitActive ? 0 : 1;
        await tester.runAsync(gate.retryCloud);
        expect(attempts, 1 + extraProbe);
        expect(gate.canBrowse, isTrue);
        expect(await tester.runAsync(LocalDbService.dbOwner), initialOwner);
        now = now.add(const Duration(hours: 1));
        failing = false;
        await tester.runAsync(() async {
          await gate.retryCloud();
        });
        await tester.pumpAndSettle();
        expect(attempts, 2 + extraProbe);
        expect(gate.writerConnectionDelayed, isFalse);
        expect(gate.notice, isNull);
        expect(await tester.runAsync(LocalDbService.dbOwner), auth.kakaoId);
        expect((await tester.runAsync(store.context))?['state'], 'active');
        expect(find.textContaining(notice), findsNothing);
        expect(find.text('재시도'), findsNothing);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }
  test(
    'cooldown schedules recovery and automatically reconnects without polling',
    () async {
      var clockOffset = Duration.zero;
      CloudAvailability.shared!.dispose();
      CloudAvailability.shared = CloudAvailability(
        store,
        testAuthConfig().supabaseUrl,
        now: () => DateTime.now().add(clockOffset),
        random: Random(42),
      );
      var attempts = 0;
      final server = FakeAccountServer();
      addTearDown(server.client.close);
      final transport = MockClient((request) async {
        if (request.url.path.endsWith('/connections') && ++attempts == 1) {
          return http.Response('{"error":{"code":"server_error"}}', 503);
        }
        return server.client.post(
          request.url,
          headers: request.headers,
          body: request.body,
        );
      });
      addTearDown(transport.close);
      final gate = activeGate = CommunityGate(
        config: testAuthConfig(),
        auth: auth,
        store: store,
        accountClient: CommunityAccountClient(
          supabaseUrl: testAuthConfig().supabaseUrl,
          publishableKey: testAuthConfig().publishableKey,
          client: transport,
        ),
        configStatus: () => 'ok',
        appMode: () => 'standalone',
        officialAccountId: () async => 'official-fixture',
        deviceLabel: () => 'fixture',
        platformName: () => 'android',
      );
      final retries = <_ForegroundTimer>[];
      await runZoned(
        () async {
          await gate.refreshNow();
          expect(gate.writerConnectionDelayed, isTrue);
          expect(gate.serverWaitActive, isTrue);
          expect(recoveryCalls, hasLength(1));
          final retry = retries.single;
          await gate.retryCloud();
          expect(attempts, 1);
          expect(retries, [retry]);
          expect(retry.isActive, isTrue);

          clockOffset = const Duration(hours: 1);
          retry.fire();
          await gate.idleForTest();
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            // The server cooldown is several minutes; leave unrelated timers alone.
            if (duration < const Duration(seconds: 100)) {
              return parent.createTimer(zone, duration, callback);
            }
            final retry = _ForegroundTimer(callback);
            retries.add(retry);
            return retry;
          },
        ),
      );
      expect(attempts, 2);
      expect(gate.writerConnectionDelayed, isFalse);
      expect(gate.canEnter, isTrue);
      expect(await LocalDbService.dbOwner(), auth.kakaoId);
      expect((await store.context())?['state'], 'active');
    },
  );
}
