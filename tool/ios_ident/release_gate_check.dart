import 'dart:io';
import 'package:safetyreport/services/official_ios_gate_policy.dart';

void main() {
  if (!const bool.fromEnvironment('dart.vm.product') ||
      !const bool.fromEnvironment('SR_OFFICIAL_IOS_TEST')) {
    throw StateError(
      'Run the compiled product-mode fixture with its test flag enabled.',
    );
  }
  if (officialIosFixtureAvailable(prepared: true)) {
    throw StateError('Product mode accepted the fixture bypass.');
  }
  stdout.writeln(
    'PASS AOT product-mode gate rejects a prepared fixture even with SR_OFFICIAL_IOS_TEST=true',
  );
}
