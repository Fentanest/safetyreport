import 'package:flutter/services.dart';

/// D204: the phone's sharing decision is made by Dart first; native never
/// decides it. This helper admits a diagnostics reservation only after the
/// caller's sharing check passes, then asks native for budget once.
///
/// Contract (native: `CommunityBackgroundWorker` / attestation plugin):
/// channel `com.fentanest.mysafetyreport/attestation`, method
/// `admitDiagnostics`, args null, reply `{admitted: bool}`. The
/// `sharing`/`purpose`/`now` parameters are never sent.
///
/// [isSharingActive] is required: the FLOW single sharing service tear-off
/// is wired in by the caller. No default, no optional callback, no global
/// lookup — omitting it is a compile error.
///
/// Result kinds (all typed, no string codes):
/// - [SharedDiagnosticsAdmitted]: sharing is active and native admitted.
/// - [SharedDiagnosticsSharingInactive]: sharing is inactive. Native was not
///   called. Normal termination, not an error and not a retry.
/// - [SharedDiagnosticsBudgetDenied]: sharing is active but native answered
///   `admitted: false`. Not an error and not a retry.
/// - [SharedDiagnosticsFormatViolation]: the native reply was null, not a
///   map, had no `admitted` key, or the value was not exactly `bool`.
///   Neither admission nor denial is assumed.
/// - [SharedDiagnosticsChannelFailure]: the channel threw
///   ([PlatformException]/[MissingPluginException]). The original error is
///   preserved in [error]; it is never re-mapped to inactive or denied.
/// - [SharedDiagnosticsSharingCheckFailure]: [isSharingActive] itself threw.
///   Native was not called. The original error is preserved in [error];
///   it is never treated as inactive.
///
/// This helper performs no reservation, no 206 request and no control
/// (campaign/ledger) call. Only one channel method is ever invoked, and
/// only when sharing is active.
sealed class SharedDiagnosticsAdmission {
  const SharedDiagnosticsAdmission();
}

/// Sharing is active and native answered `admitted` exactly `bool true`.
class SharedDiagnosticsAdmitted extends SharedDiagnosticsAdmission {
  const SharedDiagnosticsAdmitted();
}

/// Sharing is inactive. Native was not called.
class SharedDiagnosticsSharingInactive extends SharedDiagnosticsAdmission {
  const SharedDiagnosticsSharingInactive();
}

/// Sharing is active but native answered `admitted: false`.
class SharedDiagnosticsBudgetDenied extends SharedDiagnosticsAdmission {
  const SharedDiagnosticsBudgetDenied();
}

/// The native reply had the wrong shape. Not admission, not denial.
class SharedDiagnosticsFormatViolation extends SharedDiagnosticsAdmission {
  const SharedDiagnosticsFormatViolation(this.code);
  final String code;
}

/// The channel threw. The original error is preserved, never re-mapped.
class SharedDiagnosticsChannelFailure extends SharedDiagnosticsAdmission {
  const SharedDiagnosticsChannelFailure(this.error);
  final Object error;
}

/// The sharing check itself threw. Native was not called.
class SharedDiagnosticsSharingCheckFailure extends SharedDiagnosticsAdmission {
  const SharedDiagnosticsSharingCheckFailure(this.error);
  final Object error;
}

class SharedDiagnosticsAdmissionGate {
  SharedDiagnosticsAdmissionGate({
    required Future<bool> Function() isSharingActive,
  }) : _isSharingActive = isSharingActive;

  final Future<bool> Function() _isSharingActive;

  static const String channelName =
      'com.fentanest.mysafetyreport/attestation';
  static const String methodName = 'admitDiagnostics';
  static const MethodChannel channel = MethodChannel(channelName);

  Future<SharedDiagnosticsAdmission> admit() async {
    final bool active;
    try {
      active = await _isSharingActive();
    } catch (error) {
      return SharedDiagnosticsSharingCheckFailure(error);
    }
    if (!active) {
      return const SharedDiagnosticsSharingInactive();
    }
    final Object? reply;
    try {
      reply = await channel.invokeMethod<Object?>(methodName);
    } on PlatformException catch (error) {
      return SharedDiagnosticsChannelFailure(error);
    } on MissingPluginException catch (error) {
      return SharedDiagnosticsChannelFailure(error);
    }
    if (reply is Map) {
      if (!reply.containsKey('admitted')) {
        return const SharedDiagnosticsFormatViolation('admitted_missing');
      }
      final Object? admitted = reply['admitted'];
      if (identical(admitted, true)) {
        return const SharedDiagnosticsAdmitted();
      }
      if (identical(admitted, false)) {
        return const SharedDiagnosticsBudgetDenied();
      }
      return const SharedDiagnosticsFormatViolation('admitted_not_bool');
    }
    return const SharedDiagnosticsFormatViolation('reply_not_map');
  }
}
