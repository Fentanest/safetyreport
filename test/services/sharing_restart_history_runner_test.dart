import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/sharing_restart_request.dart';
import 'package:safetyreport/services/shared_history_upload_obligations.dart';
import 'package:safetyreport/services/transfer_family.g.dart';
import 'package:safetyreport/services/transfer_intake.dart';
import 'package:safetyreport/services/transfer_intake_runner.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _channel = MethodChannel('com.fentanest.app_file_storage/files');
const _id = '0f8fad5b-d9cb-469f-a165-70867728950e';
const _ref = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SharingRestartRequestStore requests;
  late List<String> calls;
  late String sourceRef;
  late SharedUploadObligations activity;
  String? manifest;

  Map<String, Object?> evidence() => {
    'version': 3,
    'sharedFiles': {
      for (final file in transferSharedFiles)
        file: {'state': 'absent', 'bytes': null},
    },
    'decisive': {
      'nativeControlFamily': 'absent',
      'ownerCreationRecord': 'absent',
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
    'quarantine': {
      'state': manifest == null
          ? 'none'
          : manifest == 'complete'
          ? 'complete'
          : 'inProgress',
      'id': manifest == null ? null : _id,
      'phase': manifest == 'moving' || manifest == 'keysRecorded'
          ? manifest
          : null,
    },
    'userRestart': {
      'state': manifest == null
          ? 'none'
          : manifest == 'complete'
          ? 'complete'
          : 'inProgress',
      'id': manifest == null ? null : _id,
    },
    'communityRows': {
      'state': 'absent',
      'authorityTable': null,
      'authority': null,
      'deletionPending': null,
      'creationReceipt': null,
    },
  };

  setUp(() async {
    final root = await Directory.systemTemp.createTemp('cold-history');
    addTearDown(() => root.delete(recursive: true));
    requests = SharingRestartRequestStore(noBackupRoot: root.path);
    manifest = null;
    sourceRef = _ref;
    calls = [];
    activity = SharedUploadObligations.idle;
    SharedPreferences.setMockInitialValues({
      'report_sort': 'date',
      'sharing_selected_v1': true,
    });
    FlutterSecureStorage.setMockInitialValues({
      'personal_credential': 'fixture',
    });
    await requests.write(
      SharingRestartRecord.requestedSharedHistory(
        restartId: _id,
        sourceRef: _ref,
        requestedAtSec: 1,
      ),
    );
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
    messenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add(call.method);
      switch (call.method) {
        case 'transferEvidence':
          return evidence();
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
            'sourceRef': sourceRef,
            'captureId': _id,
            'snapshotPath': null,
            'captureRetryPath': null,
          };
        case 'transferRestartBeginHistory':
          manifest = 'moving';
          return 'started';
        case 'transferRestartResumeHistory':
          return manifest;
        case 'transferQuarantineRecordKeys':
          manifest = 'keysRecorded';
        case 'transferQuarantineComplete':
          manifest = 'complete';
        case 'transferRestartUpdateHistory':
          final args = call.arguments as Map;
          await requests.write(
            SharingRestartRecord.fromWire(
              jsonDecode(args['request'] as String),
            ),
          );
      }
      return null;
    });
  });

  Future<TransferIntakeOutcome> start() => TransferIntakeRunner(
    android: true,
    restartRequests: requests,
    readPersonalChange: () async => TransferRead.absent,
    readSharedUpload: (_) async => activity,
    sharedHistoryWriterFence: <T>(Future<T> Function() body) => body(),
  ).run();

  Future<SharingRestartRecord> current() async =>
      (await requests.read() as RestartRequestPresent).record;

  test(
    'v2 cold start fences, claims, rechecks, commits and applies once',
    () async {
      final result = await start();
      expect(result.restart, isA<RestartStepApplied>());
      expect(
        calls,
        containsAllInOrder([
          'transferFenceCommunity',
          'transferRestartClaim',
          'transferRestartInspectHistory',
          'transferRestartBeginHistory',
          'transferQuarantineMove',
          'transferQuarantineRecordKeys',
          'transferQuarantineComplete',
          'transferRestartUpdateHistory',
          'transferReleaseCommunityFence',
        ]),
      );
      expect(calls, isNot(contains('transferRestartBegin')));
      expect((await current()).state, SharingRestartRequestState.applied);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('report_sort'), 'date');
      expect(prefs.getBool('sharing_selected_v1'), isNull);
      calls.clear();
      expect((await start()).restart, isA<RestartStepNone>());
      expect(calls, isNot(contains('transferQuarantineMove')));
    },
  );

  for (final (name, ref, load, outcome) in [
    (
      'changed source',
      'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
      SharedUploadObligations.idle,
      'shared_history_source_changed',
    ),
    (
      'outstanding upload',
      _ref,
      SharedUploadObligations.outstanding,
      'shared_upload_outstanding',
    ),
  ]) {
    test('$name leaves every source in place', () async {
      sourceRef = ref;
      activity = load;
      expect((await start()).restart, isA<RestartStepNotApplied>());
      expect((await current()).outcome, outcome);
      expect(calls, isNot(contains('transferQuarantineMove')));
    });
  }

  test('unknown obligations retry with the same requested id', () async {
    activity = SharedUploadObligations.unknown;
    final outcome = await start();
    expect(outcome.restart, isA<RestartStepFailed>());
    expect((await current()).failedStarts, 1);
    expect((await current()).restartId, _id);
    expect(calls, isNot(contains('transferQuarantineMove')));
  });

  test(
    'the existing v2 manifest resumes even after the original moved',
    () async {
      manifest = 'keysRecorded';
      activity = SharedUploadObligations.unknown;
      expect((await start()).restart, isA<RestartStepApplied>());
      expect(calls, isNot(contains('transferRestartInspectHistory')));
      expect(calls, isNot(contains('transferQuarantineMove')));
      expect(calls, contains('transferQuarantineComplete'));
    },
  );
}
