// D221 D2 (RECOVERY-PLAN v2 §3.2): the android `dart_native` golden cases 46–56 of the control-only recovery,
// executed through product entry points on the actual recovery host (AndroidRecoveryGoldenDriver).
// Same convention as the int14 runner (dart_optlink_control_integration.dart): one test per case named
// `caseNN <scenario>`; a step with no actual executor FAILS as NOT_IMPLEMENTED (총괄 결정 2026-11-17: never a skip or a
// pass, everything passes before release) with what it waits for and the missing
// piece named, after every earlier step of that case was asserted — a skip is never a PASS. Unlike int14, every
// expected value is read from contracts/campaign-control-v2/golden-transitions.json and compared here; the
// driver never sees it. Without the host the cases report NOT_RUN.
//
// D274 D2+ (E9): case 50 step 2 runs under its android stepAssignments marker (no original exchange workflow,
// existing expected values only), and the dart_native supplement `case57-receipt-sources` runs the four
// receipt-sourced case 57 faults. A supplement variant without an actual construction throws NOT_IMPLEMENTED and
// FAILS (it is never skipped or counted as a pass). Case 61 is in dart_sharing_restart_golden_test.dart.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../support/control_v2_golden_driver.dart';
import '../../support/recovery_golden_driver.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(sqfliteFfiInit);

  final scenarios =
      (loadControlV2Asset('golden-transitions.json')['scenarios'] as List)
          .cast<Map<String, dynamic>>();
  final recovery = [
    for (final s in scenarios)
      if (s['executor'] == 'dart_native' &&
          (s['caseId'] as int) >= 46 &&
          (s['caseId'] as int) <= 56 &&
          (s['platforms'] as Map)['android']['mode'] == 'runtime')
        s,
  ];
  Map<String, dynamic> scenario(int id) =>
      recovery.firstWhere((s) => s['caseId'] == id);

  bool notRun() {
    final host = Platform.environment['SR_CONTROL_RECOVERY_HOST'];
    if (host != null && File(host).existsSync()) return false;
    markTestSkipped(
      'NOT_RUN: SR_CONTROL_RECOVERY_HOST must name the actual recovery host',
    );
    return true;
  }

  final trace = Platform.environment['D221_GOLDEN_TRACE'] == '1';
  void expectGolden(Map<String, Object?> actual, Map expected, String where) {
    // ignore: avoid_print
    if (trace) print('MEASURED $where: $actual');
    for (final e in expected.entries) {
      expect(
        actual[e.key],
        e.value,
        reason: '$where / ${e.key} (actual=$actual)',
      );
    }
  }

  test('the action table is exactly the contract recovery actions (46–56)', () {
    expect(recovery.map((s) => s['caseId']), [46, 47, 49, 50, 52, 53, 54, 56]);
    final actions = {
      for (final s in recovery)
        for (final step in s['steps'] as List) (step as Map)['action'],
    };
    expect(recoveryGoldenActions.keys.toSet(), actions);
  });

  for (final s in recovery) {
    final id = s['caseId'] as int;
    test('case$id ${s['name']}', () async {
      if (notRun()) return;
      final driver = AndroidRecoveryGoldenDriver();
      addTearDown(driver.dispose);
      await driver.reset((s['seed'] as Map).cast<String, dynamic>());
      for (final step in (s['steps'] as List).cast<Map>()) {
        final action = step['action'] as String;
        final Map<String, Object?> actual;
        try {
          actual = await driver.act(
            action,
            (step['args'] as Map).cast<String, dynamic>(),
          );
        } on ControlV2GoldenNotImplemented catch (gap) {
          fail('$gap');
        }
        expectGolden(actual, step['expect'] as Map, 'case$id $action');
      }
    }, timeout: const Timeout(Duration(minutes: 20)));
  }

  // Case 54 step 2 on its own scenario: the case test above stops at step 1 (NOT_IMPLEMENTED, app-entry
  // harness), so the selected-phone phases are measured here against the same golden step.
  final step54 = (scenario(54)['steps'] as List).cast<Map>()[1];
  test('case54 step 2 ${step54['action']}', () async {
    if (notRun()) return;
    final driver = AndroidRecoveryGoldenDriver();
    addTearDown(driver.dispose);
    await driver.reset(const {});
    final actual = await driver.act(
      step54['action'] as String,
      (step54['args'] as Map).cast<String, dynamic>(),
    );
    expectGolden(actual, step54['expect'] as Map, 'case54 ${step54['action']}');
  }, timeout: const Timeout(Duration(minutes: 5)));

  // E9 (D274): the case 50 step-2 android marker this driver's handler implements. If the contract drops or
  // changes the marker (an actual exchange workflow exists), the handler no longer measures what the step asks.
  test(
    'case50 step 2 runs under the E9 android marker (no original exchange workflow, D274)',
    () {
      final marks =
          ((scenario(50)['platforms'] as Map)['android']
                  as Map)['stepAssignments']
              as List;
      final step2 = ((scenario(50)['steps'] as List)[1] as Map)['action'];
      expect(marks, hasLength(1));
      final mark = marks.single as Map;
      expect(mark['step'], 2);
      expect(mark['action'], step2);
      expect(mark['android'], 'no_original_exchange_workflow_D274');
      expect(recoveryGoldenActions[step2], isNull, reason: 'real handler');
    },
  );

  // E9 (D274): the dart_native supplement case57-receipt-sources (same expected values as case 57).
  final supplement57 =
      (loadControlV2Asset('golden-transitions.json')['executionSupplements']
              as List)
          .cast<Map>()
          .singleWhere((s) => s['id'] == 'case57-receipt-sources');
  final step57 = (supplement57['steps'] as List).cast<Map>().single;
  final faults57 = ((step57['args'] as Map)['faults'] as List).cast<String>();
  // 사용자 결정 D315 (2026-11-17): these two product defects ship unfixed in 2.7.6. The tests, their expected
  // values and constructions stay exactly as the contract asks and still FAIL when run; the label only marks the
  // failure so the release gate can count it apart (no counting mechanism exists in this repo — see report).
  const knownDefectD315 = {
    'external_receipt_only_restored',
    'old_prepared_backup_vs_activated',
  };
  // 총괄 결정 (D274-D2PLUS-3): the D315 tests carry the tag `known_defect_d315` (declared in dart_test.yaml) so a
  // release gate can run them apart (`--tags known_defect_d315`: every one must still FAIL) and keep them out of
  // the ordinary count (`--exclude-tags known_defect_d315`). Only tests that run a D315 variant are tagged.
  String label57(String where, Iterable<String> faults) =>
      faults.any(knownDefectD315.contains)
      ? '$where KNOWN_DEFECT(D315: ${faults.where(knownDefectD315.contains).join(',')})'
      : where;

  test('case57 supplement: assignment and action table match the contract', () {
    expect(supplement57['executor'], 'dart_native');
    expect(supplement57['android'], 'runtime');
    expect(supplement57['caseIds'], [57]);
    expect(AndroidRecoveryGoldenDriver.case57ReceiptActions.keys.toSet(), {
      for (final st in supplement57['steps'] as List) (st as Map)['action'],
    });
    expect(
      AndroidRecoveryGoldenDriver.case57ReceiptConstructions.keys.toSet(),
      faults57.toSet(),
    );
  });

  test(
    'case57-receipt-sources ${step57['action']}',
    () async {
      if (notRun()) return;
      final driver = AndroidRecoveryGoldenDriver();
      addTearDown(driver.dispose);
      await driver.reset(const {});
      final actual = await driver.act(
        step57['action'] as String,
        (step57['args'] as Map).cast<String, dynamic>(),
      );
      expectGolden(
        actual,
        step57['expect'] as Map,
        label57('case57-receipt-sources', faults57),
      );
    },
    timeout: const Timeout(Duration(minutes: 20)),
    tags: 'known_defect_d315',
  );

  for (final fault in faults57) {
    final name = 'case57-receipt-sources variant $fault';
    const timeout = Timeout(Duration(minutes: 5));
    Future<void> runVariant() async {
      if (notRun()) return;
      final driver = AndroidRecoveryGoldenDriver();
      addTearDown(driver.dispose);
      final actual = await driver.receiptSourceVariant(fault);
      expectGolden(
        actual,
        step57['expect'] as Map,
        label57('case57 $fault', [fault]),
      );
    }

    if (knownDefectD315.contains(fault)) {
      test(name, runVariant, timeout: timeout, tags: 'known_defect_d315');
    } else {
      test(name, runVariant, timeout: timeout);
    }
  }

  // case 47 per variant: each actual source fault on its own scenario, against the step's golden counts.
  final matrix = (scenario(47)['steps'] as List).single as Map;
  for (final fault
      in ((matrix['args'] as Map)['faults'] as List).cast<String>()) {
    test('case47 variant $fault', () async {
      if (notRun()) return;
      final driver = AndroidRecoveryGoldenDriver();
      addTearDown(driver.dispose);
      final Map<String, Object?> actual;
      try {
        actual = await driver.sourceFaultVariant(fault);
      } on ControlV2GoldenNotImplemented catch (gap) {
        fail(
          '$gap — '
          '${AndroidRecoveryGoldenDriver.unsupportedSourceFaults[fault]}',
        );
      }
      final want = Map.of(matrix['expect'] as Map)
        ..remove('testedVariantCount');
      expectGolden(actual, want, 'case47 $fault');
    }, timeout: const Timeout(Duration(minutes: 3)));
  }

  // case 56 step 2 per variant (and step 3 after the approval-commit cut), against the golden steps.
  final c56 = (scenario(56)['steps'] as List).cast<Map>();
  final change = c56[1], reenter = c56[2];
  for (final fault
      in ((change['args'] as Map)['faults'] as List).cast<String>()) {
    test('case56 variant $fault', () async {
      if (notRun()) return;
      final driver = AndroidRecoveryGoldenDriver();
      addTearDown(driver.dispose);
      final Map<String, Object?> actual;
      try {
        actual = await driver.sourceChangeVariant(fault);
      } on ControlV2GoldenNotImplemented catch (gap) {
        fail(
          '$gap — '
          '${AndroidRecoveryGoldenDriver.unsupportedSourceChanges[fault]}',
        );
      }
      expectGolden(actual, change['expect'] as Map, 'case56 $fault');
      if (fault == 'crash_between_approval_commits') {
        expect(
          actual['cutReached'],
          isTrue,
          reason: 'the host really halted at the seam',
        );
        final again = await driver.act(
          reenter['action'] as String,
          (reenter['args'] as Map).cast<String, dynamic>(),
        );
        expectGolden(
          again,
          reenter['expect'] as Map,
          'case56 ${reenter['action']}',
        );
      }
    }, timeout: const Timeout(Duration(minutes: 5)));
  }

  // ---- Plan §3.3 end to end (host, product entry points; requirements from the plan, not golden steps) ----
  group('plan §3.3', () {
    late AndroidRecoveryGoldenDriver driver;
    setUp(() => driver = AndroidRecoveryGoldenDriver());
    tearDown(() => driver.dispose());
    final want46 = (scenario(46)['steps'] as List).cast<Map>();

    for (final fault in [
      'resource_json_invalid',
      'auxiliary_sqlite_page_corrupt',
    ]) {
      test(
        '1. $fault alone: recovery approved, normal after 1, originals kept',
        () async {
          if (notRun()) return;
          final actual = await driver.endToEndRecovery([fault]);
          expectGolden(actual, want46[0]['expect'] as Map, '§3.3-1 $fault');
          expectGolden(actual, want46[1]['expect'] as Map, '§3.3-1 $fault');
        },
        timeout: const Timeout(Duration(minutes: 5)),
      );
    }

    test(
      '2. one independent record unreadable: no notice, restarts never approve, typed refusal',
      () async {
        if (notRun()) return;
        final actual = await driver.repeatedUnverifiable();
        if (trace) print('MEASURED §3.3-2: $actual'); // ignore: avoid_print
        expect(actual['approvalCount'], 0);
        expect(actual['noticeCount'], 0);
        expect(actual['originalBytesPreserved'], isTrue);
        expect(actual['outcomes'], everyElement('source_unreadable'));
      },
      timeout: const Timeout(Duration(minutes: 6)),
    );

    test(
      '4. engine lost after sourceVerified: same recovery rebinds and the new engine approves',
      () async {
        if (notRun()) return;
        final actual = await driver.engineLostAfterSourceVerified();
        if (trace) print('MEASURED §3.3-4: $actual'); // ignore: avoid_print
        expect(actual['detached'], isTrue);
        expect(actual['firstEngineStopped'], isTrue);
        expect(actual['sameRecovery'], isTrue);
        expect(actual['newBinding'], isTrue);
        expect(actual['approvalCount'], 1);
      },
      timeout: const Timeout(Duration(minutes: 5)),
    );

    test(
      '5. never-bound ledger with broken rows: no approval, originals kept, explained refusal',
      () async {
        if (notRun()) return;
        final actual = await driver.neverBoundControlOnly();
        if (trace) print('MEASURED §3.3-5: $actual'); // ignore: avoid_print
        expect(actual['approvalCount'], 0);
        expect(actual['originalBytesPreserved'], isTrue);
        expect(actual['outcome'], isNotNull);
      },
      timeout: const Timeout(Duration(minutes: 5)),
    );
  });

  test(
    'review P2-1: original pending finished, app killed before pendingResolved, next process continues',
    () async {
      if (notRun()) return;
      final driver = AndroidRecoveryGoldenDriver();
      addTearDown(driver.dispose);
      final actual = await driver.pendingFinishedThenKilled();
      if (trace) print('MEASURED P2-1: $actual'); // ignore: avoid_print
      expect(actual['pendingFinishedBeforeKill'], isTrue);
      expect(actual['firstSentPendingResolved'], isFalse);
      expect(actual['restartProgramKind'], 'auth_pending');
      expect(actual['sameProgramAsFirst'], isTrue);
      expect(actual['approvedAfterRestart'], isTrue);
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );
}
