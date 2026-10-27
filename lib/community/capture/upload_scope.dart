import 'dart:convert';
import 'package:sqflite/sqflite.dart';
import '../community_store.dart';

class UploadScopeChanged implements Exception {
  const UploadScopeChanged();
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
    this.campaignGeneration,
  );

  final String projectNamespace;
  final String localDatasetId;
  final Map<String, Object?> context;
  final String? ingestStatus;
  final String? sourceGeneration;
  final String? campaignGeneration;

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
