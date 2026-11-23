import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';

/// Explicit protocol-fixture adapter. No canonical row, ticket, or permit is
/// manufactured here. Shared fence integration has separate real-SQLite tests.
class AuthProtocolAdapter implements AuthSessionTransitions {
  @override
  Future<void> apply(
    AuthSessionChange change, {
    required Future<void> Function() effect,
    required Future<ExternalAuthSession?> Function() readSession,
    Future<bool> Function()? beforeBegin,
  }) async {
    if (beforeBegin != null && !await beforeBegin()) {
      throw const AuthFenceWait('auth_transition_cancelled');
    }
    await effect();
  }

  @override
  Future<T> officialScope<T>(
    AccountChangeGuard guard,
    String digest, {
    required Future<T> Function() effect,
    required Future<ExternalAuthSession?> Function() readSession,
  }) => effect();
}

void installAuthProtocolAdapter() {
  AuthCommitFenceBindings.sessionTransitions = AuthProtocolAdapter();
  String? held;
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(AuthSessionWriterLatch.channel, (call) async {
        final id = (call.arguments as Map?)?['lease_id'];
        if (call.method == 'authLockSessionAcquire') {
          if (held != null && held != id) return false;
          held = id as String;
          return true;
        }
        if (call.method == 'authLockSessionRelease') {
          if (held == id) held = null;
          return null;
        }
        throw MissingPluginException();
      });
}

void clearAuthProtocolAdapter() {
  AuthCommitFenceBindings.sessionTransitions = null;
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(AuthSessionWriterLatch.channel, null);
}
