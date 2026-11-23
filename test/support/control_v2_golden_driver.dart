import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_v2_codec.dart';

part 'control_v2_golden_profile.dart';

/// Implement with the actual platform ledger/channel. Expected values are never
/// sent to this adapter. Seeds/faults operate on the real test-only storage host.
abstract interface class ControlV2GoldenDriver {
  Future<void> reset(Map<String, dynamic> seed);
  Future<Map<String, Object?>> act(String action, Map<String, dynamic> args);
}

Map<String, dynamic> loadControlV2Asset(String name) =>
    (jsonDecode(File('contracts/campaign-control-v2/$name').readAsStringSync())
            as Map)
        .cast<String, dynamic>();

ControlV2GoldenAssignment _assignment(String platform, String executor) =>
    ControlV2SelectedProfile.fromAssets(
      schema: loadControlV2Asset('schema.json'),
      vectors: loadControlV2Asset('golden-transitions.json'),
    ).assignment(platform: platform, executor: executor);

/// Legacy void entry cannot silently count deferred iOS cases as PASS. Call the
/// explicit report entry below to run supported cases and retain release blockers.
Future<void> runControlV2GoldenTransitions(
  ControlV2GoldenDriver driver, {
  required String platform,
  required String executor,
}) async {
  final assignment = _assignment(platform, executor);
  if (assignment.deferredIds.isNotEmpty) {
    throw StateError('DEFERRED_IOS_requires_explicit_report');
  }
  await _runAssigned(driver, assignment);
}

Future<ControlV2GoldenReport> runControlV2GoldenTransitionsReport(
  ControlV2GoldenDriver driver, {
  required String platform,
  required String executor,
}) => _runAssigned(driver, _assignment(platform, executor));

Future<ControlV2GoldenReport> _runAssigned(
  ControlV2GoldenDriver driver,
  ControlV2GoldenAssignment assignment,
) async {
  final executed = <int>[];
  for (final scenario in assignment.cases) {
    if (scenario.deferred) {
      continue; // counted as exact NOT_IMPLEMENTED blockers
    }
    await driver.reset(scenario.seed);
    for (final step in scenario.steps) {
      final actual = await driver.act(
        step['action'] as String,
        (step['args'] as Map).cast<String, dynamic>(),
      );
      for (final expected in (step['expect'] as Map).entries) {
        expect(
          actual[expected.key],
          expected.value,
          reason: '${scenario.name}: ${step['action']} / ${expected.key}',
        );
      }
    }
    executed.add(scenario.id); // only after every actual step assertion passed
  }
  expect(
    executed,
    assignment.runtimeIds,
    reason: 'all selected supported cases must actually execute',
  );
  return ControlV2GoldenReport._completed(assignment, executed);
}
