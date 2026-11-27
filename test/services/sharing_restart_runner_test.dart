// D274 R2: the restart step inside TransferIntakeRunner (design v4.5 §2.3·§2.4, F-1). Native/OWNER calls go through
// a fake port (I0-2/I0-4 names) until O2·R1 land; the transfer channel is the existing mock.
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/sharing_restart_state.dart';
import 'package:safetyreport/services/sharing_restart_native.dart';
import 'package:safetyreport/services/sharing_restart_request.dart';
import 'package:safetyreport/services/transfer_family.g.dart';
import 'package:safetyreport/services/transfer_intake.dart';
import 'package:safetyreport/services/transfer_intake_runner.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _channel = MethodChannel('com.fentanest.app_file_storage/files');
const _restartId = '9b2f7a3e-1c4d-4e8f-a1b2-c3d4e5f60718';
const _d = '0f8fad5b-d9cb-469f-a165-70867728950e';

Map<String, Object?> _evidence({
  Map<String, Object?> userRestart = const {'state': 'none', 'id': null},
  Map<String, Object?> quarantine = const {
    'state': 'none',
    'id': null,
    'phase': null,
  },
  List<Object?> deletion = const [],
}) => {
  'version': 3,
  'sharedFiles': {
    for (final f in transferSharedFiles)
      f: f == 'databases/community.db'
          ? {'state': 'present', 'bytes': 10}
          : {'state': 'absent', 'bytes': null},
  },
  // Same phone: the decisive stores are present (T2 → NotTransferred).
  'decisive': {
    'nativeControlFamily': 'present',
    'ownerCreationRecord': 'present',
    'attestationSequence': 'present',
    'nativeWorkState': 'present',
  },
  'ledger': 'bound',
  'creationReceipt': {'state': 'present', 'rows': <Object?>[]},
    'quarantine': quarantine,
  'sharedDbIncarnation': {'state': 'present', 'value': _d, 'reason': 'read'},
  'userRestart': userRestart,
  'communityRows': {
    'state': 'present',
    'authorityTable': false,
    'authority': <Object?>[],
    'deletionPending': deletion,
    'creationReceipt': <Object?>[],
  },
};

class _FakeNative implements SharingRestartNative {
  _FakeNative(this.calls, {this.verdict, this.refuseClaim = false});
  final List<String> calls;
  NativeRestartEligibility? verdict;
  bool refuseClaim;

  @override
  Future<void> claim() async {
    calls.add('claim');
    if (refuseClaim) throw const RestartClaimRefused('control_already_open');
  }

  @override
  Future<NativeRestartEligibility> eligibility() async {
    calls.add('eligibility');
    return verdict ??
        const NativeEligibilityTarget(
          SharingRestartVerdict.damagedAfterRecovery,
        );
  }

  @override
  Future<void> begin({
    required String id,
    required String communityKey,
    required List<String> sharedFiles,
  }) async {
    calls.add('begin:$id:$communityKey');
  }

  @override
  Future<void> sweepTemporaryCopies() async => calls.add('sweep');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late List<String> calls;
  late Object? Function(String) answer;
  late Directory root;
  late SharingRestartRequestStore store;

  setUp(() {
    calls = [];
    answer = (m) => m == 'transferEvidence' ? _evidence() : null;
    root = Directory.systemTemp.createTempSync('restart_runner');
    store = SharingRestartRequestStore(noBackupRoot: root.path);
    SharedPreferences.setMockInitialValues({
      'community_processing_identity_v1': 'x',
      'report_sort': 'date',
    });
    FlutterSecureStorage.setMockInitialValues({'community_session_v1': 's'});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          calls.add(call.method);
          return answer(call.method);
        });
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
    root.deleteSync(recursive: true);
  });

  Future<void> requested({
    SharingRestartVerdict v = SharingRestartVerdict.damagedAfterRecovery,
  }) => store.write(
    SharingRestartRecord.requested(
      restartId: _restartId,
      eligibility: v,
      requestedAtSec: 1,
    ),
  );

  TransferIntakeRunner runner(
    _FakeNative native, {
    TransferRead personal = TransferRead.absent,
  }) => TransferIntakeRunner(
    android: true,
    restartRequests: store,
    restartNative: native,
    readPersonalChange: () async => personal,
    communityKey: () async => 'k' * 64,
  );

  Future<SharingRestartRecord> record() async =>
      (await store.read() as RestartRequestPresent).record;

  test(
    'no request: no claim, no eligibility, ordinary T2 and fence release',
    () async {
      final out = await runner(_FakeNative(calls)).run();
      expect(out.restart, isA<RestartStepNone>());
      expect(calls, [
        'transferFenceCommunity',
        'transferEvidence',
        'transferReleaseCommunityFence',
      ]);
    },
  );

  test(
    'requested + still a target: claim BEFORE re-judgment (F-1), then one quarantine and applied',
    () async {
      await requested();
      final out = await runner(_FakeNative(calls)).run();
      expect(out.restart, isA<RestartStepApplied>());
      expect(out.communityAllowed, isTrue);
      expect(calls, [
        'transferFenceCommunity',
        'claim',
        'transferEvidence',
        'eligibility',
        'begin:$_restartId:${'k' * 64}',
        'transferQuarantineMove',
        'transferQuarantineRecordKeys',
        'transferQuarantineComplete',
        'transferEvidence',
        'transferReleaseCommunityFence',
      ]);
      // Mutation guard (F-1): the claim must come before the port reads the control family.
      expect(calls.indexOf('claim'), lessThan(calls.indexOf('eligibility')));
      final r = await record();
      expect(r.state, SharingRestartRequestState.applied);
      expect(r.quarantineId, _restartId);
      // Shared keys reset, personal kept (T-c, D245).
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('community_processing_identity_v1'), isNull);
      expect(prefs.getString('report_sort'), 'date');
      expect(
        (await const FlutterSecureStorage().readAll())['community_session_v1'],
        isNull,
      );
    },
  );

  test(
    'healthy now: not applied (now_healthy), nothing moved, shared opens',
    () async {
      await requested(v: SharingRestartVerdict.resetWithoutWorkflow);
      final out = await runner(
        _FakeNative(
          calls,
          verdict: const NativeEligibilityNotEligible(
            SharingRestartRefusal.healthy,
          ),
        ),
      ).run();
      expect((out.restart as RestartStepNotApplied).reason, isNull);
      expect(out.communityAllowed, isTrue);
      expect(calls.where((c) => c.startsWith('transferQuarantine')), isEmpty);
      expect(calls.where((c) => c.startsWith('begin')), isEmpty);
      final r = await record();
      expect(r.state, SharingRestartRequestState.notApplied);
      expect(r.outcome, 'now_healthy');
    },
  );

  test(
    'blocking facts at the next start: not applied with the reason, nothing moved',
    () async {
      await requested();
      answer = (m) => m == 'transferEvidence'
          ? _evidence(
              deletion: [
                {
                  'key': 'deletion_pending:a',
                  'value': {'t': 'text', 'v': '{"state":"prepared"}'},
                },
              ],
            )
          : null;
      final out = await runner(_FakeNative(calls)).run();
      expect(
        (out.restart as RestartStepNotApplied).reason,
        SharingRestartRefusal.deletionPending,
      );
      expect(calls.where((c) => c.startsWith('begin')), isEmpty);
      expect((await record()).outcome, 'deletion_pending');

      // Personal account change read from the Dart source (design §8), never the always-unreadable evidence value.
      calls.clear();
      await store.write(
        SharingRestartRecord.requested(
          restartId: _restartId,
          eligibility: SharingRestartVerdict.damagedAfterRecovery,
          requestedAtSec: 2,
        ),
      );
      answer = (m) => m == 'transferEvidence' ? _evidence() : null;
      final unknown = await runner(
        _FakeNative(calls),
        personal: TransferRead.unreadable,
      ).run();
      expect(
        (unknown.restart as RestartStepNotApplied).reason,
        SharingRestartRefusal.personalAccountChange,
      );
    },
  );

  test(
    'unreadable request: fence kept, typed failure, no claim (§2.4 보탬 ①)',
    () async {
      File('${root.path}/sharing-restart/request.json')
        ..createSync(recursive: true)
        ..writeAsStringSync('{');
      final out = await runner(_FakeNative(calls)).run();
      expect(out.communityAllowed, isFalse);
      expect(
        (out.failure as SharingRestartStepFailure).code,
        SharingRestartStepFailure.requestUnreadable,
      );
      expect(calls, ['transferFenceCommunity']);
      // The record is never deleted or rewritten by the app (총괄 결정 5).
      expect(
        File('${root.path}/sharing-restart/request.json').readAsStringSync(),
        '{',
      );
    },
  );

  test(
    'claim refused: nothing judged or moved, record stays requested, fence kept',
    () async {
      await requested();
      final out = await runner(_FakeNative(calls, refuseClaim: true)).run();
      expect(
        (out.failure as SharingRestartStepFailure).code,
        SharingRestartStepFailure.claimRefused,
      );
      expect(calls, ['transferFenceCommunity', 'claim']);
      expect((await record()).state, SharingRestartRequestState.requested);
      // R2 수리 1회차: the record counts the starts that did not finish.
      expect((out.restart as RestartStepFailed).failedStarts, 1);
      expect((await record()).failedStarts, 1);
      calls.clear();
      final again = await runner(_FakeNative(calls, refuseClaim: true)).run();
      expect((again.restart as RestartStepFailed).failedStarts, 2);
      expect((await record()).failedStarts, 2);
    },
  );

  test(
    'a failure count that cannot be written is reported as no count (never swallowed into "first time")',
    () async {
      await requested();
      final dir = Directory('${root.path}/sharing-restart');
      Process.runSync('chmod', ['555', dir.path]);
      addTearDown(() => Process.runSync('chmod', ['755', dir.path]));
      final out = await runner(_FakeNative(calls, refuseClaim: true)).run();
      expect(out.restart, isA<RestartStepFailed>());
      expect((out.restart as RestartStepFailed).failedStarts, isNull);
      expect(out.communityAllowed, isFalse);
    },
  );

  test(
    'an interrupted move of this restart resumes without re-judgment',
    () async {
      await requested();
      answer = (m) => m == 'transferEvidence'
          ? _evidence(
              userRestart: {'state': 'inProgress', 'id': _restartId},
              quarantine: {
                'state': 'inProgress',
                'id': _restartId,
                'phase': 'moving',
              },
            )
          : null;
      var first = true;
      final base = answer;
      answer = (m) {
        // After completion the second evidence read sees the quarantine complete.
        if (m == 'transferQuarantineComplete') first = false;
        if (m == 'transferEvidence' && !first) {
          return _evidence(
            userRestart: {'state': 'complete', 'id': _restartId},
            quarantine: {'state': 'complete', 'id': _restartId, 'phase': null},
          );
        }
        return base(m);
      };
      final out = await runner(_FakeNative(calls)).run();
      expect(out.restart, isA<RestartStepApplied>());
      expect(calls.contains('eligibility'), isFalse);
      expect(calls.where((c) => c.startsWith('begin')), isEmpty);
      expect(calls.sublist(0, 6), [
        'transferFenceCommunity',
        'claim',
        'transferEvidence',
        'transferQuarantineMove',
        'transferQuarantineRecordKeys',
        'transferQuarantineComplete',
      ]);
      expect((await record()).state, SharingRestartRequestState.applied);
    },
  );

  test(
    'complete manifest but record still requested: only marked applied',
    () async {
      await requested();
      answer = (m) => m == 'transferEvidence'
          ? _evidence(
              userRestart: {'state': 'complete', 'id': _restartId},
              quarantine: {
                'state': 'complete',
                'id': _restartId,
                'phase': null,
              },
            )
          : null;
      final out = await runner(_FakeNative(calls)).run();
      expect(out.restart, isA<RestartStepApplied>());
      expect(calls.where((c) => c.startsWith('transferQuarantine')), isEmpty);
      expect((await record()).state, SharingRestartRequestState.applied);
    },
  );

  test(
    'an applied or not-applied record does nothing at later starts',
    () async {
      await store.write(
        SharingRestartRecord.requested(
          restartId: _restartId,
          eligibility: SharingRestartVerdict.unboundDamage,
          requestedAtSec: 1,
        ).applied(),
      );
      final out = await runner(_FakeNative(calls)).run();
      expect(out.restart, isA<RestartStepNone>());
      expect(calls.contains('claim'), isFalse);
    },
  );
}
