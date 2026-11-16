// The F6 port implementation the legacy adoption gateway reads (D265). The outcome is the one main's
// TransferIntakeRunner produced before any shared consumer; a runner failure (e.g. the community fence could
// not be released) is refused before the adapter is asked anything (Sonnet P3-1).
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/creation_activation.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption.dart';
import 'package:safetyreport/services/runner_legacy_transfer_evidence.dart';
import 'package:safetyreport/services/transfer_intake.dart';
import 'package:safetyreport/services/transfer_family.g.dart';
import 'package:safetyreport/services/transfer_intake_runner.dart';

TransferEvidence _neverTransferred() => TransferEvidence(
  sharedFiles: {for (final f in transferSharedFiles) f: TransferRead.absent},
  sharedPrefsKeys: TransferRead.absent,
  nativeControlFamily: TransferRead.absent,
  ownerCreationRecord: TransferRead.absent,
  attestationSequence: TransferRead.absent,
  nativeWorkState: TransferRead.absent,
  ledger: TransferLedger.neverBound,
  cRowMismatch: TransferRead.absent,
  personalAccountChange: TransferRead.absent,
  quarantine: TransferQuarantineState.none,
  quarantineId: null,
  quarantinePhase: null,
  sharedDbIncarnation: const TransferIncarnation(
    TransferRead.absent,
    null,
    'noSharedDb',
  ),
);

void main() {
  test(
    'a runner failure is a typed refusal before the adapter, never "not transferred"',
    () async {
      final source = RunnerLegacyTransferEvidence(
        TransferIntakeOutcome(
          const NotTransferred('no shared content'),
          // The decision and its evidence are complete; only the intake's own step failed.
          evidence: _neverTransferred(),
          failure: StateError('fence_release_failed'),
        ),
      );
      await expectLater(
        source.read('/any/community.db'),
        throwsA(
          isA<CreationActivationRefused>().having(
            (e) => e.reason,
            'reason',
            'legacy_transfer_intake_failed',
          ),
        ),
      );
    },
  );

  test(
    'a finished intake passes the runner decision through (device-wide; logicalStore unused)',
    () async {
      // The evidence the runner decided from: no shared content, no quarantine, never-bound ledger.
      final source = RunnerLegacyTransferEvidence(
        TransferIntakeOutcome(
          const NotTransferred('no shared content'),
          evidence: _neverTransferred(),
        ),
      );
      final a = await source.read('/one/community.db');
      final b = await source.read('/other/community.db');
      expect(a.judgment, LegacyTransferJudgment.notTransferred);
      expect(
        b.judgment,
        a.judgment,
        reason: 'F6 evidence is per device, not per logical store',
      );
    },
  );
}
