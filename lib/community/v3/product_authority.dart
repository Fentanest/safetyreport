import 'package:crypto/crypto.dart';
import 'dart:convert';
import 'package:sqflite/sqflite.dart';
import '../../services/community_auth_service.dart';
import '../../services/community_identity_transition.dart';
import '../../services/sync_operation_admission.dart';
import '../community_store.dart';
import 'client.dart';
import 'run_identity.dart';

/// Q2 local commit authority, never historical-owner or server auth evidence.
class LegacyProductAuthority {
  LegacyProductAuthority._(
    this.store,
    this.auth,
    this.snapshot,
    this.identity,
    this.admission,
    this.authGeneration,
    this.revision,
  );
  final CommunityStore store;
  final CommunityAuthService auth;
  final UploadRunSnapshot snapshot;
  final ({String owner, String loginEpoch}) identity;
  final AccountOpFence admission;
  final String authGeneration;
  final int revision;
  bool _ended = false;

  static Future<T> run<T>({
    required CommunityStore store,
    required CommunityAuthService auth,
    required UploadRunSnapshot? snapshot,
    required ({String owner, String loginEpoch}) identity,
    required Future<T> Function(LegacyProductAuthority authority) body,
  }) async {
    if (snapshot == null ||
        !auth.identityTransitions.coordinated ||
        !identical(
          (await auth.identityTransitions.authorityStore()).db,
          store.db,
        )) {
      throw const V3Failure('legacy_auth_fence_unavailable', retryable: true);
    }
    try {
      final result = await SyncOperationAdmission.run<_Result<T>?>(
        () => auth.withAuthoritySession(() async {
          final admission = SyncOperationAdmission.operationFence(store);
          if (admission == null) {
            throw const V3Failure(
              'legacy_admission_unavailable',
              retryable: true,
            );
          }
          final revision = auth.accountIdentityRevision;
          final live = await auth
              .readAuthorityIdentity(); // secure storage OUTSIDE tx
          if (live == null ||
              live != identity ||
              identity.owner != snapshot.owner ||
              revision != auth.accountIdentityRevision) {
            throw const V3Failure('legacy_identity_changed', retryable: true);
          }
          late String generation;
          await store.transaction((tx) async {
            if (!await admission.current(tx) ||
                revision != auth.accountIdentityRevision ||
                await store.meta(CommunityIdentityTransition.pendingKey, tx) !=
                    null) {
              throw const V3Failure(
                'legacy_auth_transition_pending',
                retryable: true,
              );
            }
            generation =
                await store.meta(
                  CommunityIdentityTransition.generationKey,
                  tx,
                ) ??
                '0';
            if (generation != admission.authGeneration ||
                int.tryParse(generation) == null ||
                int.parse(generation) < 0 ||
                int.parse(generation) > 9007199254740991) {
              throw const V3Failure(
                'legacy_auth_generation_changed',
                retryable: true,
              );
            }
            if (await store.meta(
                  CommunityIdentityTransition.generationKey,
                  tx,
                ) ==
                null) {
              await store.setMeta(
                CommunityIdentityTransition.generationKey,
                generation,
                tx,
              );
            }
          });
          if (await auth.readAuthorityIdentity() != identity ||
              revision != auth.accountIdentityRevision) {
            throw const V3Failure('legacy_identity_changed', retryable: true);
          }
          final authority = LegacyProductAuthority._(
            store,
            auth,
            snapshot,
            identity,
            admission,
            generation,
            revision,
          );
          if (!await authority.current(store.db)) {
            throw const V3Failure('legacy_scope_changed', retryable: true);
          }
          try {
            return _Result(await body(authority));
          } finally {
            authority._ended = true;
          }
        }),
        null,
        openStore: () async => store,
      );
      if (result == null) {
        throw const V3Failure('legacy_admission_busy', retryable: true);
      }
      return result.value;
    } on V3Failure {
      rethrow;
    } catch (_) {
      throw const V3Failure('legacy_auth_fence_unavailable', retryable: true);
    }
  }

  Future<bool> current(DatabaseExecutor executor) async {
    if (_ended || revision != auth.accountIdentityRevision) return false;
    if (executor is Database && !identical(executor, store.db)) return false;
    if (!await admission.current(executor) ||
        await store.meta(CommunityIdentityTransition.pendingKey, executor) !=
            null ||
        await store.meta(CommunityIdentityTransition.generationKey, executor) !=
            authGeneration) {
      return false;
    }
    final ctx = await store.activeContext(executor);
    final local = await store.localDatasetId(executor);
    final fingerprint = sha256
        .convert(utf8.encode('sr-community-account|v1|${identity.owner}'))
        .toString()
        .substring(0, 32);
    return snapshot.matches(
          owner: identity.owner,
          context: ctx,
          local: local,
        ) &&
        snapshot.contributorFingerprint == fingerprint &&
        revision == auth.accountIdentityRevision;
  }
}

class _Result<T> {
  _Result(this.value);
  final T value;
}
