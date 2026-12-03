import 'dart:convert';
import 'dart:io';

import 'package:app_file_storage/app_file_storage.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/capture/server_completed.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/sharing_restart_service.dart';
import 'package:safetyreport/community/sharing_restart_state.dart';
import 'package:safetyreport/services/runner_legacy_transfer_evidence.dart';
import 'package:safetyreport/services/sharing_restart_judge.dart';
import 'package:safetyreport/services/sharing_restart_native.dart';
import 'package:safetyreport/services/sharing_restart_request.dart';
import 'package:safetyreport/services/transfer_family.g.dart';
import 'package:safetyreport/services/transfer_intake.dart';
import 'package:safetyreport/services/transfer_intake_runner.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _id = '0f8fad5b-d9cb-469f-a165-70867728950e';
const _secure = FlutterSecureStorage();

final class _Original implements SharingRestartNative {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  @override
  Future<void> claim() async {}

  @override
  Future<NativeRestartEligibility> eligibility() async =>
      const NativeEligibilityNotEligible(
        SharingRestartRefusal.controlFamilyLost,
      );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  late CommunityStore store;
  late SharingRestartRequestStore requests;
  late SharingRestartService service;
  late List<String> calls;
  late String? manifest;
  late bool badOwner;
  final ref = 'a' * 64;
  final dataset = 'b' * 64;

  Map<String, Object?> wire() => {
    'version': TransferEvidence.wireVersion,
    'sharedFiles': {
      for (final file in transferSharedFiles)
        file: {'state': 'absent', 'bytes': null},
    },
    'decisive': {
      'nativeControlFamily': 'absent',
      'ownerCreationRecord': badOwner ? 'unreadable' : 'absent',
      'attestationSequence': 'present',
      'nativeWorkState': 'absent',
    },
    'ledger': 'neverBound',
    'creationReceipt': {'state': 'absent', 'rows': null},
    'sharedDbIncarnation': {
      'state': 'absent',
      'value': null,
      'reason': 'noSharedDb',
    },
    'quarantine': {'state': 'none', 'id': null, 'phase': null},
    'userRestart': {'state': 'none', 'id': null},
    'communityRows': {
      'state': 'absent',
      'authorityTable': null,
      'authority': null,
      'deletionPending': null,
      'creationReceipt': null,
    },
  };

  Future<TransferIntakeOutcome> start() => TransferIntakeRunner(
    android: true,
    secure: _secure,
    restartRequests: requests,
    readPersonalChange: () async => TransferRead.absent,
    sharedHistoryWriterFence: <T>(Future<T> Function() body) => body(),
  ).run();

  setUp(() async {
    final root = await Directory.systemTemp.createTemp('restart-boundaries');
    final copy = Directory('${root.path}/sharing-restart-reads/$_id')
      ..createSync(recursive: true);
    store = await CommunityStore.open(
      path: '${copy.path}/community.db',
      scopeRoot: '${root.path}/scope',
      factory: databaseFactoryFfi,
    );
    requests = SharingRestartRequestStore(noBackupRoot: root.path);
    calls = [];
    manifest = null;
    badOwner = false;
    MainProcessTransferEvidence.resetForTest();
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({
      'personal_credential': 'fixture',
    });
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(DatabaseStorage.channel, (call) async {
      calls.add(call.method);
      switch (call.method) {
        case 'transferEvidence':
          return wire();
        case 'transferRestartInspectHistory':
          return {
            'original': {
              'verdict': 'not_eligible',
              'reason': 'control_family_lost',
              'planPhase': null,
              'planBound': null,
            },
            'status': 'absent_family',
            'kind': 'no_plan',
            'sourceRef': ref,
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
          manifest = 'moving';
          return 'started';
        case 'transferRestartResumeHistory':
          return manifest;
        case 'transferQuarantineRecordKeys':
          manifest = 'keysRecorded';
        case 'transferQuarantineComplete':
          manifest = 'complete';
      }
      return null;
    });
    addTearDown(() async {
      messenger.setMockMethodCallHandler(DatabaseStorage.channel, null);
      MainProcessTransferEvidence.resetForTest();
      await store.db.close();
      await root.delete(recursive: true);
    });
    service = SharingRestartService(
      native: _Original(),
      requests: requests,
      android: true,
      unlinkProbe: () async => throw StateError('setup may not apply unlink'),
      newId: () => _id,
      readFacts: () async => const SharingRestartFacts(
        android: true,
        transferBlock: null,
        personalChange: TransferRead.absent,
        communityFile: TransferRead.absent,
        dbIncarnation: RestartFactValue.absent(),
        authorityDbUuid: RestartFactValue.absent(),
        deletionPending: TransferRead.absent,
        officialScopePending: TransferRead.absent,
        unlink: RestartUnlinkCheck.notChecked,
      ),
    );
    addTearDown(service.state.dispose);
    final initialized = await start();
    expect(initialized.decision, isA<NotTransferred>());
    MainProcessTransferEvidence.record(initialized);
  });

  Future<void> confirm() async {
    final offer = await service.evaluateForSharingSetup();
    expect(offer, isNotNull);
    await service.confirmSharedHistory(offer!, current: () => true);
    expect(
      (await requests.read() as RestartRequestPresent).record.restartId,
      _id,
    );
  }

  test(
    'a device with a completed production manifest can confirm and apply',
    () async {
      expect(
        await refreshServerCompleted(
          datasetKey: dataset,
          writerEpoch: 1,
          store: store,
          fetchPage: (_, _) async => ManifestPage(
            keys: ['c' * 24],
            manifestToken: 'fixture',
            total: 1,
            datasetKey: dataset,
            writerEpoch: 1,
          ),
        ),
        isTrue,
      );
      await confirm();
      expect((await start()).restart, isA<RestartStepApplied>());
      expect(manifest, 'complete');
    },
  );

  for (final changed in [
    'pending diagnostic prefs',
    'unreadable owner',
    'malformed manifest',
    'pending unlink',
  ]) {
    test('$changed appearing after consent creates no manifest', () async {
      await confirm();
      switch (changed) {
        case 'pending diagnostic prefs':
          final prefs = await SharedPreferences.getInstance();
          await prefs.setString(
            'diagnostics_health_pending:$_id',
            jsonEncode({
              'contract_version': 1,
              'kind': 'health',
              'owner_user_id': _id,
              'report_id': _id,
              'observed_at_client': '2026-12-02T00:00:00.000Z',
            }),
          );
        case 'unreadable owner':
          badOwner = true;
        case 'malformed manifest':
          await store.setMeta('manifest_scope', '$dataset:broken');
        case 'pending unlink':
          await _secure.write(
            key: 'community_kakao_unlink_probe_v1',
            value: jsonEncode({'v': 1, 'user_id': _id, 'stage': 'confirmed'}),
          );
      }
      final secureBefore = await _secure.readAll();
      final prefs = await SharedPreferences.getInstance();
      final prefsBefore = {
        for (final key in prefs.getKeys()) key: prefs.get(key),
      };
      calls.clear();
      expect(
        (await start()).restart,
        anyOf(isA<RestartStepFailed>(), isA<RestartStepNotApplied>()),
      );
      expect(manifest, isNull);
      expect(calls, isNot(contains('transferRestartBeginHistory')));
      expect(calls, isNot(contains('transferQuarantineMove')));
      expect(await _secure.readAll(), secureBefore);
      await prefs.reload();
      expect({
        for (final key in prefs.getKeys()) key: prefs.get(key),
      }, prefsBefore);
    });
  }

  test('an incomplete F6 read cannot qualify despite NotTransferred', () async {
    badOwner = true;
    final startup = await start();
    expect(startup.decision, isA<NotTransferred>());
    MainProcessTransferEvidence.record(startup);
    expect(await service.evaluateForSharingSetup(), isNull);
    expect(await requests.read(), isA<RestartRequestAbsent>());
    expect(calls, isNot(contains('transferRestartInspectHistory')));
    expect(calls, isNot(contains('transferRestartConfirmHistory')));
    expect(manifest, isNull);
  });
}
