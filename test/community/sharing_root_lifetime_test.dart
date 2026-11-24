import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/main.dart';
import 'package:safetyreport/providers/notification_history_provider.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/auth_protocol_adapter.dart';
import 'fake_account.dart';

Future<void> _advance(WidgetTester tester) async {
  for (var step = 0; step < 50; step++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 20));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfiNoIsolate;

  for (final (resumeFirst, commit) in [
    (false, false),
    (true, false),
    (false, true),
  ]) {
    testWidgets(
      'real root preserves personal access across login/callback events, resumeFirst=$resumeFirst, commit=$commit',
      (tester) async {
        const fixtureReview = '공유 계정을 확인하지 못했어요.';
        late CommunityStore store;
        late Directory dir;
        late ReportProvider provider;
        late CommunityGate gate;
        late CommunityAuthService auth;
        Completer<String?>? holdPersonal;
        var dataset = 0;
        var candidateLogouts = 0;
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        const permissions = MethodChannel(
          'com.fentanest.mysafetyreport/permissions',
        );
        messenger.setMockMethodCallHandler(permissions, (_) async => null);
        addTearDown(
          () => messenger.setMockMethodCallHandler(permissions, null),
        );

        installAuthProtocolAdapter();
        addTearDown(clearAuthProtocolAdapter);
        await tester.runAsync(() async {
          dir = await Directory.systemTemp.createTemp('sharing-root-lifetime-');
          await databaseFactory.setDatabasesPath(dir.path);
          SharedPreferences.setMockInitialValues({
            AppPrefsKeys.appMode: 'standalone',
            AppPrefsKeys.standaloneUsername: 'official',
            'official_session_epoch': 'epoch',
          });
          FlutterSecureStorage.setMockInitialValues({
            StandaloneAuthService.sessionStorageKey: const OfficialSession(
              token: 'test-fixture',
              username: 'official',
              epoch: 'epoch',
              cookies: {'JSESSIONID': 'test-fixture'},
            ).encode(),
          });
          await LocalDbService.adoptOwnerIfEmpty('910001');
          store = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
          auth = CommunityAuthService(
            config: testAuthConfig(),
            client: MockClient((request) async {
              if (request.url.path.endsWith('/logout')) {
                candidateLogouts++;
                return http.Response('', 204);
              }
              expect(request.url.path, '/auth/v1/user');
              return http.Response(
                jsonEncode({
                  'id': 'fixture-user',
                  'identities': [
                    {
                      'provider': 'kakao',
                      'identity_data': {'sub': '910002'},
                    },
                  ],
                }),
                200,
              );
            }),
          );
          gate = CommunityGate(
            config: testAuthConfig(),
            auth: auth,
            store: store,
            configStatus: () => 'ok',
            appMode: () => 'standalone',
            datasetGeneration: () => dataset,
            officialAccountId: () async =>
                holdPersonal == null ? 'official' : await holdPersonal.future,
            mayQuerySharingOverride: () async => false,
          );
          provider = ReportProvider();
          await provider.init();
          await gate.refreshNow();
          expect(gate.canBrowse, true);
        });
        addTearDown(() async {
          holdPersonal?.complete('official');
          gate.dispose();
          provider.dispose();
          await gate.idleForTest();
          await LocalDbService.closeDb();
          await CommunityStore.closeForTest(store.path);
          await dir.delete(recursive: true);
        });

        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<ReportProvider>.value(value: provider),
              ChangeNotifierProvider<CommunityGate>.value(value: gate),
              ChangeNotifierProvider(
                create: (_) => NotificationHistoryProvider(),
              ),
            ],
            child: const SafetyReportApp(),
          ),
        );
        await _advance(tester);
        final nav = tester.state<NavigatorState>(find.byType(Navigator).first);
        nav.push(
          MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text(fixtureReview)),
          ),
        );
        await _advance(tester);
        expect(find.text(fixtureReview), findsOneWidget);

        // Hold the actual local-access read open so a denial notification can
        // arrive before the same file, official account and owner are rechecked.
        holdPersonal = Completer<String?>();
        await tester.runAsync(() async {
          expect(
            await auth.offerAuthenticationTokens({
              'access_token': 'candidate-fixture',
              'refresh_token': 'candidate-refresh-fixture',
              'expires_in': 3600,
            }),
            CommunityLinkOutcome.confirmRequired,
          );
          expect(await auth.sessionKakaoId(), isNull);
          if (resumeFirst) {
            gate.didChangeAppLifecycleState(AppLifecycleState.resumed);
          }
          if (commit) {
            expect(await auth.confirmCandidate(), isTrue);
          } else {
            await auth.cancelCandidate();
          }
          if (!resumeFirst) {
            gate.didChangeAppLifecycleState(AppLifecycleState.resumed);
          }
        });
        await _advance(tester);
        expect(candidateLogouts, commit ? 0 : 1);
        expect(await auth.sessionKakaoId(), commit ? '910002' : null);
        expect(find.text(fixtureReview), findsOneWidget);

        holdPersonal.complete('official');
        holdPersonal = null;
        await tester.runAsync(() async {
          await gate.idleForTest();
          await LocalDbService.setMeta(
            LocalDbService.officialChangePendingKey,
            'fixture',
          );
          dataset++;
          gate.onAppModeChanged();
          await gate.idleForTest();
        });
        await _advance(tester);
        expect(gate.canBrowse, false);
        expect(find.text(fixtureReview), findsNothing);
        gate.stopPolling();
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }
}
