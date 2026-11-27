// D221 (RECOVERY-PLAN v2 §1.2, §1.3, §7.5): the args_recoverControl bodies of a verified control-only cold
// recovery. Native (Kotlin K1) issued the recovery/check/challenge/candidate/consumer IDs in its observe reply;
// the Dart private source (`ControlRecoverySource`) read the original independent records and decided the
// RecoveryProgram from the values it actually read. This file only builds the exact contract bodies
// (README "D221 original-source cold recovery", RECOVERY-QA Q1 "verified_control_only: kind"). It grants
// nothing, decides nothing and never invents an ID: every binding value is passed through exactly as native
// gave it, and a reply that is not waiting for the step is a caller error that is never sent.
import 'control_recovery_types.dart';
import 'control_v2_codec.dart';

/// One source notice of a control-only recovery and the native plan phase it answers.
enum ControlRecoveryStep {
  sourceVerified('sourceVerified', ControlRecoveryPhase.awaitingSource),
  pendingResolved('pendingResolved', ControlRecoveryPhase.awaitingPending);

  const ControlRecoveryStep(this.action, this.awaiting);
  final String action;
  final ControlRecoveryPhase awaiting;
}

/// The private source's verified description of the ORIGINAL obligation it read, plus the revision of that
/// one validation run. It is not an approval: native still checks binding, continuity↔program, archive and
/// candidate (RECOVERY-PLAN §1.2-4/6). Only `ControlRecoverySource` constructs it, after its reads succeeded
/// (a source test pins the single construction site); a public map cannot become a proof because
/// [RecoveryProgram] decodes only through the contract schema.
final class ControlRecoverySourceProof {
  ControlRecoverySourceProof.verified({
    required this.program,
    required String sourceRevision,
  }) : sourceRevision = _uuid(sourceRevision);

  final RecoveryProgram program;

  /// One UUID per validation run (README: "sourceRevision(UUID)"). A new process validates again and sends a
  /// new revision; the same notice replays the same value.
  final String sourceRevision;

  static String _uuid(String value) {
    ControlV2Contract.instance.validate('uuid', value);
    return value;
  }

  @override
  String toString() => 'ControlRecoverySourceProof(${program.kind.name})';
}

String _required(ControlRecoveryReply latest, String? value, String name) =>
    value ?? (throw ArgumentError.value(latest, 'latest', 'no $name'));

void _requireControlOnly(ControlRecoveryReply latest) {
  if (latest.origin != ControlRecoveryOrigin.verifiedControlOnly) {
    throw ArgumentError.value(
      latest,
      'latest',
      'not a verified control-only recovery',
    );
  }
}

/// The args_recoverControl body for [step], answering [latest] — the newest native reply of this recovery
/// (observe for sourceVerified, the sourceVerified reply for pendingResolved).
Map<String, Object?> controlRecoveryArgs({
  required ControlRecoveryStep step,
  required ControlRecoveryReply latest,
  required ControlRecoverySourceProof proof,
}) {
  _requireControlOnly(latest);
  if (latest.state != ControlRecoveryState.recovering ||
      latest.phase != step.awaiting) {
    throw ArgumentError.value(
      latest,
      'latest',
      'native is not waiting for ${step.action}',
    );
  }
  final args = <String, Object?>{
    'protocol': 2,
    'sessionId': latest.sessionId,
    'recoveryId': _required(latest, latest.recoveryId, 'recoveryId'),
    'challenge': _required(latest, latest.challenge, 'challenge'),
    'action': step.action,
    'candidateEpoch': _required(
      latest,
      latest.candidateEpoch,
      'candidateEpoch',
    ),
    'sourceCheckId': _required(latest, latest.sourceCheckId, 'sourceCheckId'),
    'sourceRevision': proof.sourceRevision,
    'program': proof.program.toWire(),
    'sourceEvidence': {'kind': ControlRecoveryOrigin.verifiedControlOnly.wire},
  };
  ControlV2Contract.instance.validate('args_recoverControl', args);
  return args;
}

/// The args_recoverControl inspectSequence body: a read-only native read of the EXISTING checked sequence and
/// key identity for [scopeHash] (v3Hash(session_id)), bound to [latest]'s session/recovery/challenge. It never
/// increments a counter or creates a key (README; Sol §6).
Map<String, Object?> controlRecoveryInspectSequenceArgs({
  required ControlRecoveryReply latest,
  required String scopeHash,
}) {
  _requireControlOnly(latest);
  if (latest.state != ControlRecoveryState.recovering) {
    throw ArgumentError.value(latest, 'latest', 'native is not recovering');
  }
  final args = <String, Object?>{
    'protocol': 2,
    'sessionId': latest.sessionId,
    'recoveryId': _required(latest, latest.recoveryId, 'recoveryId'),
    'challenge': _required(latest, latest.challenge, 'challenge'),
    'action': 'inspectSequence',
    'scopeHash': scopeHash,
  };
  ControlV2Contract.instance.validate('args_recoverControl', args);
  return args;
}
