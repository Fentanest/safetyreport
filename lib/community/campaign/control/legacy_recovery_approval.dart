// optlink-4.9 CREATION-SCOPE §5 (D228/D244/D246, D265): the native approval of an accepted legacy adoption.
// Native (Kotlin legacy-adoption lane, b47a0763) refuses ordinary use of a never-bound legacy control family
// with BootstrapRequired until recoverControl approves it: sourceVerified(eligible_input) while the plan is
// awaiting_source, then pendingResolved(published) while it is awaiting_pending (E8, D271: the adoption record is
// PUBLISHED; activation and the first bind run after approval in the ordinary bootstrap). Native checks every value
// (program D == evidence D, the intake record digest, the pinned original audit, plan continuity); this file
// only builds the exact args_recoverControl body. It grants nothing and decides nothing.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../../creation_scope_record.dart';
import '../../v3/canonical.dart';
import 'control_recovery_types.dart';
import 'control_v2_codec.dart';
import 'd370_alias_evidence.dart';
import 'creation_activation.dart';
import 'legacy_adoption.dart';

/// One approval step. [awaiting] is the native plan phase the step answers; [evidencePhase] is the
/// sourceEvidence phase native requires for it (pendingResolved accepts only `published`, E8).
enum LegacyRecoveryStep {
  sourceVerified(
    'sourceVerified',
    ControlRecoveryPhase.awaitingSource,
    'eligible_input',
  ),
  pendingResolved(
    'pendingResolved',
    ControlRecoveryPhase.awaitingPending,
    'published',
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
    this.aliasReceiptDigest,
    this.aliasOwnerDigest,
  }) : intakeReadSet = _readSet(intakeReadSet);

  final String legacyIntakeId;
  final String adoptionOperationId;
  final String creationScopeId;
  final String dbUuid;
  final Map<String, Object?> intakeReadSet;
  final String sourceRevision;
  final String? aliasReceiptDigest;
  final String? aliasOwnerDigest;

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
            'receiptDigest': ?aliasReceiptDigest,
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
      'kind': source.aliasReceiptDigest == null
          ? ControlRecoveryOrigin.legacyEmptyException.wire
          : d370AliasKind,
      'receiptDigest': ?source.aliasReceiptDigest,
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

/// OWNER record origins of the three adoption routes (CREATION-SCOPE §5; [LegacyAdoptionRoute.recordOrigin]).
final _adoptionOrigins = {
  for (final route in LegacyAdoptionRoute.values) route.recordOrigin,
};

/// E7 (D270): the approval source of a recorded adoption, read from OWNER's adoption record (never minted
/// here): legacyIntakeId = adoptionOperationId = the record's creationOperationId (the record slot is its
/// durable store, so a resumed adoption sends the same value) and creationScopeId = the record's
/// installationId from the F2 adoption boundary. E8 (D271): the record must be PUBLISHED — that is the phase
/// pendingResolved reports. D370 uses the actual recorded read set; format 1
/// records use the original all-absent approval. [sourceRevision] identifies one
/// attempt to deliver the same approval.
Future<LegacyRecoverySource> readLegacyRecoverySource({
  required String logicalStore,
  required String? scopeRoot,
  required String sourceRevision,
}) async {
  final Map<String, Object?>? record;
  final String canonical;
  try {
    canonical = await CreationScopeRecord.canonicalizeOwnerDb(logicalStore);
    final file = await CreationScopeRecord.fileFor(
      canonical,
      scopeRoot: scopeRoot,
    );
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
  if (!_adoptionOrigins.contains(record['origin'])) {
    // Not an adoption record (genesis or another creator): never approved as a legacy adoption.
    throw const CreationActivationRefused('creation_operation_changed');
  }
  if (record['phase'] != 'PUBLISHED') {
    throw const CreationActivationRefused('creation_not_published');
  }
  if (install is! String || install.isEmpty) {
    // A record without the boundary installation ID cannot name creationScopeId (D270: never null).
    throw const CreationActivationRefused('creation_unreadable');
  }
  final evidence = record['intakeEvidence'];
  final Map<String, Object?> readSet;
  String? aliasReceiptDigest;
  String? aliasOwnerDigest;
  if (evidence is String) {
    final parsed = jsonDecode(evidence);
    if (parsed is! Map ||
        !const {
          'legacy-adoption-intake-v2',
          d370AliasIntakeFormat,
        }.contains(parsed['format']) ||
        parsed['readSet'] is! Map ||
        (parsed['readSet'] as Map)['version'] != 2) {
      throw const CreationActivationRefused('creation_malformed');
    }
    if (parsed['format'] == d370AliasIntakeFormat) {
      final alias = decodeD370OwnerEnvelope(parsed);
      aliasReceiptDigest = alias['receiptDigest'] as String;
      aliasOwnerDigest = (alias['owner'] as Map)['digest'] as String;
    }
    readSet = Map<String, Object?>.from(parsed['readSet'] as Map);
  } else {
    final reads =
        ((((ControlV2Contract.instance.schema[r'$defs'] as Map)['intakeReadSet']
                        as Map)['properties']
                    as Map)['reads']
                as Map)['required']
            as List;
    // Format 1 could only be published after the all-absent approval.
    readSet = {
      'version': 1,
      'reads': {for (final key in reads.cast<String>()) key: 'absent'},
    };
  }
  return LegacyRecoverySource(
    legacyIntakeId: op,
    adoptionOperationId: op,
    creationScopeId: install,
    dbUuid: d,
    intakeReadSet: readSet,
    sourceRevision: sourceRevision,
    aliasReceiptDigest: aliasReceiptDigest,
    aliasOwnerDigest: aliasOwnerDigest,
  );
}
