// D274 D2+ (E9, CREATION-SCOPE F7): the android `dart_native` golden case 61
// `sharing_restart_user_confirmed_quarantine_then_relink` on the actual recovery host and, for the relink step,
// the local server stack. Same runner shape as dart_recovery_golden_test.dart (one test per case, expected values
// read from golden-transitions.json and compared here, the driver never sees them), with one difference the D274
// brief requires: a step that cannot run yet is NOT skipped — the driver's ControlV2GoldenNotImplemented
// propagates and the test FAILS as NOT_IMPLEMENTED (with what the actual host answered). Without the host the
// runtime tests report NOT_RUN. The contract-coverage tests (action/mutation tables) run everywhere.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../support/control_v2_golden_driver.dart';
import '../../support/recovery_golden_driver.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final case61 =
      (loadControlV2Asset('golden-transitions.json')['scenarios'] as List)
          .cast<Map<String, dynamic>>()
          .singleWhere((s) => s['caseId'] == 61);
  final steps = (case61['steps'] as List).cast<Map>();

  bool notRun() {
    final host = Platform.environment['SR_CONTROL_RECOVERY_HOST'];
    if (host != null && File(host).existsSync()) return false;
    markTestSkipped(
      'NOT_RUN: SR_CONTROL_RECOVERY_HOST must name the actual recovery host',
    );
    return true;
  }

  final trace = Platform.environment['D221_GOLDEN_TRACE'] == '1';

  test(
    'case61 assignment: android dart_native runtime, iOS deferred (D227)',
    () {
      expect(
        case61['name'],
        'sharing_restart_user_confirmed_quarantine_then_relink',
      );
      expect(case61['executor'], 'dart_native');
      final platforms = case61['platforms'] as Map;
      expect((platforms['android'] as Map)['mode'], 'runtime');
      expect((platforms['ios'] as Map)['mode'], 'DEFERRED_IOS');
    },
  );

  test('case61 action table is exactly the contract steps, in order', () {
    expect(sharingRestartGoldenActions.keys.toList(), [
      for (final s in steps) s['action'],
    ]);
    for (final plan in sharingRestartGoldenActions.values) {
      expect(plan.entryPoints, isNotEmpty);
      expect(plan.measuredFrom, isNotEmpty);
    }
  });

  test('case61 mutation table is exactly the contract kill list', () {
    expect(
      sharingRestartMutations.keys.toSet(),
      (case61['killsRecoveryMutations'] as List).toSet(),
    );
    for (final m in sharingRestartMutations.values) {
      expect(
        sharingRestartGoldenActions.keys.any((a) => m.failsAt.startsWith(a)),
        isTrue,
        reason:
            'a kill check names the contract step it fails at: ${m.failsAt}',
      );
    }
  });

  test('case61 ${case61['name']}', () async {
    if (notRun()) return;
    final driver = AndroidSharingRestartGoldenDriver();
    addTearDown(driver.dispose);
    await driver.reset((case61['seed'] as Map).cast<String, dynamic>());
    for (final step in steps) {
      final action = step['action'] as String;
      // NOT_IMPLEMENTED propagates: this test fails until the step has an actual executor.
      final actual = await driver.act(
        action,
        (step['args'] as Map).cast<String, dynamic>(),
      );
      // ignore: avoid_print
      if (trace) print('MEASURED case61 $action: $actual');
      for (final e in (step['expect'] as Map).entries) {
        expect(
          actual[e.key],
          e.value,
          reason: 'case61 $action / ${e.key} (actual=$actual)',
        );
      }
    }
  }, timeout: const Timeout(Duration(minutes: 30)));

  test('case61 confirmation does not move data in the same process', () async {
    if (notRun()) return;
    final driver = AndroidSharingRestartGoldenDriver();
    addTearDown(driver.dispose);
    await driver.reset(const {});
    final step = steps.singleWhere(
      (step) => step['action'] == 'restart_user_confirms_then_same_process',
    );
    final actual = await driver.act(
      step['action'] as String,
      (step['args'] as Map).cast<String, dynamic>(),
    );
    for (final e in (step['expect'] as Map).entries) {
      expect(actual[e.key], e.value, reason: '${e.key}: $actual');
    }
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('case61 the next cold start applies one confirmed restart', () async {
    if (notRun()) return;
    final driver = AndroidSharingRestartGoldenDriver();
    addTearDown(driver.dispose);
    await driver.reset(const {});
    await driver.confirmOnDamagedControl(checkColdStart: true);
  }, timeout: const Timeout(Duration(minutes: 5)));

  // Kill checks (design §5.3 D2+ "수리를 빼면 실패하는 시험"): each mutation must make its named step FAIL. They need
  // the mutated R1/O2 code and the case 61 handlers; until then each is a NOT_IMPLEMENTED failure, never a pass.
  for (final MapEntry(key: name, value: m) in sharingRestartMutations.entries) {
    test('case61 mutation $name is killed', () async {
      if (notRun()) return;
      throw ControlV2GoldenNotImplemented(
        'case61 mutation $name (${m.mutates}; must fail at ${m.failsAt})',
        m.waitsFor.first,
        alsoWaitsFor: m.waitsFor.skip(1).toList(),
      );
    });
  }
}
