// optlink-4.9 CREATION-SCOPE §5 (D228/D244/D246, D265): the native approval of an accepted legacy adoption.
// Native (Kotlin legacy-adoption lane, b47a0763) refuses ordinary use of a never-bound legacy control family
// with BootstrapRequired until recoverControl approves it: sourceVerified(eligible_input) while the plan is
// awaiting_source, then pendingResolved(activated) while it is awaiting_pending. Native checks every value
// (program D == evidence D, the intake record digest, the pinned original audit, plan continuity); this file
// only builds the exact args_recoverControl body. It grants nothing and decides nothing.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../../creation_scope_record.dart';
import '../../v3/canonical.dart';
import 'control_recovery_types.dart';
import 'control_v2_codec.dart';
import 'creation_activation.dart';
import 'legacy_adoption.dart';

/// One approval step. [awaiting] is the native plan phase the step answers; [evidencePhase] is the
/// sourceEvidence phase native requires for it (pendingResolved accepts only `activated`).
enum LegacyRecoveryStep {
  sourceVerified(
    'sourceVerified',
    ControlRecoveryPhase.awaitingSource,
    'eligible_input',
  ),
  pendingResolved(
    'pendingResolved',
    ControlRecoveryPhase.awaitingPending,
    'activated',
  );

  const LegacyRecoveryStep(this.action, this.awaiting, this.evidencePhase);
  final String action;
  final ControlRecoveryPhase awaiting;
  final String evidencePhase;
}

/// The immutable facts of one recorded adoption: OWNER's record slot ids, D, the accepted intakeReadSet
/// ([LegacyAdoptionAccepted.readSet]) and the source revision. The same value is sent for every step of the
/// adoption; native rejects a changed identity with CompletionMismatch.
final class LegacyRecoverySource {
  LegacyRecoverySource({
    required this.legacyIntakeId,
    required this.adoptionOperationId,
    required this.creationScopeId,
    required this.dbUuid,
    required Map<String, Object?> intakeReadSet,
    required this.sourceRevision,
  }) : intakeReadSet = _readSet(intakeReadSet);

  final String legacyIntakeId;
  final String adoptionOperationId;
  final String creationScopeId;
  final String dbUuid;
  final Map<String, Object?> intakeReadSet;
  final String sourceRevision;

  static Map<String, Object?> _readSet(Map<String, Object?> raw) {
    ControlV2Contract.instance.validate('intakeReadSet', raw);
    return controlV2Freeze(raw) as Map<String, Object?>;
  }

  /// SHA256(UTF8(canonicalV3(record))) over the record native recomputes
  /// (ControlRecoveryEvidence.checkIntakeRecord): bound to this recovery and candidate.
  String intakeRecordSha256({
    required String recoveryId,
    required String candidateEpoch,
  }) => sha256
      .convert(
        utf8.encode(
          canonicalV3({
            'formatVersion': 1,
            'recoveryId': recoveryId,
            'candidateEpoch': candidateEpoch,
            'legacyIntakeId': legacyIntakeId,
            'adoptionOperationId': adoptionOperationId,
            'creationScopeId': creationScopeId,
            'dbUuid': dbUuid,
            'intakeReadSet': intakeReadSet,
          }),
        ),
      )
      .toString();
}

/// The args_recoverControl body for [step], answering [latest] — the newest native reply of this adoption
/// (observe for sourceVerified, the sourceVerified reply for pendingResolved). Ids are passed through exactly
/// as native gave them. A reply that is not waiting for [step] is a caller error, never sent.
Map<String, Object?> legacyRecoveryArgs({
  required LegacyRecoveryStep step,
  required ControlRecoveryReply latest,
  required LegacyRecoverySource source,
}) {
  if (latest.state != ControlRecoveryState.recovering ||
      latest.phase != step.awaiting) {
    throw ArgumentError.value(
      latest,
      'latest',
      'native is not waiting for ${step.action}',
    );
  }
  String required(String? value, String name) =>
      value ?? (throw ArgumentError.value(latest, 'latest', 'no $name'));
  final recoveryId = required(latest.recoveryId, 'recoveryId');
  final candidateEpoch = required(latest.candidateEpoch, 'candidateEpoch');
  final args = <String, Object?>{
    'protocol': 2,
    'sessionId': latest.sessionId,
    'recoveryId': recoveryId,
    'challenge': required(latest.challenge, 'challenge'),
    'action': step.action,
    'candidateEpoch': candidateEpoch,
    'sourceCheckId': required(latest.sourceCheckId, 'sourceCheckId'),
    'sourceRevision': source.sourceRevision,
    'program': {
      'kind': RecoveryProgramKind.bootstrapOnly.wire,
      'dbUuid': source.dbUuid,
      'pendingOperationId': null,
      'targetDigest': null,
      'authGeneration': null,
      'targetDbUuid': null,
    },
    'sourceEvidence': {
      'kind': ControlRecoveryOrigin.legacyEmptyException.wire,
      'legacyIntakeId': source.legacyIntakeId,
      'adoptionOperationId': source.adoptionOperationId,
      'creationScopeId': source.creationScopeId,
      'dbUuid': source.dbUuid,
      'phase': step.evidencePhase,
      'intakeReadSet': source.intakeReadSet,
      'intakeRecordSha256': source.intakeRecordSha256(
        recoveryId: recoveryId,
        candidateEpoch: candidateEpoch,
      ),
    },
  };
  ControlV2Contract.instance.validate('args_recoverControl', args);
  return args;
}

/// E7 (D270): the approval source of a recorded adoption, read from OWNER's adoption record (never minted
/// here): legacyIntakeId = adoptionOperationId = the record's creationOperationId (the record slot is its
/// durable store, so a resumed adoption sends the same value) and creationScopeId = the record's
/// installationId from the F2 adoption boundary. [accepted] is the judgment the record was made for; a record
/// of another route or D is not this adoption. [sourceRevision] is one UUID per adoption attempt chain.
Future<LegacyRecoverySource> readLegacyRecoverySource({
  required String logicalStore,
  required String? scopeRoot,
  required LegacyAdoptionAccepted accepted,
  required String sourceRevision,
}) async {
  final Map<String, Object?>? record;
  try {
    final canonical = await CreationScopeRecord.canonicalize(logicalStore);
    final file = await CreationScopeRecord.fileFor(canonical, scopeRoot: scopeRoot);
    record = CreationScopeRecord.decode(await file.readAsString());
  } on PathNotFoundException {
    throw const CreationActivationRefused('creation_absent');
  } catch (_) {
    throw const CreationActivationRefused('creation_unreadable');
  }
  if (record == null) throw const CreationActivationRefused('creation_malformed');
  final op = record['creationOperationId'];
  final install = record['installationId'];
  final d = record['dbUuid'];
  if (op is! String || d is! String) {
    throw const CreationActivationRefused('creation_malformed');
  }
  if (record['origin'] != accepted.route.recordOrigin) {
    throw const CreationActivationRefused('creation_operation_changed');
  }
  final kept = accepted.keptDbUuid;
  if (kept != null && d != kept) {
    throw const CreationActivationRefused('creation_db_mismatch');
  }
  if (install is! String || install.isEmpty) {
    // A record without the boundary installation ID cannot name creationScopeId (D270: never null).
    throw const CreationActivationRefused('creation_unreadable');
  }
  return LegacyRecoverySource(
    legacyIntakeId: op,
    adoptionOperationId: op,
    creationScopeId: install,
    dbUuid: d,
    intakeReadSet: accepted.readSet,
    sourceRevision: sourceRevision,
  );
}
