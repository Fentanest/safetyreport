import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:app_file_storage/app_file_storage.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/consent_history.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/sharing_restart_service.dart';
import 'package:safetyreport/community/soft_reset.dart';
import 'package:safetyreport/community/upload/upload_background.dart'
    show headlessSoftReset;
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/shared_history_upload_obligations.dart';
import 'package:safetyreport/services/sharing_restart_judge.dart';
import 'package:safetyreport/services/sharing_restart_request.dart';
import 'package:safetyreport/services/transfer_family.g.dart';
import 'package:safetyreport/services/transfer_intake.dart';
import 'package:safetyreport/services/transfer_intake_runner.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/auth_protocol_adapter.dart';

enum _Cut { beforeSqlCommit, beforeConnectionDelete, beforeSessionEnd }

class _CutStorage extends FlutterSecureStorage {
  bool stopBeforeConnectionDelete = false;

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) {
    if (stopBeforeConnectionDelete && key == 'community_connection_v1') {
      throw StateError('cut_before_connection_delete');
    }
    return super.delete(
      key: key,
      iOptions: iOptions,
      aOptions: aOptions,
      lOptions: lOptions,
      webOptions: webOptions,
      mOptions: mOptions,
      wOptions: wOptions,
    );
  }
}

class _CutAuth extends CommunityAuthService {
  _CutAuth(FlutterSecureStorage storage)
    : super(storage: storage, sessionTransitions: AuthProtocolAdapter());

  bool stopBeforeSessionEnd = false;

  @override
  Future<String?> getAccessToken() async => 'fixture-access';

  @override
  Future<CommunityDisconnectResult> disconnect() {
    if (stopBeforeSessionEnd) throw StateError('cut_before_session_end');
    return super.disconnect();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  const id = '0f8fad5b-d9cb-469f-a165-70867728950e';
  const original = {
    'verdict': 'not_eligible',
    'reason': 'control_family_lost',
    'planPhase': null,
    'planBound': null,
  };
  late Directory root;
  late CommunityStore store;
  late _CutStorage secure;
  late _CutAuth auth;
  late CommunityGate gate;
  late SharingRestartService service;
  late SharingRestartRequestStore requests;
  late List<String> calls;
  late String account;
  late Map<String, String> originalSecure;

  // Native supplies a D320 candidate. Both eligibility and the cold runner
  // use the production obligation reader on the SQLite database and secure slots.
  setUp(() async {
    root = await Directory.systemTemp.createTemp('sharing-reset-cut');
    addTearDown(() => root.delete(recursive: true));
    final copy = await Directory(
      '${root.path}/sharing-restart-reads/$id',
    ).create(recursive: true);
    store = await CommunityStore.open(
      path: '${copy.path}/community.db',
      scopeRoot: '${root.path}/scope',
      factory: databaseFactoryFfi,
    );
    addTearDown(store.db.close);
    secure = _CutStorage();
    originalSecure =
        (jsonDecode(
                  await File(
                    'test/fixtures/sharing_restart_writer_secure.json',
                  ).readAsString(),
                )
                as Map)
            .cast<String, String>();
    FlutterSecureStorage.setMockInitialValues({
      ...originalSecure,
      'personal': 'untouched',
    });
    SharedPreferences.setMockInitialValues({});
    auth = _CutAuth(secure);
    account = (await auth.sessionFingerprint())!;
    gate = CommunityGate(auth: auth, store: store, secureStorage: secure);
    addTearDown(gate.dispose);
    requests = SharingRestartRequestStore(
      noBackupRoot: '${root.path}/no_backup',
    );
    calls = [];
    final database = (await store.meta('db_incarnation'))!;
    final transfer =
        jsonDecode(
              await File(
                'test/fixtures/transfer_evidence_v3.json',
              ).readAsString(),
            )
            as Map<String, dynamic>;
    transfer['decisive']['attestationSequence'] = 'present';
    transfer['sharedDbIncarnation'] = {
      'state': 'present',
      'value': database,
      'reason': 'read',
    };
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(DatabaseStorage.channel, (call) async {
      calls.add(call.method);
      switch (call.method) {
        case 'transferEvidence':
          return {
            ...transfer,
            'sharedFiles': {
              for (final name in transferSharedFiles)
                name: name == 'databases/community.db'
                    ? {
                        'state': 'present',
                        'bytes': await File(store.db.path).length(),
                      }
                    : {'state': 'absent', 'bytes': null},
            },
          };
        case 'transferRestartEligibility':
          return original;
        case 'transferRestartInspectHistory':
          return {
            'original': original,
            'status': 'absent_family',
            'kind': 'no_plan',
            'sourceRef': 'a' * 64,
            'captureId': id,
            'snapshotPath': store.db.path,
            'captureRetryPath': null,
          };
        case 'transferRestartConfirmHistory':
        case 'transferRestartUpdateHistory':
          final raw = (call.arguments as Map)['request'] as String;
          await requests.write(SharingRestartRecord.fromWire(jsonDecode(raw)));
          return call.method == 'transferRestartConfirmHistory' ? true : null;
        case 'transferRestartBeginHistory':
        case 'transferQuarantineMove':
          fail('Unfinished withdrawal reached ${call.method}');
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(DatabaseStorage.channel, null),
    );
    service = SharingRestartService(
      android: true,
      requests: requests,
      startupDecision: () => const NotTransferred('original'),
      readFacts: () async => SharingRestartFacts(
        android: true,
        transferBlock: null,
        personalChange: TransferRead.absent,
        communityFile: TransferRead.present,
        dbIncarnation: RestartFactValue.present(database),
        authorityDbUuid: const RestartFactValue.absent(),
        deletionPending: TransferRead.absent,
        officialScopePending: TransferRead.absent,
        unlink: RestartUnlinkCheck.notChecked,
      ),
    );
    addTearDown(service.state.dispose);
  });

  Future<SharedUploadObligations> read() =>
      readSharedUploadObligations(store.db.path, secure);
  Future<Map<String, List<int>>> originalDatabase() async {
    final bytes = <String, List<int>>{};
    for (final suffix in ['', '-wal', '-journal']) {
      final file = File('${store.db.path}$suffix');
      if (await file.exists()) bytes[suffix] = await file.readAsBytes();
    }
    return bytes;
  }

  Future<void> cut(_Cut point, {bool headless = false}) async {
    switch (point) {
      case _Cut.beforeSqlCommit:
        await store.db.execute(
          "CREATE TEMP TRIGGER cut_reset BEFORE DELETE ON context "
          "BEGIN SELECT RAISE(ABORT,'cut_before_reset_sql'); END",
        );
      case _Cut.beforeConnectionDelete:
        secure.stopBeforeConnectionDelete = true;
      case _Cut.beforeSessionEnd:
        auth.stopBeforeSessionEnd = true;
    }
    final error = switch (point) {
      _Cut.beforeSqlCommit => 'cut_before_reset_sql',
      _Cut.beforeConnectionDelete => 'cut_before_connection_delete',
      _Cut.beforeSessionEnd => 'cut_before_session_end',
    };
    try {
      await expectLater(
        headless
            ? headlessSoftReset(store, account, null, auth: auth)
            : gate.softReset('account_removed'),
        throwsA(predicate((e) => e.toString().contains(error))),
      );
    } finally {
      if (point == _Cut.beforeSqlCommit) {
        await store.db.execute('DROP TRIGGER cut_reset');
      }
      secure.stopBeforeConnectionDelete = false;
      auth.stopBeforeSessionEnd = false;
    }
    expect(
      await store.db.query('context'),
      point == _Cut.beforeSqlCommit ? isNotEmpty : isEmpty,
    );
    expect(
      await secure.read(key: 'community_connection_v1'),
      point == _Cut.beforeSessionEnd
          ? null
          : originalSecure['community_connection_v1'],
    );
    expect(
      await secure.read(key: CommunityAuthService.sessionKey),
      originalSecure[CommunityAuthService.sessionKey],
    );
    expect(await store.meta('revoke_pending'), isNull); // remote reset
  }

  for (final point in _Cut.values) {
    for (final confirmed in [false, true]) {
      test(
        '${point.name} blocks ${confirmed ? "cold apply" : "setup offer"}',
        () async {
          final offer = await service.evaluateForSharingSetup();
          expect(offer, isNotNull);
          if (confirmed) {
            await service.confirmSharedHistory(offer!, current: () => true);
          }
          await cut(
            point,
            headless: confirmed && point == _Cut.beforeSqlCommit,
          );
          final kept = await secure.readAll();
          final databaseBefore = await originalDatabase();
          final prefs = await SharedPreferences.getInstance();
          final gateCache = prefs.getString('community_gate_cache_v1');
          calls.clear();
          final obligations = await read();
          if (confirmed) {
            final runner = TransferIntakeRunner(
              android: true,
              secure: secure,
              restartRequests: requests,
              readPersonalChange: () async => TransferRead.absent,
              sharedHistoryWriterFence: <T>(Future<T> Function() body) =>
                  body(),
            );
            final step = (await runner.run()).restart;
            expect(calls, isNot(contains('transferRestartBeginHistory')));
            expect(step, isA<RestartStepNotApplied>());
            final record =
                (await requests.read() as RestartRequestPresent).record;
            expect(
              record.outcome,
              SharedHistoryRestartRefusal.outstanding.wire,
            );
          } else {
            expect(await service.evaluateForSharingSetup(), isNull);
            await service.confirmSharedHistory(offer!, current: () => true);
            expect(await requests.read(), isA<RestartRequestAbsent>());
          }
          expect(calls, isNot(contains('transferRestartBeginHistory')));
          expect(calls, isNot(contains('transferQuarantineMove')));
          expect(obligations, SharedUploadObligations.outstanding);
          expect(await secure.readAll(), kept);
          expect(await originalDatabase(), databaseBefore);
          await prefs.reload();
          expect(prefs.getString('community_gate_cache_v1'), gateCache);
        },
      );
    }
  }
  for (final keep in [true, false]) {
    test(
      'normal cleanup publishes completion with keepSession=$keep',
      () async {
        await gate.softReset('account_removed', keepSession: keep);
        expect(await store.db.query('context'), isEmpty);
        expect(await secure.read(key: 'community_connection_v1'), isNull);
        expect(
          await secure.read(key: CommunityAuthService.sessionKey),
          keep ? originalSecure[CommunityAuthService.sessionKey] : null,
        );
        expect(await secure.read(key: 'personal'), 'untouched');
        final row = (await ConsentHistory(
          store,
          storage: secure,
        ).latest(account))!;
        expect(
          row['reset_completed_transition_count'],
          (row['transitions'] as List).length,
        );
        expect(await read(), SharedUploadObligations.idle);
        expect(await service.evaluateForSharingSetup(), isNotNull);
      },
    );
  }
  test(
    'local withdrawal still blocks after its confirmed SQL marker is removed',
    () async {
      final client = CommunityAccountClient(
        supabaseUrl: 'https://example.invalid',
        publishableKey: 'fixture',
        client: MockClient(
          (_) async => http.Response(
            jsonEncode({
              'protocol': 1,
              'grant_id': id,
              'revoked': true,
              'already_revoked': false,
              'lineage_active': false,
            }),
            200,
          ),
        ),
      );
      addTearDown(CommunityReset.resetForTest);
      await CommunityReset.begin(store, id, auth: auth, client: client);
      CommunityReset.pauseForegroundRetry();
      expect(await CommunityReset.pending(store), isNotNull);
      auth.stopBeforeSessionEnd = true;
      expect(
        await CommunityReset.attempt(
          store,
          auth: auth,
          client: client,
          force: true,
        ),
        isFalse,
      );
      expect(await CommunityReset.pending(store), isNull);
      expect(
        await secure.read(key: CommunityAuthService.sessionKey),
        originalSecure[CommunityAuthService.sessionKey],
      );
      expect(await read(), SharedUploadObligations.outstanding);
      expect(await service.evaluateForSharingSetup(), isNull);
      auth.stopBeforeSessionEnd = false;
      await CommunityReset.complete(store, auth: auth, storage: secure);
      expect(await secure.read(key: CommunityAuthService.sessionKey), isNull);
      expect(await read(), SharedUploadObligations.idle);
    },
  );

  test('retaining a session cannot discharge a pending session end', () async {
    final entered = Completer<void>(), resume = Completer<void>();
    final retiring = gate.softReset(
      'account_removed',
      endSession: () async {
        entered.complete();
        await resume.future;
        await auth.disconnect();
      },
    );
    await entered.future;
    try {
      await gate.softReset('account_removed', keepSession: true);
      expect(
        await secure.read(key: CommunityAuthService.sessionKey),
        originalSecure[CommunityAuthService.sessionKey],
      );
      expect(await read(), SharedUploadObligations.outstanding);
    } finally {
      resume.complete();
      await retiring;
    }
    expect(await read(), SharedUploadObligations.idle);
  });

  test('a late cleanup cannot acknowledge a later local revoke', () async {
    final entered = Completer<void>(), resume = Completer<void>();
    final reset = gate.softReset(
      'account_removed',
      endSession: () async {
        entered.complete();
        await resume.future;
        await auth.disconnect();
      },
    );
    await entered.future;
    try {
      final history = ConsentHistory(store, storage: secure);
      await history.event(
        account,
        'consent_required',
        'local-revoke',
        localRevoke: true,
      );
    } finally {
      resume.complete();
      await reset;
    }
    expect(await read(), SharedUploadObligations.outstanding);
    final row = (await ConsentHistory(store, storage: secure).latest(account))!;
    expect(row.containsKey('reset_completed_transition_count'), isFalse);
  });

  test(
    'retry after session removal finishes the same pending cleanup',
    () async {
      await expectLater(
        gate.softReset(
          'account_removed',
          endSession: () async {
            await auth.disconnect();
            throw StateError('cut_after_session_end');
          },
        ),
        throwsStateError,
      );
      expect(await auth.sessionFingerprint(), isNull);
      expect(await read(), SharedUploadObligations.outstanding);
      // Another DB must not claim the saved operation from this account.
      final other = await CommunityStore.open(
        path: '${root.path}/other/community.db',
        scopeRoot: '${root.path}/other/scope',
        factory: databaseFactoryFfi,
      );
      try {
        await CommunityReset.complete(other, auth: auth, storage: secure);
        expect(await read(), SharedUploadObligations.outstanding);
      } finally {
        await other.db.close();
      }
      await CommunityReset.complete(store, auth: auth, storage: secure);
      expect(await read(), SharedUploadObligations.idle);
      expect(await service.evaluateForSharingSetup(), isNotNull);
    },
  );
  test('retry cannot bind an old reset to the newer withdrawal', () async {
    await cut(_Cut.beforeSessionEnd);
    final history = ConsentHistory(store, storage: secure);
    await history.event(
      account,
      'consent_required',
      'local-revoke',
      localRevoke: true,
    );
    await CommunityReset.complete(store, auth: auth, storage: secure);
    expect(await secure.read(key: CommunityAuthService.sessionKey), isNull);
    expect(await read(), SharedUploadObligations.outstanding);
  });
  test(
    'replaying the same remote reset completes its pending cleanup',
    () async {
      await cut(_Cut.beforeConnectionDelete);
      await gate.softReset('account_removed');
      expect(await read(), SharedUploadObligations.idle);
      expect(await secure.read(key: CommunityAuthService.sessionKey), isNull);
    },
  );
}
