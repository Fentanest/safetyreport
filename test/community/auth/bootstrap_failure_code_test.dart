// Review F6 P3-1: a CREATION-SCOPE §4 refusal keeps its typed reason as the bootstrap failure code (diagnostics and
// result share bootstrapFailureCode); no second "creation_" prefix.
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/campaign/control/creation_activation.dart';

void main() {
  test('creation refusals pass their typed reason through unchanged', () {
    for (final reason in [
      'creation_record_absent',
      'creation_record_unreadable',
      'creation_record_malformed',
      'creation_db_mismatch',
      'native_already_bound',
    ]) {
      expect(bootstrapFailureCode(CreationActivationRefused(reason)), reason);
    }
  });

  test('anything untyped is bootstrap_failed', () {
    expect(bootstrapFailureCode(StateError('x')), 'bootstrap_failed');
  });
}
