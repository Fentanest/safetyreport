import 'dart:convert';
import 'dart:io';

import 'package:app_file_storage/app_file_storage.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/consent_history.dart';
import 'package:safetyreport/community/sharing_restart_service.dart';
import 'package:safetyreport/community/sharing_restart_state.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/runner_legacy_transfer_evidence.dart';
import 'package:safetyreport/services/shared_history_upload_obligations.dart';
import 'package:safetyreport/services/sharing_restart_request.dart';
import 'package:safetyreport/services/transfer_family.g.dart';
import 'package:safetyreport/services/transfer_intake.dart';
import 'package:safetyreport/services/transfer_intake_runner.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _id = '0f8fad5b-d9cb-469f-a165-70867728950e';
const _other = '9b2f7a3e-1c4d-4e8f-a1b2-c3d4e5f60718';
const _at = '2026-12-02T00:00:00.000Z';
const _secure = FlutterSecureStorage();
const _eligibility = {
  'verdict': 'not_eligible',
  'reason': 'control_family_lost',
  'planPhase': null,
  'planBound': null,
};

class _SupportPath extends PathProviderPlatform {
  _SupportPath(this.path);
  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late CommunityStore store;
  late SharingRestartRequestStore requests;
  late SharingRestartService service;
  late List<String> calls;
  late String database;
  final consentKey = ConsentHistory.key(_id);
  const unlinkKey = CommunityAuthService.kakaoUnlinkProbeKey;
  final notice = jsonEncode({'v': 1, 'user_id': _id, 'stage': 'notice'});

  Future<void> writeReceipt(String installId, String incarnation) =>
      store.setMeta(
        'creation_receipt',
        jsonEncode({
          'v': 2,
          'creator': 'foreground',
          'operation': 'genesis',
          'created_at': _at,
          'creationOperationId': _id,
          'installationId': installId,
          'dbUuid': incarnation,
          'logicalStore': store.db.path,
          'phase': 'activated',
          'revision': 1,
          'activation': null,
        }),
      );

  Future<TransferIntakeOutcome> start() => TransferIntakeRunner(
    android: true,
    secure: _secure,
    restartRequests: requests,
    readPersonalChange: () async => TransferRead.absent,
    sharedHistoryWriterFence: <T>(Future<T> Function() body) => body(),
  ).run();

  void expectNoBegin() {
    expect(calls, isNot(contains('transferRestartBeginHistory')));
    expect(calls, isNot(contains('transferQuarantineMove')));
  }

  Future<void> confirm() async {
    final offer = await service.evaluateForSharingSetup();
    expect(offer, isNotNull);
    await service.confirmSharedHistory(offer!, current: () => true);
    expect(
      (await requests.read() as RestartRequestPresent).record.state,
      SharingRestartRequestState.requested,
    );
  }

  setUp(() async {
    calls = [];
    FlutterSecureStorage.setMockInitialValues({
      'personal_credential': 'fixture',
    });
    SharedPreferences.setMockInitialValues({});
    MainProcessTransferEvidence.resetForTest();
    final root = await Directory.systemTemp.createTemp('restart-recheck');
    final previousPath = await databaseFactory.getDatabasesPath();
    final previousProvider = PathProviderPlatform.instance;
    await databaseFactory.setDatabasesPath(root.path);
    PathProviderPlatform.instance = _SupportPath(root.path);
    final personal = await databaseFactory.openDatabase(
      '${root.path}/standalone_reports.db',
    );
    await personal.execute(
      'CREATE TABLE sync_meta(key TEXT PRIMARY KEY, value TEXT)',
    );
    await personal.close();
    final snapshot = Directory('${root.path}/sharing-restart-reads/$_id')
      ..createSync(recursive: true);
    store = await CommunityStore.open(
      path: '${snapshot.path}/$communityStoreFileName',
      scopeRoot: '${root.path}/scope',
      factory: databaseFactory,
    );
    database = (await store.meta('db_incarnation'))!;
    await writeReceipt(_id, database);
    requests = SharingRestartRequestStore(noBackupRoot: root.path);
    const installation = MethodChannel(
      'com.fentanest.mysafetyreport/attestation',
    );
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(installation, (call) async {
      expect(call.method, 'inspectExistingInstallation');
      return {'status': 'present', 'installId': _id};
    });
    messenger.setMockMethodCallHandler(DatabaseStorage.channel, (call) async {
      calls.add(call.method);
      switch (call.method) {
        case 'transferEvidence':
          final receipt = [
            {'t': 'text', 'v': await store.meta('creation_receipt')},
          ];
          return {
            'version': TransferEvidence.wireVersion,
            'sharedFiles': {
              for (final file in transferSharedFiles)
                file: file == 'databases/$communityStoreFileName'
                    ? {
                        'state': 'present',
                        'bytes': await File(store.db.path).length(),
                      }
                    : {'state': 'absent', 'bytes': null},
            },
            'decisive': {
              'nativeControlFamily': 'absent',
              'ownerCreationRecord': 'absent',
              'attestationSequence': 'present',
              'nativeWorkState': 'absent',
            },
            'ledger': 'neverBound',
            'creationReceipt': {'state': 'present', 'rows': receipt},
            'sharedDbIncarnation': {
              'state': 'present',
              'value': await store.meta('db_incarnation'),
              'reason': 'read',
            },
            'quarantine': {'state': 'none', 'id': null, 'phase': null},
            'userRestart': {'state': 'none', 'id': null},
            'communityRows': {
              'state': 'present',
              'authorityTable': false,
              'authority': [],
              'deletionPending': [],
              'creationReceipt': receipt,
            },
          };
        case 'transferRestartEligibility':
          return _eligibility;
        case 'transferRestartConfirm':
          final request = SharingRestartRecord.fromWire(
            jsonDecode((call.arguments as Map)['request'] as String),
          );
          expect(request.restartId, _id);
          expect(request.state, SharingRestartRequestState.requested);
          expect(request.eligibility, SharingRestartVerdict.unboundDamage);
          return 'already_requested';
        case 'transferRestartInspectHistory':
          return {
            'original': _eligibility,
            'status': 'absent_family',
            'kind': 'no_plan',
            'sourceRef': 'a' * 64,
            'captureId': _id,
            'snapshotPath': store.db.path,
            'captureRetryPath': null,
          };
        case 'transferRestartConfirmHistory':
        case 'transferRestartUpdateHistory':
          await requests.write(
            SharingRestartRecord.fromWire(
              jsonDecode((call.arguments as Map)['request'] as String),
            ),
          );
          return call.method == 'transferRestartConfirmHistory' ? true : null;
        case 'transferRestartBeginHistory':
          fail('The OWNER must receive no begin for changed evidence');
      }
      return null;
    });
    addTearDown(() async {
      messenger.setMockMethodCallHandler(DatabaseStorage.channel, null);
      messenger.setMockMethodCallHandler(installation, null);
      MainProcessTransferEvidence.resetForTest();
      PathProviderPlatform.instance = previousProvider;
      await databaseFactory.setDatabasesPath(previousPath);
      await store.db.close();
      await root.delete(recursive: true);
    });
    final startup = await start();
    expect(startup.decision, isA<NotTransferred>());
    MainProcessTransferEvidence.record(startup);
    service = SharingRestartService(
      android: true,
      requests: requests,
      newId: () => _id,
      unlinkProbe: () async => fail('V4 must not run the unlink probe'),
    );
    addTearDown(service.state.dispose);
  });

  test('null consent result stays unknown and blocks cold apply', () async {
    await confirm();
    await _secure.write(key: consentKey, value: '{"result":null}');
    final before = await _secure.readAll();
    expect(
      await readSharedUploadObligations(store.db.path, _secure),
      SharedUploadObligations.unknown,
    );
    calls.clear();
    expect((await start()).restart, isA<RestartStepFailed>());
    expectNoBegin();
    expect(await _secure.readAll(), before);
    final request = (await requests.read() as RestartRequestPresent).record;
    expect(request.state, SharingRestartRequestState.requested);
  });

  test('default v1 confirmation uses the same OWNER request slot', () async {
    final installed = await SharingRestartRequestStore().installLegacy(
      SharingRestartRecord.requested(
        restartId: _id,
        eligibility: SharingRestartVerdict.unboundDamage,
        requestedAtSec: 7,
      ),
    );
    expect(installed, InitialRestartInstall.alreadyRequested);
    expect(calls, contains('transferRestartConfirm'));
    expect(await requests.read(), isA<RestartRequestAbsent>());
  });

  test(
    'consent writer partial records require the fields their writer stores',
    () async {
      final history = ConsentHistory(store, storage: _secure);
      await history.acceptedExplicitly(_id);
      expect(
        await readSharedUploadObligations(null, _secure),
        SharedUploadObligations.idle,
      );
      await history.event(_id, 'consent_required', 'fixture');
      expect(
        await readSharedUploadObligations(null, _secure),
        SharedUploadObligations.idle,
      );

      final g1 = {'at': 10, 'member': _id, 'dataset': null, 'session': null};
      await _secure.write(
        key: consentKey,
        value: jsonEncode({'last_g1': g1, 'last_success_at': 10}),
      );
      expect(
        await readSharedUploadObligations(null, _secure),
        SharedUploadObligations.idle,
      );
      await history.clearG1(_id);
      expect(
        await readSharedUploadObligations(null, _secure),
        SharedUploadObligations.idle,
      );
      await _secure.write(
        key: consentKey,
        value: jsonEncode({
          'last_g1': {'at': 10, 'member': _id, 'dataset': null},
        }),
      );
      expect(
        await readSharedUploadObligations(null, _secure),
        SharedUploadObligations.idle,
      );
      for (final partial in [
        {'accepted_explicitly': true},
        {'local_revoke': false},
        {'result': 'ok'},
        {'last_g1': g1},
        {'last_g1': g1, 'last_success_at': 11},
      ]) {
        await _secure.write(key: consentKey, value: jsonEncode(partial));
        expect(
          await readSharedUploadObligations(null, _secure),
          SharedUploadObligations.unknown,
          reason: '$partial',
        );
      }
    },
  );

  test(
    'sessionless unlink notice leaves work idle and withholds the offer',
    () async {
      final offer = await service.evaluateForSharingSetup();
      expect(offer, isNotNull);
      await _secure.write(key: unlinkKey, value: notice);
      final before = await _secure.readAll();
      expect(
        await readSharedUploadObligations(store.db.path, _secure),
        SharedUploadObligations.idle,
      );
      expect(await service.evaluateForSharingSetup(), isNull);
      await service.confirmSharedHistory(offer!, current: () => true);
      expect(await requests.read(), isA<RestartRequestAbsent>());
      expect(calls, isNot(contains('transferRestartConfirmHistory')));
      expect(await _secure.readAll(), before);

      final saved =
          jsonDecode(
                File(
                  'test/fixtures/sharing_restart_writer_secure.json',
                ).readAsStringSync(),
              )
              as Map<String, Object?>;
      await _secure.write(
        key: CommunityAuthService.sessionKey,
        value: saved[CommunityAuthService.sessionKey] as String,
      );
      expect(await service.evaluateForSharingSetup(), isNotNull);
      expect(await _secure.read(key: unlinkKey), notice);
    },
  );

  test(
    'an unlink notice after confirmation keeps the existing notice in charge',
    () async {
      await confirm();
      await _secure.write(key: unlinkKey, value: notice);
      final before = await _secure.readAll();
      calls.clear();
      final restart = (await start()).restart;
      expect(
        restart,
        isA<RestartStepNotApplied>().having(
          (step) => step.reason,
          'reason',
          SharingRestartRefusal.kakaoUnlinked,
        ),
      );
      expect(SharingRestartService.startupState(restart), isNull);
      expectNoBegin();
      expect(await _secure.readAll(), before);
      final request = (await requests.read() as RestartRequestPresent).record;
      expect(request.outcome, SharingRestartRefusal.kakaoUnlinked.wire);
    },
  );

  test(
    'setup and confirmation recompute transfer after the DB is replaced',
    () async {
      final offer = await service.evaluateForSharingSetup();
      expect(offer, isNotNull);
      await store.setMeta('db_incarnation', _other);
      await writeReceipt(_other, _other);
      // Issue 151: a mismatched creation receipt no longer initiates T2(b).
      expect((await start()).decision, isA<NotTransferred>());
      await store.setMeta('creation_receipt', 'malformed creation receipt');
      expect(
        MainProcessTransferEvidence.outcome?.decision,
        isA<NotTransferred>(),
      );
      calls.clear();
      expect(await service.evaluateForSharingSetup(), isNull);
      await service.confirmSharedHistory(offer!, current: () => true);
      expect(calls, isNot(contains('transferRestartInspectHistory')));
      expect(calls, isNot(contains('transferRestartConfirmHistory')));
      expect(await requests.read(), isA<RestartRequestAbsent>());
      expect((await start()).decision, isA<TransferUnresolved>());
    },
  );

  Future<void> expectOffer(SharedUploadObligations expected) async {
    expect(await readSharedUploadObligations(store.db.path, _secure), expected);
    expect(
      await service.evaluateForSharingSetup(),
      expected == SharedUploadObligations.idle ? isNotNull : isNull,
    );
  }

  test(
    'V3 completed resend markers are valid only with the writer version',
    () async {
      final version = '2026-12-02.5|mobile-parser-7|v3:${'f' * 64}';
      const done = 'fine_estimate_resend_done';
      const cursor = 'fine_estimate_resend_cursor_version';
      await store.setMeta(done, version);
      await store.setMeta(cursor, version);
      await expectOffer(SharedUploadObligations.idle);
      await store.setMeta(cursor, version.replaceFirst('f', 'a'));
      await expectOffer(SharedUploadObligations.outstanding);
      await store.setMeta(done, version.substring(0, version.length - 1));
      await expectOffer(SharedUploadObligations.unknown);
    },
  );

  test(
    'a finished writer_superseded run and a pending run are independent',
    () async {
      await store.db.insert('upload_runs', {
        'run_id': _id,
        'trigger': 'manual',
        'result': 'writer_superseded',
        'started_at': _at,
        'finished_at': _at,
      });
      await expectOffer(SharedUploadObligations.idle);
      await store.db.insert('upload_runs', {
        'run_id': _other,
        'trigger': 'manual',
        'result': 'running',
        'started_at': _at,
      });
      await expectOffer(SharedUploadObligations.outstanding);
      await store.db.delete(
        'upload_runs',
        where: 'run_id = ?',
        whereArgs: [_other],
      );
      const reconnectKey = 'writer_reconnect_pending_v1';
      await store.setMeta(reconnectKey, jsonEncode({
        'fingerprint': 'a' * 32,
        'dataset': 'b' * 64,
        'connection': _id,
        'grant': _id,
        'local': (await store.meta('local_dataset_id'))!,
      }));
      await expectOffer(SharedUploadObligations.outstanding);
      await store.setMeta(reconnectKey, '{"owner":"$_id"}');
      await expectOffer(SharedUploadObligations.unknown);
      await store.db.delete(
        'meta',
        where: 'key = ?',
        whereArgs: [reconnectKey],
      );
      await store.db.update('upload_runs', {'finished_at': null});
      await expectOffer(SharedUploadObligations.outstanding);
      await store.db.update('upload_runs', {'finished_at': 'broken'});
      await expectOffer(SharedUploadObligations.unknown);
    },
  );

  test(
    'an empty ownership snapshot must be complete and match DB and account',
    () async {
      await store.db.execute(AuthCommitFence.schema);
      await store.db.insert('auth_authority', {
        'id': 1,
        'format_version': 1,
        'db_incarnation': database,
        'auth_generation': 1,
        'phase': 'stable',
        'owner_id': _id,
        'login_instance': _other,
      });
      final key =
          'ownership_upload:${sha256.convert(utf8.encode('$database|$_id'))}';
      final control = {
        'state': 'allowed',
        'reason': null,
        'inquiry_id': null,
        'revision': '0',
        'blocked_at': null,
      };
      final snapshot = {'revision': '0', 'exclusions': [], 'reuploads': []};
      final stamp = {'at_ms': 1, 'control': '0'};
      await store.setMeta(key, jsonEncode(control));
      await store.setMeta('$key:snapshot', jsonEncode(snapshot));
      await expectOffer(SharedUploadObligations.unknown);
      await store.setMeta('$key:snapshot_meta', jsonEncode(stamp));
      await expectOffer(SharedUploadObligations.idle);
      await store.setMeta(
        '$key:snapshot_meta',
        jsonEncode({...stamp, 'control': '1'}),
      );
      await expectOffer(SharedUploadObligations.unknown);
      await store.setMeta('$key:snapshot_meta', jsonEncode(stamp));
      await store.db.update('auth_authority', {'owner_id': _other});
      await expectOffer(SharedUploadObligations.unknown);
      await store.db.update('auth_authority', {
        'owner_id': _id,
        'db_incarnation': _other,
      });
      await expectOffer(SharedUploadObligations.unknown);
      await store.db.update('auth_authority', {'db_incarnation': database});
      await store.setMeta(
        key,
        jsonEncode({
          ...control,
          'state': 'blocked',
          'reason': 'ownership_conflict',
          'inquiry_id': 'OB1-${'A' * 26}',
          'blocked_at': _at,
          'revision': '1',
        }),
      );
      await expectOffer(SharedUploadObligations.unknown);
    },
  );
}
