import 'community_session_fence.dart';
export 'community_session_fence.dart' show IdentityTransitionFailure;
import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart' show visibleForTesting;
import '../community/community_store.dart';
import 'sync_operation_admission.dart';

/// Non-secret local authentication generation, independent of JWT freshness.
/// A pending record is not expired or inferred complete on reopen.
class CommunityIdentityTransition {
  CommunityIdentityTransition({Future<CommunityStore> Function()? openStore})
    : _openStore = openStore ?? CommunityStore.open,
      coordinated = true;

  @visibleForTesting
  CommunityIdentityTransition.uncoordinatedForTesting()
    : _openStore = CommunityStore.open,
      coordinated = false;

  final Future<CommunityStore> Function() _openStore;
  final bool coordinated;
  static const generationKey = 'community_auth_generation';
  static const pendingKey = 'community_auth_transition_pending';
  static final _transitionZone = Object();
  Future<CommunityStore> authorityStore() => _openStore();

  Future<T> admit<T>(Future<T> Function() action) async {
    if (!coordinated) return action();
    final result = await SyncOperationAdmission.runIdentity<_Completed<T>?>(
      () async => _Completed(await action()),
      null,
      openStore: _openStore,
    );
    if (result == null) throw const IdentityTransitionFailure('admission_busy');
    return result.value;
  }

  Future<void> checkCurrent() async {
    if (!coordinated) return;
    final token = Zone.current[_transitionZone];
    if (token is! _IdentityTransition ||
        !token.active ||
        !identical(token.owner, this) ||
        !await token.fence.current(token.store.db) ||
        await token.store.meta(generationKey) != token.generation ||
        await token.store.meta(pendingKey) !=
            jsonEncode({
              'v': 1,
              'id': token.id,
              'generation': token.generation,
            })) {
      throw const IdentityTransitionFailure('transition_changed');
    }
  }

  Future<T> change<T>(
    Future<T> Function() action, {
    required void Function() checkMemory,
  }) async {
    if (!coordinated) return action();
    final nested = Zone.current[_transitionZone];
    if (nested is _IdentityTransition &&
        nested.owner == this &&
        nested.active) {
      checkMemory();
      return action();
    }
    // A nullable result is wrapped: void/null must not look like busy admission.
    final result = await SyncOperationAdmission.runIdentity<_Completed<T>?>(
      () async {
        checkMemory();
        final store = await _openStore();
        final fence = SyncOperationAdmission.operationFence(store);
        if (fence == null) {
          throw const IdentityTransitionFailure('admission_missing');
        }
        final id = newUuidV4();
        late String generation;
        await store.transaction((tx) async {
          checkMemory();
          if (!await fence.current(tx)) {
            throw const IdentityTransitionFailure('ownership_lost');
          }
          final previous = await store.meta(generationKey, tx) ?? '0';
          final value = int.tryParse(previous);
          if (value == null || value < 0 || value >= 9007199254740991) {
            throw const IdentityTransitionFailure('generation_unsupported');
          }
          generation = '${value + 1}';
          await store.setMeta(generationKey, generation, tx);
          await store.setMeta(
            pendingKey,
            jsonEncode({'v': 1, 'id': id, 'generation': generation}),
            tx,
          );
          if (!await fence.current(tx)) {
            throw const IdentityTransitionFailure('ownership_lost');
          }
        });
        // Secure storage/HTTP happens here, with no SQLite transaction open.
        final transition = _IdentityTransition(
          this,
          id,
          generation,
          store,
          fence,
        );
        late T value;
        try {
          value = await runZoned(
            () => CommunitySessionFence().run(() async {
              checkMemory();
              await checkCurrent();
              return action();
            }),
            zoneValues: {_transitionZone: transition},
          );
        } finally {
          transition.active = false;
        }
        checkMemory();
        await store.transaction((tx) async {
          checkMemory();
          if (!await fence.current(tx) ||
              await store.meta(generationKey, tx) != generation) {
            throw const IdentityTransitionFailure('generation_changed');
          }
          final pending = await store.meta(pendingKey, tx);
          if (pending !=
              jsonEncode({'v': 1, 'id': id, 'generation': generation})) {
            throw const IdentityTransitionFailure('transition_changed');
          }
          await tx.delete('meta', where: 'key=?', whereArgs: [pendingKey]);
          if (!await fence.current(tx)) {
            throw const IdentityTransitionFailure('ownership_lost');
          }
        });
        return _Completed(value);
      },
      null,
      openStore: _openStore,
    );
    if (result == null) throw const IdentityTransitionFailure('admission_busy');
    return result.value;
  }
}

class _Completed<T> {
  _Completed(this.value);
  final T value;
}

class _IdentityTransition {
  _IdentityTransition(
    this.owner,
    this.id,
    this.generation,
    this.store,
    this.fence,
  );
  final CommunityIdentityTransition owner;
  final String id;
  final String generation;
  final CommunityStore store;
  final AccountOpFence fence;
  bool active = true;
}
