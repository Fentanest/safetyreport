// F6 implementation of the legacy adoption gateway's LegacyTransferEvidenceSource (D265, CREATION-SCOPE §5/§6).
import '../community/campaign/control/creation_activation.dart';
import '../community/campaign/control/legacy_adoption.dart';
import '../community/campaign/control/legacy_adoption_gateway.dart';
import 'legacy_transfer_evidence.dart';
import 'transfer_intake_runner.dart';

/// The transfer judgment main's [TransferIntakeRunner] made before any shared consumer, as the legacy adoption
/// input. The F6 evidence is per DEVICE (the shared family that a device transfer moves), not per logical store:
/// [read] ignores its `logicalStore` argument and answers the same for every store of this device.
///
/// A runner that did not finish (its [TransferIntakeOutcome.failure], e.g. the community fence could not be
/// released) is refused here, before the adapter is asked anything: an unfinished intake is never read as
/// "not transferred".
final class RunnerLegacyTransferEvidence implements LegacyTransferEvidenceSource {
  const RunnerLegacyTransferEvidence(this._outcome);
  final TransferIntakeOutcome _outcome;

  @override
  Future<LegacyTransferEvidence> read(String logicalStore) async {
    if (_outcome.failure != null) {
      throw const CreationActivationRefused('legacy_transfer_intake_failed');
    }
    return legacyTransferEvidenceFromF6(
      decision: _outcome.decision,
      evidence: _outcome.evidence,
      manifestIncarnations: _outcome.manifestIncarnations,
      manifestFailure: _outcome.manifestFailure,
    );
  }
}
