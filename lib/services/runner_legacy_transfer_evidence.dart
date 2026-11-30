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
final class RunnerLegacyTransferEvidence
    implements LegacyTransferEvidenceSource {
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

/// The F6 outcome of THIS process's foreground app start: main records it right after [TransferIntakeRunner] and
/// before any shared consumer. A process that never ran F6 (a background isolate) or has not recorded it yet
/// refuses with `legacy_transfer_intake_unavailable`: the adoption judgment never runs without F6's own reading,
/// and the store is adopted by the foreground app start.
final class MainProcessTransferEvidence
    implements LegacyTransferEvidenceSource {
  const MainProcessTransferEvidence();

  static TransferIntakeOutcome? _outcome;

  /// The foreground records its original outcome, or the result of rereading
  /// an incomplete read-only snapshot before sharing consumers are assembled.
  static void record(TransferIntakeOutcome outcome) => _outcome = outcome;

  /// The recorded outcome of this process's start (null until main recorded it). D274: the restart step result
  /// is read from here by the screen ([SharingRestartService.loadStartup]); main.dart is not changed for it.
  static TransferIntakeOutcome? get outcome => _outcome;

  /// Test isolation only.
  static void resetForTest() => _outcome = null;

  @override
  Future<LegacyTransferEvidence> read(String logicalStore) {
    final outcome = _outcome;
    if (outcome == null) {
      throw const CreationActivationRefused(
        'legacy_transfer_intake_unavailable',
      );
    }
    return RunnerLegacyTransferEvidence(outcome).read(logicalStore);
  }
}
