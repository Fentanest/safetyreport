import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/campaign/control/creation_activation.dart';
import 'package:safetyreport/community/capture/reconnect_outbox.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/gate/access_evidence.dart';
import 'package:safetyreport/community/notify/user_action_notifier.dart';
import 'package:safetyreport/community/reconfirmation/reconfirmation_record.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/screens/sharing_setup_screen.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/auth_protocol_adapter.dart';
import 'fake_account.dart';

const _official = 'fixture-official';
const _owner = '550e8400-e29b-41d4-a716-446655440000';
const _member = '910001';
const _login = 'fixture-login';
const _oldConnection = 'fixture-old-connection';
const _firstShareKey = 'sharing_first_job_confirmation_v1';
const _failure = '공유 시작을 마치지 못했어요. 다시 시도해 주세요.';
const _newDialog = '이 휴대폰으로 공유를 옮길까요?';

Future<void> _until(WidgetTester tester, bool Function() done) async {
  for (var attempt = 0; attempt < 200; attempt++) {
    await tester.pump();
    if (done()) return;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
  }
  fail(
    'Visible text: ${tester.widgetList<Text>(find.byType(Text)).map((text) => text.data).join(' / ')}',
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfiNoIsolate;

  const storage = FlutterSecureStorage();
  late Directory directory;
  late CommunityStore store;
  late CommunityAuthService auth;
  late CommunityGate gate;
  late FakeAccountServer server;
  late List<Map<String, dynamic>> diagnostics;
  late List<Object?> alerts;
  late int startCalls;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('sharing-start-cause-');
    await databaseFactory.setDatabasesPath(directory.path);
    store = await CommunityStore.open(scopeRoot: '${directory.path}/scope');
    await store.setMeta('local_dataset_id', 'fixture-dataset');
    await store.setMeta('db_incarnation', 'fixture-incarnation');
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: _official,
      AppPrefsKeys.sharingSelected: true,
    });
    FlutterSecureStorage.setMockInitialValues({});
    auth = CommunityAuthService(
      config: testAuthConfig(),
      client: MockClient((_) async => fail('unexpected auth request')),
    );
    diagnostics = [];
    alerts = [];
    startCalls = 0;
    final previousPermission = UserActionNotifier.permissionGranted;
    final previousShow = UserActionNotifier.show;
    UserActionNotifier.permissionGranted = () async => true;
    UserActionNotifier.show = (args) async => alerts.add(args['event_type']);
    addTearDown(() {
      UserActionNotifier.permissionGranted = previousPermission;
      UserActionNotifier.show = previousShow;
    });
    final previousSink = RuntimeDiagnostics.sink;
    RuntimeDiagnostics.sink = (line) {
      diagnostics.add(
        jsonDecode(line.substring(RuntimeDiagnostics.tag.length + 1))
            as Map<String, dynamic>,
      );
    };
    addTearDown(() => RuntimeDiagnostics.sink = previousSink);
    SharingScope.install(SharingStatusService(store: store));
  });

  tearDown(() async {
    gate.dispose();
    await gate.idleForTest();
    server.client.close();
    SharingScope.resetForTest();
    await CommunityStore.closeForTest(store.path);
    await directory.delete(recursive: true);
  });

  Future<void> prepare({required String? login, String? connection}) async {
    await storage.write(
      key: CommunityAuthService.sessionKey,
      value: jsonEncode({
        'v': 1,
        'state': 'active',
        'access_token': 'fixture-access',
        'refresh_token': 'fixture-refresh',
        'expires_at':
            DateTime.now()
                .add(const Duration(hours: 1))
                .millisecondsSinceEpoch ~/
            1000,
        'user_id': _owner,
        'kakao_id': _member,
        'connected_at': '2026-10-21T01:00:00Z',
        'login_instance': ?login,
      }),
    );
    final fingerprint = (await auth.sessionFingerprint())!;
    if (connection != null) {
      await storage.write(
        key: CommunityGate.connectionStorageKey,
        value: jsonEncode({
          'v': 1,
          'connection_id': _oldConnection,
          'connection_secret': 'fixture-secret',
          'dataset_key': datasetKeyForOfficialId(_official),
          'writer_epoch': 3,
        }),
      );
    }
    server = FakeAccountServer(
      status: () =>
          statusJson(fingerprint: fingerprint)
            ..['official_account'] = {'dataset_key': datasetKeyForOfficialId(_official)}
            ..['connection'] = connection == null
                ? null
                : {
                    'status': connection,
                    if (connection == 'active') ...{
                      'bound_to_current_session': true,
                      'writer_epoch': 3,
                    },
                  },
    )..conflictUnlessTakeover = true;
    await auth.load();
    gate = CommunityGate(
      config: testAuthConfig(),
      auth: auth,
      store: store,
      accountClient: server.accountClient(),
      configStatus: () => 'ok',
      appMode: () => 'standalone',
      officialAccountId: () async => _official,
      checkDataOwner: ownerOk,
      deviceLabel: () => 'fixture-phone',
    );
  }

  final confirm = find.byKey(const Key('sharingRecoveryConfirm'));
  final transfer = find.text(_newDialog);

  Future<void> open(
    WidgetTester tester, {bool interactive = false, bool startSucceeds = false}
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: SharingSetupScreen(
          auth: auth,
          gate: gate,
          store: store,
          officialUsername: _official,
          dbOwner: () async => _member,
          proofBuilder: (_) async => fail('existing consent needs no proof'),
          starter: (scope, {required reason}) async {
            startCalls++;
            if (!startSucceeds) return null;
            return ShareUploadProgress(
              scope: scope, phase: ShareUploadPhase.queued,
              checkedReports: 0, completedReports: 0, pendingReports: 0,
              collectionComplete: false, updatedAt: DateTime.now(),
            );
          },
        ),
      ),
    );
    if (interactive) {
      final intro = find.text('공유 설정 계속하기');
      await _until(tester, () => intro.evaluate().isNotEmpty);
      await tester.ensureVisible(intro);
      await tester.tap(intro);
    }
    await _until(tester, () => confirm.evaluate().isNotEmpty);
    await tester.ensureVisible(confirm);
    await tester.pump();
  }

  void expectBlockedWriter(String code) {
    expect(
      (
        gate.canEnter,
        gate.writerConnectionDelayed,
        gate.writerConnectionBlockCode,
        gate.writerSuperseded,
        gate.hasConfirmedCaptureWriter,
        gate.notice,
      ),
      (true, false, code, true, false, null),
    );
  }

  Iterable<Map<String, dynamic>> events(String event, {String? stage}) =>
      diagnostics.where(
        (entry) =>
            entry['event'] == event &&
            (stage == null || entry['stage'] == stage),
      );

  Future<void> refreshGate(WidgetTester tester) async {
    var finished = false;
    final refresh = gate.refreshNow().then((_) => finished = true);
    await _until(tester, () => finished);
    await refresh;
  }

  for (final overlapping in [false, true]) {
    testWidgets(
      overlapping
          ? 'S20: a queued ordinary refresh does not absorb explicit start or hide transfer'
          : 'S20: a superseded connection with another active writer offers transfer without overlap',
      (tester) async {
        installAuthProtocolAdapter();
        addTearDown(clearAuthProtocolAdapter);
        await prepare(login: _login, connection: 'superseded');
        expect(auth.state.value.phase, CommunityAccountPhase.connected);
        await open(tester);
        final beforeStart = server.statusCalls;
        if (overlapping) {
          final releaseStatus = Completer<void>();
          server.statusDelay = releaseStatus.future;
          final ordinary = gate.refreshNow();
          await _until(tester, () => server.statusCalls == beforeStart + 1);
          bool? queuedRead;
          final queued = gate.refreshAfterChange().then((read) {
            queuedRead = read;
          });
          try {
            await tester.tap(confirm);
            String? intent;
            var reading = false;
            await _until(tester, () {
              if (intent != null) return true;
              if (!reading) {
                reading = true;
                unawaited(
                  store.meta(_firstShareKey).then((value) {
                    intent = value;
                    reading = false;
                  }),
                );
              }
              return false;
            });
            await tester.pump();
          } finally {
            releaseStatus.complete();
          }
          await _until(tester, () => queuedRead != null);
          await Future.wait([ordinary, queued]);
          expect(queuedRead, isTrue);
        } else {
          await tester.tap(confirm);
        }

        await _until(tester, () => transfer.evaluate().isNotEmpty);
        expect(gate.lastStatus?.connection?['status'], 'superseded');
        expect(gate.lastStatus?.consentGrantId, 'grant-1');
        expect(server.count('/consent'), 0);
        expect(startCalls, 0);
        expect(events('shareStart'), isEmpty);
        expectBlockedWriter('writer_conflict');
        expect(gate.writerConflict, isNotNull);
        expect(server.registerTakeovers, [false]);
        expect(server.statusCalls - beforeStart, overlapping ? 3 : 1);
        await tester.tap(find.text('취소'));
        await tester.pumpAndSettle();
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  for (final malformedIntent in [false, true]) {
    testWidgets(
      malformedIntent
          ? 'S20 active writer: malformed reconnect intent blocks sharing without alleging takeover'
          : 'S20 active writer: SQLite context activation failure clears a stale takeover notice',
      (tester) async {
        installAuthProtocolAdapter();
        addTearDown(clearAuthProtocolAdapter);
        await prepare(login: _login, connection: 'active');
        await prepareReconnectOutbox(
          store,
          fingerprint: await auth.sessionFingerprint(),
          consentGrantId: 'grant-1',
          stored: {
            'dataset_key': datasetKeyForOfficialId(_official),
            'connection_id': _oldConnection,
          },
          current: () {},
        );
        final validIntent = await store.meta(reconnectOutboxKey);
        expect(validIntent, isNotNull);
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool(UserActionNotifier.prefsWriterSuperseded, true);

        if (malformedIntent) {
          await refreshGate(tester);
          expect(await store.activeContext(), isNotNull);
          expect(await store.meta(reconnectOutboxKey), validIntent);
          // Also exercise an update from another engine after the gate loaded prefs.
          await prefs.setBool(UserActionNotifier.prefsWriterSuperseded, true);
          await store.setMeta(reconnectOutboxKey, '{');
          await expectLater(
            recoverReconnectedOutbox(
              store,
              projectNamespace: 'fixture-namespace',
              current: () {},
            ),
            throwsFormatException,
          );
        } else {
          // Fail the real INSERT in setContext, leaving reads and deactivation usable.
          await store.db.execute('''
CREATE TRIGGER fixture_activation_fault BEFORE INSERT ON context
WHEN NEW.state = 'active'
BEGIN SELECT RAISE(ABORT, 'fixture activation write failed'); END
''');
          await expectLater(
            store.setContext({}),
            throwsA(isA<DatabaseException>()),
          );
        }

        await refreshGate(tester);
        expect(gate.writerSuperseded, isFalse);
        expect(
          prefs.getBool(UserActionNotifier.prefsWriterSuperseded),
          isFalse,
        );
        await open(tester);
        final beforeStart = server.statusCalls;
        for (var attempt = 1; attempt <= 2; attempt++) {
          diagnostics.clear();
          await tester.tap(confirm);
          final result = find.text('$_failure (activation_failed)');
          await _until(tester, () => result.evaluate().isNotEmpty);
          expect(gate.lastStatus?.connection?['status'], 'active');
          expect(
            gate.lastStatus?.connection?['bound_to_current_session'],
            true,
          );
          final statusRequest = server.requests.lastWhere(
            (request) => request.url.path.endsWith('/status'),
          );
          expect(jsonDecode(statusRequest.body), {
            'protocol': 1,
            'connection_id': _oldConnection,
          });
          expect(gate.writerConflict, isNull);
          expect(
            (
              gate.canEnter,
              gate.writerConnectionDelayed,
              gate.writerConnectionBlockCode,
              gate.writerSuperseded,
              gate.hasConfirmedCaptureWriter,
              gate.notice,
            ),
            (true, true, null, false, false, null),
          );
          final sharing = assembleSharingStatus(
            requireFreshSharing: gate.requireFreshSharing,
            store: store,
          );
          expect((await sharing.check()).isSharingActive, isFalse);
          expect(
            (await store.context())?['inactive_reason'],
            'writer:activation_failed',
          );
          expect(
            prefs.getBool(UserActionNotifier.prefsWriterSuperseded),
            isFalse,
          );
          expect(
            await store.meta(reconnectOutboxKey),
            malformedIntent ? '{' : validIntent,
          );
          expect(server.statusCalls - beforeStart, attempt);
          expect(server.count('/connections-rebind'), 0);
          expect(server.count('/consent'), 0);
          expect(server.registerTakeovers, isEmpty);
          expect(startCalls, 0);
          final error = events('shareStart', stage: 'error').single;
          expect(
            (error['code'], error['phase']),
            ('activation_failed', 'share_start_gate'),
          );
          final localError = events('localDb', stage: 'error')
              .where(
                (entry) => (entry['step'] as String).startsWith('activation_'),
              )
              .single;
          expect(
            (localError['step'], localError['error']),
            malformedIntent
                ? ('activation_reconnect_read', 'format')
                : ('activation_context_write', 'sqlite'),
          );
          expect(
            jsonEncode(localError),
            isNot(contains('fixture activation write failed')),
          );
          expect(transfer, findsNothing);
        }
        expect(
          alerts,
          isNot(
            contains(
              UserActionNotifier.eventType(
                UserActionNotifier.reasonWriterSuperseded,
              ),
            ),
          ),
        );
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets(
    'a retained reconfirmation failure goes to the recovery screen before writing a start intent',
    (tester) async {
      installAuthProtocolAdapter();
      addTearDown(clearAuthProtocolAdapter);
      await prepare(login: _login, connection: 'active');
      await store.setMeta(reconfirmationFenceKey, '{}');
      const damagedRecord = '{';
      await store.setMeta(reconfirmationKey, damagedRecord);
      await store.setMeta(
        'access_explicit_denial_v1',
        'official_account_change_required',
      );
      final held = gate.refreshNow();
      await _until(tester, () => gate.isChecked);
      expect((await held).state, 'verification_required');
      expect(server.statusCalls, 0);

      await open(tester);
      final beforeStart = server.statusCalls;
      await tester.tap(confirm);
      await _until(
        tester,
        () => find.text('지도 공유 연결 확인').evaluate().isNotEmpty,
      );
      expect(find.text('이 휴대폰의 이전 연결을 확인할 수 없어 공유를 멈췄어요.'), findsOneWidget);
      expect(find.text('문의하기'), findsOneWidget);
      expect(confirm, findsNothing);
      expect(await store.meta(_firstShareKey), isNull);
      expect(await store.meta(reconfirmationKey), damagedRecord);
      expect(
        await store.meta('access_explicit_denial_v1'),
        'official_account_change_required',
      );
      expect(server.statusCalls, beforeStart);
      expect(server.registerTakeovers, isEmpty);
      expect(startCalls, 0);
      expect(
        events(
          'reconfirmation',
        ).map((record) => (record['code'], record['phase'])),
        contains(('evidence_format', 'continuePreparation')),
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('ordinary sharing starts on the production status without an echoed connection ID', (
    tester,
  ) async {
    installAuthProtocolAdapter();
    addTearDown(clearAuthProtocolAdapter);
    await prepare(login: _login, connection: 'active');
    await open(tester, startSucceeds: true);
    final beforeStart = server.statusCalls;
    await tester.tap(confirm);
    await _until(tester, () => startCalls == 1);
    expect(gate.canEnter, isTrue);
    expect(gate.writerConnectionFailureCode, isNull);
    expect(gate.hasConfirmedCaptureWriter, isTrue);
    expect(server.statusCalls - beforeStart, 1);
    expect(server.registerTakeovers, isEmpty);
    expect(events('shareStart', stage: 'error'), isEmpty);
    expect(startCalls, 1);
    final origin = jsonDecode((await store.meta('sharing_capture_origin_v1'))!) as Map;
    expect(origin['connection_id'], _oldConnection);
    expect(origin['writer_epoch'], 3);
    final prefs = await SharedPreferences.getInstance();
    final proof = AccessEvidence.decode(prefs.getString(processingIdentityKey))!;
    expect(proof['upload_verified'], isTrue);
    expect(proof.containsKey('reconfirmation_id'), isFalse);
    expect(proof.containsKey('reconfirmation_denial'), isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('missing writer proof keeps sharing stopped and reports the writer check', (tester) async {
    installAuthProtocolAdapter();
    addTearDown(clearAuthProtocolAdapter);
    await prepare(login: _login, connection: 'active');
    final productionStatus = server.statusFn;
    server.statusFn = () {
      final status = productionStatus();
      // The server confirms the saved connection at a different epoch.
      // A successful account verdict is not proof of this writer.
      (status['connection'] as Map)['writer_epoch'] = 99;
      return status;
    };
    await open(tester, startSucceeds: true);
    final beforeStart = server.statusCalls;
    await tester.tap(confirm);
    final error = find.text('$_failure (verification_required)');
    await _until(tester, () => error.evaluate().isNotEmpty);
    expect(gate.canEnter, isTrue);
    expect(gate.hasConfirmedCaptureWriter, isFalse);
    expect(server.statusCalls - beforeStart, 2);
    expect(startCalls, 0);
    expect(await store.meta('sharing_capture_origin_v1'), isNull);
    expect(
      events('shareStart', stage: 'error').map((event) => (event['code'], event['target'])),
      [('verification_required', 'share_start_writer_proof')],
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final login in [null, _login]) {
    testWidgets(
      login == null
          ? 'K20: failed auth installation leaves an otherwise usable legacy session without a login instance'
          : 'K20 control: the same auth installation failure with a login instance reaches the gate',
      (tester) async {
        const reason = 'legacy_read_malformed';
        const installCode = 'bootstrap_$reason';
        AuthCommitFenceBindings.productBootstrap = () async {
          // Inject the failure after the native/legacy-adoption boundary.
          // The product lifecycle, session reader and screen remain real.
          RuntimeDiagnostics.emit(
            RuntimeDiagEvent.bootstrap,
            RuntimeDiagStage.error,
            code: reason,
            error: const CreationActivationRefused(reason),
          );
          throw const AuthFenceWait(installCode);
        };
        addTearDown(() => AuthCommitFenceBindings.productBootstrap = null);
        await prepare(login: login);
        expect(auth.state.value.phase, CommunityAccountPhase.preparing);
        expect(AuthCommitFenceBindings.sessionTransitions, isNull);
        expect(events('bootstrap', stage: 'error').single['code'], reason);
        expect(
          events('authInstall', stage: 'error').single['code'],
          installCode,
        );
        expect(
          events('authRecovery', stage: 'observed').single['code'],
          installCode,
        );
        expect(
          events('authInstall', stage: 'error').single.containsKey('code_ref'),
          isFalse,
        );
        expect(
          events(
            'authRecovery',
            stage: 'observed',
          ).single.containsKey('code_ref'),
          isFalse,
        );
        final session = (await auth.externalAuthSession())!;
        expect(
          (session.usable, session.ownerId, session.loginInstance),
          (true, _owner, login),
        );
        expect(await auth.sessionUserId(), _owner);
        expect(await auth.workLogIdentity(), isNotNull);
        await open(tester, interactive: true);
        expect(auth.state.value.phase, CommunityAccountPhase.connected);
        final shouldFailBeforeGate = login == null;
        final statusCalls = server.statusCalls;
        await tester.tap(confirm);
        await _until(
          tester,
          () =>
              (shouldFailBeforeGate
                      ? find.text(
                          '$_failure (share_start_login_instance_missing)',
                        )
                      : transfer)
                  .evaluate()
                  .isNotEmpty,
        );
        expect(server.count('/consent'), 0);
        expect(startCalls, 0);
        if (shouldFailBeforeGate) {
          final error = events('shareStart', stage: 'error').single;
          expect(
            (error['code'], error['phase']),
            ('share_start_login_instance_missing', 'share_start_gate'),
          );
          expect(server.statusCalls, statusCalls);
          expect(server.registerTakeovers, isEmpty);
          expect(transfer, findsNothing);
        } else {
          expect(server.statusCalls, statusCalls + 1);
          expect(server.registerTakeovers, [false]);
          expect(gate.writerConflict, isNotNull);
          await tester.tap(find.text('취소'));
          await tester.pumpAndSettle();
        }
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }
}
