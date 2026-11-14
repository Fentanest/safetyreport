import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';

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

Future<void> runControlV2GoldenTransitions(
  ControlV2GoldenDriver driver, {
  required String platform,
  required String executor,
}) async {
  expect(platform, isIn(['android', 'ios']));
  expect(executor, isIn(['native_only', 'dart_only', 'dart_native']));
  final assigned = <int>[];
  final executed = <int>[];
  final vectors = loadControlV2Asset('golden-transitions.json');
  for (final value in vectors['scenarios'] as List) {
    final scenario = value as Map;
    final policy = (scenario['platforms'] as Map)[platform] as Map;
    if ((policy['executor'] ?? scenario['executor']) != executor) continue;
    assigned.add(scenario['caseId'] as int);
    final steps = (policy['steps'] ?? scenario['steps']) as List;
    expect(steps, isNotEmpty); // unsupported means assertions, never skip
    await driver.reset({
      ...vectors['defaultSeed'] as Map<String, dynamic>,
      ...?scenario['seed'] as Map<String, dynamic>?,
      ...?policy['seed'] as Map<String, dynamic>?,
    });
    executed.add(scenario['caseId'] as int);
    for (final value in steps) {
      final step = value as Map;
      final actual = await driver.act(
        step['action'] as String,
        (step['args'] as Map).cast<String, dynamic>(),
      );
      for (final expected in (step['expect'] as Map).entries) {
        expect(
          actual[expected.key],
          expected.value,
          reason: '${scenario['name']}: ${step['action']} / ${expected.key}',
        );
      }
    }
  }
  expect(
    assigned,
    isNotEmpty,
    reason: 'no assigned cases for $platform/$executor',
  );
  expect(
    executed,
    assigned,
    reason: 'assigned cases cannot be silently skipped',
  );
}
