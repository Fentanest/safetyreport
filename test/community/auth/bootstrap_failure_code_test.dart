// Review F6 P3-1: a CREATION-SCOPE §4 refusal keeps its typed reason as the bootstrap failure code (diagnostics and
// result share bootstrapFailureCode); no second "creation_" prefix.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/campaign/control/creation_activation.dart';

// The port/reader vocabulary (D253 alignment): ActivationFirstBind, FileCreationIdentityReader,
// FileCreationActivationPort and activateThenFirstBind refuse with exactly these.
const creationRefusalReasons = [
  'creation_absent',
  'creation_unreadable',
  'creation_malformed',
  'creation_foreign',
  'creation_receipt_absent',
  'creation_receipt_malformed',
  'creation_receipt_legacy',
  'creation_binding_mismatch',
  'creation_db_mismatch',
  'creation_not_published',
  'creation_operation_changed',
  'creation_lock_busy',
  'creation_lock_changed',
  'creation_released',
  'activation_binding_changed',
  'activation_order_unknown',
  'activation_unconfirmed',
  'sql_activation_unconfirmed',
  'native_already_bound',
  'native_bound_other_db',
  // CREATION-SCOPE §5 legacy adoption gateway (D265).
  'legacy_transferred',
  'legacy_transfer_unresolved',
  'legacy_quarantine_in_progress',
  'legacy_trace_present',
  'legacy_read_unreadable',
  'legacy_read_malformed',
  'legacy_native_intake_unavailable',
  'legacy_recovery_out_of_phase',
  'legacy_transfer_intake_failed',
  'legacy_transfer_intake_unavailable',
];

void main() {
  test('creation refusals pass their typed reason through unchanged', () {
    for (final reason in creationRefusalReasons) {
      expect(bootstrapFailureCode(CreationActivationRefused(reason)), reason);
    }
  });

  test('every creation/activation refusal reason is kept by diagnostics (not "other")', () {
    final lines = <String>[];
    RuntimeDiagnostics.sink = lines.add;
    addTearDown(() => RuntimeDiagnostics.sink = null);
    for (final reason in creationRefusalReasons) {
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.bootstrap,
        RuntimeDiagStage.error,
        code: reason,
      );
      final record = jsonDecode(lines.last.substring('SR_U2 '.length)) as Map;
      expect(record['code'], reason);
    }
  });

  test('anything untyped is bootstrap_failed', () {
    expect(bootstrapFailureCode(StateError('x')), 'bootstrap_failed');
  });
}
