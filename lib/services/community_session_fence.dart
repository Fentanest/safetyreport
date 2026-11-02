import 'dart:async';
import 'package:flutter/services.dart';
import '../community/community_store.dart' show newUuidV4;

/// Physical non-expiring session-write lock. Reentrancy is confined to the
/// active owner zone; a callback that outlives release must acquire again.
class CommunitySessionFence {
  static const channel = MethodChannel(
    'com.fentanest.mysafetyreport/attestation',
  );
  static final _zoneKey = Object();
  Future<T> run<T>(Future<T> Function() body) async {
    final prior = Zone.current[_zoneKey];
    if (prior is _SessionOwner && prior.active) return body();
    final id = newUuidV4();
    bool acquired;
    try {
      acquired =
          await channel.invokeMethod<bool>('authLockSessionAcquire', {
            'lease_id': id,
          }) ??
          false;
    } on MissingPluginException {
      throw const IdentityTransitionFailure('session_fence_unavailable');
    } on PlatformException {
      throw const IdentityTransitionFailure('session_fence_unavailable');
    }
    if (!acquired) throw const IdentityTransitionFailure('session_fence_busy');
    final owner = _SessionOwner();
    try {
      return await runZoned(body, zoneValues: {_zoneKey: owner});
    } finally {
      owner.active = false;
      await channel.invokeMethod<void>('authLockSessionRelease', {
        'lease_id': id,
      });
    }
  }
}

class _SessionOwner {
  bool active = true;
}

class IdentityTransitionFailure implements Exception {
  const IdentityTransitionFailure(this.reason);
  final String reason;
  @override
  String toString() => 'Authentication transition is waiting ($reason)';
}
