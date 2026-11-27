// Case 61 exercises the Android OWNER host and a disposable local server.
// Expected values stay in the runner and are compared with measured results.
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

  group('case61 ${case61['name']}', () {
    // Each contract step constructs its own original filesystem condition.
    // Give that step its own root and teardown, including on assertion failure.
    for (final step in steps) {
      final action = step['action'] as String;
      test(action, () async {
        if (notRun()) return;
        final driver = AndroidSharingRestartGoldenDriver();
        addTearDown(driver.dispose);
        await driver.reset((case61['seed'] as Map).cast<String, dynamic>());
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
      }, timeout: const Timeout(Duration(minutes: 20)));
    }
  });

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

  test('case61 status and observe agree after a confirmed restart', () async {
    if (notRun()) return;
    final driver = AndroidSharingRestartGoldenDriver();
    addTearDown(driver.dispose);
    await driver.reset(const {});
    final step = steps.singleWhere(
      (step) => step['action'] == 'restart_entry_points_agree_after_restart',
    );
    final actual = await driver.act(
      step['action'] as String,
      (step['args'] as Map).cast<String, dynamic>(),
    );
    for (final entry in (step['expect'] as Map).entries) {
      expect(actual[entry.key], entry.value, reason: '${entry.key}: $actual');
    }
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('case61 durable restart cuts resume the same request', () async {
    if (notRun()) return;
    final driver = AndroidSharingRestartGoldenDriver();
    addTearDown(driver.dispose);
    final step = steps.singleWhere(
      (step) => step['action'] == 'restart_kill_at_each_cut_and_resume',
    );
    final actual = await driver.act(
      step['action'] as String,
      (step['args'] as Map).cast<String, dynamic>(),
    );
    for (final entry in (step['expect'] as Map).entries) {
      expect(actual[entry.key], entry.value, reason: '${entry.key}: $actual');
    }
  }, timeout: const Timeout(Duration(minutes: 20)));

  test(
    'case61 reports non-applied and unreadable requests from the host',
    () async {
      if (notRun()) return;
      final driver = AndroidSharingRestartGoldenDriver();
      addTearDown(driver.dispose);
      final step = steps.singleWhere(
        (step) =>
            step['action'] == 'restart_not_applied_and_unreadable_request',
      );
      final actual = await driver.act(
        step['action'] as String,
        (step['args'] as Map).cast<String, dynamic>(),
      );
      for (final entry in (step['expect'] as Map).entries) {
        expect(actual[entry.key], entry.value, reason: '${entry.key}: $actual');
      }
    },
    timeout: const Timeout(Duration(minutes: 10)),
  );

  test(
    'case61 recomputes the same source mismatch on the next start',
    () async {
      if (notRun()) return;
      final driver = AndroidSharingRestartGoldenDriver();
      addTearDown(driver.dispose);
      final step = steps.singleWhere(
        (step) =>
            step['action'] ==
            'restart_source_mismatch_requires_same_fact_on_both_starts',
      );
      final actual = await driver.act(
        step['action'] as String,
        (step['args'] as Map).cast<String, dynamic>(),
      );
      for (final entry in (step['expect'] as Map).entries) {
        expect(actual[entry.key], entry.value, reason: '${entry.key}: $actual');
      }
    },
    timeout: const Timeout(Duration(minutes: 10)),
  );

  test('case61 relinks and reconciles on the disposable local stack', () async {
    if (notRun()) return;
    final driver = AndroidSharingRestartGoldenDriver();
    addTearDown(driver.dispose);
    final step = steps.singleWhere(
      (step) => step['action'] == 'restart_relink_takeover_and_reconcile',
    );
    final result = await driver.act(
      step['action'] as String,
      (step['args'] as Map).cast<String, dynamic>(),
    );
    for (final entry in (step['expect'] as Map).entries) {
      expect(result[entry.key], entry.value, reason: '${entry.key}: $result');
    }
  }, timeout: const Timeout(Duration(minutes: 6)));

  // The isolated mutation runner executes these same assertions against each
  // mutated product. Compilation or unrelated failures do not count as kills.
  const observations = {
    'probe_io_failure_as_row_unreadable': ('offeredNotEligibleCount', 0),
    'remove_requested_open_refusal': ('appliedOnFirstColdStartCount', 1),
    'rejudge_before_claim': ('claimRefusedCount', 0),
    'remove_complete_user_restart_genesis_branch': (
      'nativeFreshLedgerCount',
      1,
    ),
    'creation_record_left_at_root': ('lineageLeftAtRootCount', 0),
    'control_lineage_after_shared_family': ('appliedAfterResumeCount', 1),
    'user_restart_counted_as_transferred_in': (
      'transferredInAfterRestartCount',
      0,
    ),
    'unreadable_or_malformed_source_fact_as_absent': (
      'offeredNotEligibleCount',
      0,
    ),
  };
  for (final name in sharingRestartMutations.keys) {
    test('case61 mutation witness $name', () async {
      if (notRun()) return;
      final driver = AndroidSharingRestartGoldenDriver();
      addTearDown(driver.dispose);
      await driver.reset(const {});
      final result = await driver.measureMutationWitness(name);
      final (key, expected) = observations[name]!;
      expect(result[key], expected, reason: '$name $result');
    }, timeout: const Timeout(Duration(minutes: 6)));
  }
}
