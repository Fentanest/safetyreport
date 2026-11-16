import '../ownership/admission.dart'
    show ownershipUploadKey, AccountUploadControl;
import 'package:crypto/crypto.dart';
import 'dart:convert';
import 'package:sqflite/sqflite.dart';
import '../community_store.dart';
import '../gate/access_evidence.dart' show unconfirmedAccessDenial;
import '../sharing/sharing_status.dart';

class UploadScopeChanged implements Exception {
  const UploadScopeChanged();
}

class LocalDraftRevoked implements Exception {
  const LocalDraftRevoked([this.reason = 'sharing_changed']);
  final String reason;
}

/// Immutable identity captured before raw preparation. Never upload under a
/// newly observed account/grant merely because preparation yielded an await.
class UploadScope {
  UploadScope._(
    this.projectNamespace,
    this.localDatasetId,
    this.context,
    this.ingestStatus,
    this.sourceGeneration,
    this.campaignGeneration, {
    this.localOrigin,
    this.sharing,
  });

  final String projectNamespace;
  final String localDatasetId;
  final Map<String, Object?> context;
  final String? ingestStatus;
  final String? sourceGeneration;
  final String? campaignGeneration;
  final LocalCaptureOrigin? localOrigin;
  final LocalCaptureJudge? sharing;
  bool get isLocalDraft => localOrigin != null;

  /// Local final-consent provenance, pinned BEFORE the government response.
  /// This is explicitly a draft scope, never an active network context.
  static Future<UploadScope> localDraft({
    required String projectNamespace,
    required CommunityStore store,
    required LocalCaptureJudge sharing,
    required LocalCaptureOrigin origin,
  }) async {
    if (!origin.isKnownGrant ||
        projectNamespace.isEmpty ||
        projectNamespace == 'unconfigured') {
      throw const UploadScopeChanged();
    }
    final scope = UploadScope._(
      projectNamespace,
      origin.localDatasetId!,
      {
        'state': 'local_draft',
        'dataset_key': origin.datasetKey,
        'contributor_fingerprint': origin.contributorFingerprint,
        'consent_grant_id': origin.consentGrantId,
        'connection_id': origin.connectionId,
        'writer_epoch': origin.writerEpoch,
      },
      null,
      null,
      null,
      localOrigin: origin,
      sharing: sharing,
    );
    await store.transaction((tx) => scope.validate(store, tx));
    return scope;
  }

  static const identityKeys = [
    'state',
    'contributor_fingerprint',
    'dataset_key',
    'consent_grant_id',
    'connection_id',
    'writer_epoch',
    'policy_version',
  ];

  static Future<UploadScope> read({
    required String projectNamespace,
    CommunityStore? store,
    String? campaignGeneration,
  }) async {
    if (projectNamespace.trim().isEmpty || projectNamespace == 'unconfigured') {
      throw ArgumentError.value(
        projectNamespace,
        'projectNamespace',
        'capture_scope_unconfigured',
      );
    }
    final s = store ?? await CommunityStore.open();
    return s.transaction((tx) async {
      final rows = await tx.query('context', where: 'id=1');
      return UploadScope._(
        projectNamespace,
        await s.meta('local_dataset_id', tx) ?? '',
        Map.unmodifiable(rows.isEmpty ? <String, Object?>{} : rows.single),
        await s.meta('ingest_status', tx),
        await s.meta('source_generation', tx),
        campaignGeneration,
      );
    });
  }

  Map<String, Object?> get status => ingestStatus == null
      ? const {}
      : (jsonDecode(ingestStatus!) as Map).cast<String, Object?>();

  Future<void> validate(CommunityStore s, DatabaseExecutor tx) async {
    final origin = localOrigin;
    if (origin != null) {
      final current = await sharing!.recheckLocalCaptureOrigin(
        origin,
        executor: tx,
      );
      if (current.kind == LocalCaptureOriginKind.unavailable) {
        throw const UploadScopeChanged();
      }
      if (!current.isKnownGrant) throw const LocalDraftRevoked();
      if (origin.dbIncarnation == null ||
          origin.contributorFingerprint == null ||
          sha256
                  .convert(
                    utf8.encode('sr-community-account|v1|${origin.ownerId}'),
                  )
                  .toString()
                  .substring(0, 32) !=
              origin.contributorFingerprint ||
          await s.meta('db_incarnation', tx) != origin.dbIncarnation ||
          await s.localDatasetId(tx) != origin.localDatasetId) {
        throw const UploadScopeChanged();
      }
      final control = await s.meta(
        ownershipUploadKey(origin.dbIncarnation!, origin.ownerId!),
        tx,
      );
      if (control != null &&
          AccountUploadControl.parse(jsonDecode(control)).blocked) {
        throw const LocalDraftRevoked('ownership_blocked');
      }
      // Shared admission rejects this same persisted denial even while the
      // historical grant row remains. Personal admission deliberately ignores
      // it (D185): stop only this draft, including a denial during the fetch.
      // A background "could not confirm" record is D225 unknown, not a
      // decided denial: the draft keeps its original-grant observation (D235)
      // while every send-side gate still refuses on the same record.
      final denial = await s.meta('access_explicit_denial_v1', tx);
      if (denial != null && !unconfirmedAccessDenial(denial)) {
        throw LocalDraftRevoked(
          denial == 'consent_revoked' ? 'sharing_changed' : 'sharing_denied',
        );
      }
      final rows = await tx.query('context', where: 'id=1');
      if (rows.isNotEmpty) {
        final context = rows.single;
        // A failed fresh gate can create an inactive row with no binding.
        // That is not a conflicting account and cannot stop personal saving.
        // deactivateContext also retains old non-null fields: a contradictory
        // retained binding is held for sharing, never adopted as a new origin.
        final inactive = context['state'] == 'inactive';
        bool differs(String key, Object? expected) =>
            (!inactive || context[key] != null) && context[key] != expected;
        if (differs('dataset_key', origin.datasetKey) ||
            differs('contributor_fingerprint', origin.contributorFingerprint)) {
          if (inactive) throw const LocalDraftRevoked('context_mismatch');
          throw const UploadScopeChanged();
        }
        if (differs('consent_grant_id', origin.consentGrantId)) {
          throw const LocalDraftRevoked();
        }
      }
      return;
    }
    final rows = await tx.query('context', where: 'id=1');
    final current = rows.isEmpty ? <String, Object?>{} : rows.single;
    if (await s.meta('local_dataset_id', tx) != localDatasetId ||
        await s.meta('ingest_status', tx) != ingestStatus ||
        await s.meta('source_generation', tx) != sourceGeneration ||
        identityKeys.any((key) => current[key] != context[key])) {
      throw const UploadScopeChanged();
    }
  }
}
