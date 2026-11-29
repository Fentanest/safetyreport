import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../campaign/control/control_v2_codec.dart';
import '../campaign/control/legacy_producer_inventory.dart'
    show validLegacyOfficialChangeReceipt;
import '../gate/account_change_contract.dart';
import '../reconfirmation/reconfirmation_record.dart';
import '../v3/normal_observation.dart';

/// The digest used by the original personal change writer. This is a
/// different domain from the server dataset key.
String officialChangeTargetDigest(String username) =>
    sha256.convert(utf8.encode(username.trim().toLowerCase())).toString();

/// A read-only view of a pending fence and *all* its original receipts.
/// This has no authority to close a hold, write to the server or start sharing.
final class PendingAccountChangeSource {
  PendingAccountChangeSource._(
    this.changeId,
    this.targetDigest,
    this.digest,
    this.localDataset,
    this.observations,
    this.context,
  );

  final String changeId, targetDigest, digest, localDataset;
  final List<AccountChangeObservation> observations;
  final Map<String, Object?> context;

  AccountChangeRequest request(String operationId, String currentDataset) =>
      AccountChangeRequest(
        operationId: operationId,
        pendingDigest: digest,
        currentDataset: currentDataset,
        previous: observations.map((observation) => observation.pair),
      );

  static PendingAccountChangeSource parse({
    required String fence,
    required Map<String, String> receipts,
    required Map<String, Object?> context,
    required String owner,
    required String project,
    required String member,
    required String target,
    required String localDataset,
    required String generation,
  }) {
    final record = _writerObject(fence);
    final change = record['change_id'];
    final scopes = record['remote_scopes'];
    if (!reconfirmationKeys(record, {
          'v',
          'change_id',
          'target_digest',
          'remote_disposition',
          'remote_scopes',
          'external_stamp',
          'fenced_sql_stamp',
        }) ||
        record['v'] is! int ||
        record['v'] != 1 ||
        !reconfirmationMatch(reconfirmationV4, change) ||
        record['target_digest'] != target ||
        record['remote_disposition'] != 'pending' ||
        !reconfirmationMatch(reconfirmationHash, record['external_stamp']) ||
        !reconfirmationMatch(reconfirmationHash, record['fenced_sql_stamp']) ||
        !reconfirmationMatch(reconfirmationUuid, localDataset) ||
        !reconfirmationGeneration(generation) ||
        scopes is! List ||
        scopes.isEmpty ||
        receipts.isEmpty) {
      _invalid();
    }

    final fingerprint = normalContributor(owner);
    final sourceContexts = <String>{};
    final observations = <AccountChangeObservation>[];
    final expectedHistory = <({String dataset, String grant})>{};
    for (final scope in scopes) {
      if (scope is! Map ||
          !reconfirmationKeys(scope, {
            'owner',
            'namespace',
            'context',
            'history',
          }) ||
          scope['owner'] != owner ||
          scope['namespace'] != project ||
          scope['context'] is! Map ||
          scope['history'] is! List ||
          (scope['history'] as List).isEmpty) {
        _invalid();
      }
      final prior = scope['context'] as Map;
      final binding = _observation(prior, fingerprint);
      sourceContexts.add(controlV2Canonical(prior));
      observations.add(binding);
      for (final history in scope['history'] as List) {
        if (history is! Map ||
            !reconfirmationKeys(history, {
              'account',
              'member',
              'grant',
              'dataset',
            }) ||
            history['account'] != fingerprint ||
            !reconfirmationMatch(reconfirmationUuid, history['grant']) ||
            !reconfirmationMatch(reconfirmationHash, history['dataset']) ||
            history['dataset'] != binding.pair.datasetKey ||
            (history['member'] != null && history['member'] != member)) {
          _invalid();
        }
        expectedHistory.add((
          dataset: history['dataset'] as String,
          grant: history['grant'] as String,
        ));
      }
    }

    final remaining = Set.of(sourceContexts);
    final seenBindings = <AccountChangeObservation>{};
    final receiptKeys = receipts.keys.toList()..sort();
    for (final key in receiptKeys) {
      final raw = receipts[key]!;
      final receipt = _writerObject(raw);
      if (!validLegacyOfficialChangeReceipt(key, raw) ||
          receipt['operation_id'] == change ||
          receipt['generation'] != generation) {
        _invalid();
      }
      // The receipt's owner is the AccountChangeGuard lease token. The
      // contributor is proved by the before/after context and source journal.
      final effects = receipt['effects'] as List;
      if (effects.length != 1 || effects.single['effect'] != 'deactivated') {
        _invalid();
      }
      final effect = effects.single as Map;
      final before = effect['before'];
      if (before is! Map ||
          !sourceContexts.contains(controlV2Canonical(before)) ||
          effect['before_dataset'] != localDataset ||
          effect['after_dataset'] != localDataset) {
        _invalid();
      }
      remaining.remove(controlV2Canonical(before));
      final observed = _observation(before, fingerprint);
      if (_observation(effect['after'] as Map, fingerprint) != observed) {
        _invalid();
      }
      seenBindings.add(observed);
      observations.add(observed);
    }
    final current = _observation(context, fingerprint);
    if (remaining.isNotEmpty ||
        !seenBindings.contains(current) ||
        expectedHistory.any(
          (history) => !seenBindings.any(
            (binding) =>
                binding.pair.datasetKey == history.dataset &&
                binding.grantId == history.grant,
          ),
        )) {
      _invalid();
    }
    observations.add(current);
    final digest = pendingAccountChangeDigest(fence, receipts);
    return PendingAccountChangeSource._(
      change as String,
      target,
      digest,
      localDataset,
      List.unmodifiable(observations),
      Map.unmodifiable(context),
    );
  }
}

String pendingAccountChangeDigest(String fence, Map<String, String> receipts) =>
    reconfirmationDigest('account_change_pending', [
      fence,
      for (final key in receipts.keys.toList()..sort()) [key, receipts[key]],
    ]);

Never _invalid() =>
    throw const FormatException('account_change_original_invalid');

Map<String, Object?> _writerObject(String raw) {
  final body = jsonDecode(raw);
  // These writers always use compact jsonEncode. Refuse ambiguous duplicate
  // keys and bind the original bytes, including key and observation order.
  if (body is! Map<String, Object?> || jsonEncode(body) != raw) _invalid();
  return body;
}

AccountChangeObservation _observation(Map context, String fingerprint) {
  final state = context['state'];
  final reason = context['inactive_reason'];
  final epoch = context['writer_epoch'];
  if (!reconfirmationKeys(context, {
        'id',
        'state',
        'inactive_reason',
        'dataset_key',
        'connection_id',
        'consent_grant_id',
        'contributor_fingerprint',
        'writer_epoch',
        'policy_version',
        'consent_text_sha256',
        'source_app',
        'source_mode',
        'verified_at',
      }) ||
      context['id'] is! int ||
      context['id'] != 1 ||
      !(state == 'active' && reason == null ||
          state == 'inactive' &&
              const {
                'official_account_change',
                'dataset_change',
                'gate:writer_superseded',
              }.contains(reason)) ||
      context['contributor_fingerprint'] != fingerprint ||
      context['source_app'] != 'safetyreport-mobile' ||
      context['source_mode'] != 'standalone' ||
      !reconfirmationUtc(context['verified_at']) ||
      !reconfirmationMatch(reconfirmationHash, context['dataset_key']) ||
      !reconfirmationMatch(reconfirmationUuid, context['connection_id']) ||
      !reconfirmationMatch(reconfirmationUuid, context['consent_grant_id']) ||
      epoch is! int ||
      epoch <= 0 ||
      context['policy_version'] is! String ||
      (context['policy_version'] as String).isEmpty ||
      !reconfirmationMatch(
        reconfirmationHash,
        context['consent_text_sha256'],
      )) {
    _invalid();
  }
  return (
    pair: (
      connectionId: context['connection_id'] as String,
      datasetKey: context['dataset_key'] as String,
    ),
    epoch: epoch,
    grantId: context['consent_grant_id'] as String,
  );
}
