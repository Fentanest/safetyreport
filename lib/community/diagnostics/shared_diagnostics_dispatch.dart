import '../sharing/sharing_status.dart';
import 'shared_diagnostics_admission.dart';

/// The worker's actual FLOW service is required. The budget gate sees its
/// method tear-off; an absent assembly is never an inactive phone.
Future<String> dispatchSharedDiagnostics({
  required SharingStatusService sharing,
  required Future<String> Function() deliver,
}) async {
  final admission = await SharedDiagnosticsAdmissionGate(
    checkSharing: sharing.check,
  ).admit();
  switch (admission) {
    case SharedDiagnosticsAdmitted():
      final result = await deliver();
      return result == 'waiting_auth' ? 'deferred' : result;
    case SharedDiagnosticsSharingInactive():
      return 'not_eligible';
    case SharedDiagnosticsSharingUnknown():
      return 'sharing_unknown';
    case SharedDiagnosticsBudgetDenied():
      // Native already secured the next budget wake. No retry/scheduling here.
      return 'deferred';
    case SharedDiagnosticsFormatViolation(:final code):
      throw FormatException('diagnostics_admission_$code');
    case SharedDiagnosticsChannelFailure(:final error):
    case SharedDiagnosticsSharingCheckFailure(:final error):
      throw error;
  }
}
