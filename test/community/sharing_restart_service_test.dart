// D274 R2: the live-process offer/confirm service (design v4.5 §1.3·§2.1·§2.7) and the startup state mapping (§2.4).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/sharing_restart_service.dart';
import 'package:safetyreport/community/sharing_restart_state.dart';
import 'package:safetyreport/services/sharing_restart_judge.dart';
import 'package:safetyreport/services/sharing_restart_native.dart';
import 'package:safetyreport/services/sharing_restart_request.dart';
import 'package:safetyreport/services/transfer_intake.dart' show TransferRead;
import 'package:safetyreport/services/transfer_intake_runner.dart';

const _d = '0f8fad5b-d9cb-469f-a165-70867728950e';
const _id = '9b2f7a3e-1c4d-4e8f-a1b2-c3d4e5f60718';

class _Native implements SharingRestartNative {
  _Native(this.reply);
  NativeRestartEligibility reply;
  final calls = <String>[];
  @override
  Future<NativeRestartEligibility> eligibility() async {
    calls.add('eligibility');
    return reply;
  }

  @override
  Future<void> claim() async => calls.add('claim');
  @override
  Future<void> begin({
    required String id,
    required String communityKey,
    required List<String> sharedFiles,
  }) async => calls.add('begin');
  @override
  Future<void> sweepTemporaryCopies() async => calls.add('sweep');
}

SharingRestartFacts _facts({
  TransferRead deletion = TransferRead.absent,
  RestartUnlinkCheck unlink = RestartUnlinkCheck.linked,
}) => SharingRestartFacts(
  android: true,
  transferBlock: null,
  personalChange: TransferRead.absent,
  communityFile: TransferRead.present,
  dbIncarnation: const RestartFactValue.present(_d),
  authorityDbUuid: const RestartFactValue.present(_d),
  deletionPending: deletion,
  officialScopePending: TransferRead.absent,
  unlink: unlink,
);

void main() {
  late Directory root;
  late SharingRestartRequestStore store;
  setUp(() {
    root = Directory.systemTemp.createTempSync('restart_service');
    store = SharingRestartRequestStore(noBackupRoot: root.path);
  });
  tearDown(() {
    if (root.existsSync()) root.deleteSync(recursive: true);
  });

  SharingRestartService service(
    _Native native, {
    SharingRestartFacts Function()? facts,
    RestartUnlinkProbe? unlink,
    SharingRestartRequestStore? requests,
  }) => SharingRestartService(
    native: native,
    requests: requests ?? store,
    readFacts: () async => (facts ?? _facts)(),
    unlinkProbe: unlink,
    newId: () => _id,
    nowSec: () => 7,
    android: true,
  );

  test(
    'offer, then confirm writes only the requested record (nothing moved)',
    () async {
      final native = _Native(
        const NativeEligibilityTarget(
          SharingRestartVerdict.controlRowUnreadable,
        ),
      );
      final s = service(native);
      await s.evaluate();
      expect(s.state.value, isA<CommunityRestartOffered>());
      await s.confirm();
      expect(s.state.value, isA<CommunityRestartPendingRelaunch>());
      final r = (await store.read() as RestartRequestPresent).record;
      expect(r.state, SharingRestartRequestState.requested);
      expect(r.eligibility, SharingRestartVerdict.controlRowUnreadable);
      expect(r.restartId, _id);
      expect(r.requestedAtSec, 7);
      // Same process: no claim, no begin (case 51).
      expect(native.calls, ['eligibility']);
      // A later evaluation in the same process keeps the relaunch notice.
      await s.evaluate();
      expect(s.state.value, isA<CommunityRestartPendingRelaunch>());
    },
  );

  test(
    'a write failure is not a confirmation: approved text D state, nothing written',
    () async {
      // A read-only no-backup root: the record reads absent, but its directory cannot be created.
      final readOnly = Directory('${root.path}/ro')..createSync();
      Process.runSync('chmod', ['555', readOnly.path]);
      addTearDown(() => Process.runSync('chmod', ['755', readOnly.path]));
      final s = service(
        _Native(
          const NativeEligibilityTarget(SharingRestartVerdict.unboundDamage),
        ),
        requests: SharingRestartRequestStore(noBackupRoot: readOnly.path),
      );
      await s.evaluate();
      expect(s.state.value, isA<CommunityRestartOffered>());
      await s.confirm();
      expect(s.state.value, isA<CommunityRestartConfirmFailed>());
      expect(
        Directory('${readOnly.path}/sharing-restart').existsSync(),
        isFalse,
      );
    },
  );

  test('cancel = no confirm call: no record', () async {
    final s = service(
      _Native(
        const NativeEligibilityTarget(SharingRestartVerdict.unboundDamage),
      ),
    );
    await s.evaluate();
    expect(await store.read(), isA<RestartRequestAbsent>());
  });

  test(
    'deletion pending → deletion-first state; cleared later → offered (D309)',
    () async {
      var deletion = TransferRead.present;
      final s = service(
        _Native(
          const NativeEligibilityTarget(
            SharingRestartVerdict.damagedAfterRecovery,
          ),
        ),
        facts: () => _facts(deletion: deletion),
      );
      await s.evaluate();
      expect(s.state.value, isA<CommunityRestartDeletionFirst>());
      await s.confirm(); // nothing offered: no record
      expect(await store.read(), isA<RestartRequestAbsent>());
      deletion = TransferRead.absent;
      await s.evaluate();
      expect(s.state.value, isA<CommunityRestartOffered>());
    },
  );

  test(
    'unlink unknown is checked once more before offering (총괄 결정 2)',
    () async {
      var probes = 0;
      final s = service(
        _Native(
          const NativeEligibilityTarget(SharingRestartVerdict.unboundDamage),
        ),
        facts: () => _facts(unlink: RestartUnlinkCheck.unknown),
        unlink: () async {
          probes++;
          return RestartUnlinkCheck.unlinked;
        },
      );
      await s.evaluate();
      expect(probes, 1);
      // The second check found the unlink: D290 handling first, no offer.
      expect(s.state.value, isNull);
    },
  );

  test('not eligible or unknown: nothing drawn', () async {
    for (final reply in [
      const NativeEligibilityNotEligible(SharingRestartRefusal.healthy),
      const NativeEligibilityUnreadable(SharingRestartRefusal.probeIoFailed),
    ]) {
      final s = service(_Native(reply));
      await s.evaluate();
      expect(s.state.value, isNull);
    }
  });

  test(
    'an unreadable record in the live process shows the stop text, never an offer',
    () async {
      File('${root.path}/sharing-restart/request.json')
        ..createSync(recursive: true)
        ..writeAsStringSync('x');
      final native = _Native(
        const NativeEligibilityTarget(SharingRestartVerdict.unboundDamage),
      );
      final s = service(native);
      await s.evaluate();
      expect(s.state.value, isA<CommunityRestartRequestUnreadable>());
      expect(native.calls, isEmpty);
    },
  );

  test('startup step → screen state (§2.4 보탬 ①·②)', () {
    expect(
      SharingRestartService.startupState(const RestartStepApplied()),
      isNull,
    );
    expect(
      SharingRestartService.startupState(const RestartStepNotApplied(null)),
      isNull,
    );
    expect(
      SharingRestartService.startupState(
        const RestartStepNotApplied(SharingRestartRefusal.deletionPending),
      ),
      isA<CommunityRestartNotApplied>(),
    );
    expect(
      SharingRestartService.startupState(
        const RestartStepFailed(
          SharingRestartStepFailure(
            SharingRestartStepFailure.requestUnreadable,
          ),
        ),
      ),
      isA<CommunityRestartRequestUnreadable>(),
    );
    // R2 수리 1회차: only the first failure keeps the "reopen" promise; from the second on (or when the count could
    // not be recorded) the approved "확인하지 못해" text.
    const refused = SharingRestartStepFailure(
      SharingRestartStepFailure.claimRefused,
    );
    expect(
      SharingRestartService.startupState(
        const RestartStepFailed(refused, failedStarts: 1),
      ),
      isA<CommunityRestartPendingRelaunch>(),
    );
    for (final step in const [
      RestartStepFailed(refused, failedStarts: 2),
      RestartStepFailed(refused, failedStarts: 5),
      RestartStepFailed(refused),
    ]) {
      expect(
        SharingRestartService.startupState(step),
        isA<CommunityRestartRepeatedFailure>(),
      );
    }
  });

  test(
    'confirm pressed twice while writing writes one record (R2 수리 1회차)',
    () async {
      var ids = 0;
      final s = SharingRestartService(
        native: _Native(
          const NativeEligibilityTarget(SharingRestartVerdict.unboundDamage),
        ),
        requests: store,
        readFacts: () async => _facts(),
        newId: () {
          ids++;
          return _id;
        },
        nowSec: () => 7,
        android: true,
      );
      await s.evaluate();
      await Future.wait([s.confirm(), s.confirm()]);
      expect(ids, 1);
      await s.confirm(); // already confirmed: nothing more written
      expect(ids, 1);
      expect(s.state.value, isA<CommunityRestartPendingRelaunch>());
    },
  );
}
