part of 'auth_commit_fence.dart';

/// The shared physical writer latch contains no auth generation or identity.
/// Reentrancy ends with the actual callback, not an observer timeout/lease TTL.
final class AuthSessionWriterLatch {
  AuthSessionWriterLatch({this.waitLimit = const Duration(seconds: 30)});
  final Duration waitLimit;
  static const channel = MethodChannel(
    'com.fentanest.mysafetyreport/attestation',
  );
  static final _zone = Object();
  Future<T> run<T>(Future<T> Function() body) async {
    AuthCommitFence.requireOutsideSql();
    _require(
      !kIsWeb &&
          (defaultTargetPlatform == TargetPlatform.android ||
              defaultTargetPlatform == TargetPlatform.iOS),
      'session_latch_unsupported_platform',
    );
    final existing = Zone.current[_zone];
    if (existing is _LatchOwner && existing.open) return body();
    final id = newUuidV4();
    final waiting = Stopwatch()..start();
    while (true) {
      bool acquired;
      try {
        acquired =
            await channel.invokeMethod<bool>('authLockSessionAcquire', {
              'lease_id': id,
            }) ??
            false;
      } on MissingPluginException {
        throw const AuthFenceWait('session_latch_unavailable');
      } on PlatformException {
        throw const AuthFenceWait('session_latch_unavailable');
      }
      if (acquired) break;
      _require(waiting.elapsed < waitLimit, 'session_latch_busy');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    final owner = _LatchOwner();
    try {
      return await runZoned(body, zoneValues: {_zone: owner});
    } finally {
      owner.open = false;
      await channel.invokeMethod<void>('authLockSessionRelease', {
        'lease_id': id,
      });
    }
  }
}

class _LatchOwner {
  bool open = true;
}
