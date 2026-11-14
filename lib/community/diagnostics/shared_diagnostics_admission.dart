import 'package:flutter/services.dart';
import '../sharing/sharing_status.dart';

/// D204: the phone's sharing decision is made by Dart first; native never
/// decides it. This helper admits a diagnostics reservation only after the
/// caller's sharing check passes, then asks native for budget once.
///
/// Contract (native: `CommunityBackgroundWorker` / attestation plugin):
/// channel `com.fentanest.mysafetyreport/attestation`, method
/// `admitDiagnostics`, args null, reply `{admitted: bool}`. The
/// `sharing`/`purpose`/`now` parameters are never sent.
///
/// D225: [checkSharing] is the same FLOW service's `check` tear-off.
/// Unknown is separate from inactive: it creates no native call and grants no
/// admission, while preserving a distinct result for the next normal wake.
/// Exceptions retain their original object. Only exact native bool replies are
/// admission/denial; format/channel failures never become inactive.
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

/// Sharing may be queried but its server decision is unknown.
class SharedDiagnosticsSharingUnknown extends SharedDiagnosticsAdmission {
  const SharedDiagnosticsSharingUnknown();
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
    required Future<SharingStatus> Function() checkSharing,
  }) : _checkSharing = checkSharing;

  final Future<SharingStatus> Function() _checkSharing;

  static const String channelName = 'com.fentanest.mysafetyreport/attestation';
  static const String methodName = 'admitDiagnostics';
  static const MethodChannel channel = MethodChannel(channelName);

  Future<SharedDiagnosticsAdmission> admit() async {
    final SharingStatus status;
    try {
      status = await _checkSharing();
    } catch (error) {
      return SharedDiagnosticsSharingCheckFailure(error);
    }
    if (status.mayQueryServer &&
        status.server == SharingServerDecision.unknown) {
      return const SharedDiagnosticsSharingUnknown();
    }
    if (!status.isSharingActive) {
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
