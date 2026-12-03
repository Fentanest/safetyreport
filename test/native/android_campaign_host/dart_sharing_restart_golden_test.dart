// Case 61 exercises the Android OWNER host and a disposable local server.
// Expected values stay in the runner and are compared with measured results.
//
// Verify builds the Android host. The two server tests also need the private
// map and auth sources, Supabase CLI and a disposable Docker stack, which
// verify.yml does not provision.
//
// Local reproduction: compose map cb13d6f with auth 5926b33 using map's
// scripts/integration/compose_supabase.mjs compose --auth <auth> --manifest
// <local-manifest> --out <stack>. In a copy of the map migration manifest set
// staging.project_id to sr-case61-integ-local, ports.api to 57721 and
// function_env.AUTH_JWT_ISSUER to http://127.0.0.1:57721/auth/v1. Use free
// private db, shadow and inspector ports. Start with supabase start --workdir
// <stack> and build the Android host with tool/build_native_control_hosts.sh all.
// From the mobile root:
//   SR_CASE61_STACK=<stack> SR_CONTROL_RECOVERY_HOST="$PWD/.agent-runs/control-recovery-host/campaign-recovery-host" \
//     flutter test --no-pub test/native/android_campaign_host/dart_sharing_restart_golden_test.dart \
//     --name 'restart_relink_takeover_and_reconcile|server deletion on local stack'
// Set SR_CASE61_SUPABASE to the CLI path if it is outside PATH. Stop the
// disposable project with supabase stop --workdir <stack> --no-backup.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../support/case61_local_stack.dart';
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

  test(
    'case61 evidence boundary marks server deletion halves NOT_RUN without the local stack',
    () async {
      final boundary = case61['evidenceBoundary'] as String;
      expect(boundary, contains('restart_relink_takeover_and_reconcile'));
      expect(
        boundary,
        contains('restart_offer_matrix_before_user_confirmation'),
      );
      expect(boundary, contains('NOT_RUN'));
      expect(boundary, contains('sr-case61-integ-local'));
      expect(boundary, contains('confirmDeletion'));
      final missing = Directory(
        '${Directory.systemTemp.path}/case61-missing-stack-${DateTime.now().microsecondsSinceEpoch}',
      );
      expect(missing.existsSync(), isFalse);
      await expectLater(
        deleteOnCase61Stack(stackDir: missing.path),
        throwsStateError,
        reason:
            'server deletion without the local stack must fail instead of passing quietly',
      );
    },
  );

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
        if (action == 'restart_relink_takeover_and_reconcile' &&
            !case61LocalStackAvailable()) {
          markTestSkipped(
            'NOT_RUN: SR_CASE61_STACK must point to the disposable sr-case61-integ-local Supabase stack',
          );
          return;
        }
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

    test(
      'restart_offer_matrix_before_user_confirmation server deletion on local stack',
      () async {
        if (notRun()) return;
        if (!case61LocalStackAvailable()) {
          markTestSkipped(
            'NOT_RUN: SR_CASE61_STACK must point to the disposable sr-case61-integ-local Supabase stack',
          );
          return;
        }
        final offerStep =
            (steps.cast<Map>()).singleWhere(
              (s) =>
                  s['action'] ==
                  'restart_offer_matrix_before_user_confirmation',
            );
        final deletionFirst =
            ((offerStep['args'] as Map)['deletionFirstStates'] as List)
                .cast<String>();
        final driver = AndroidSharingRestartGoldenDriver();
        addTearDown(driver.dispose);
        await driver.reset((case61['seed'] as Map).cast<String, dynamic>());
        final actual = await driver.offerMatrix(
          const [],
          const [],
          deletionFirst,
          includeServerDeletion: true,
        );
        final serverDeletionId = actual['serverDeletionId'];
        expect(serverDeletionId, isA<String>());
        expect(serverDeletionId as String, isNotEmpty);
        final expected = (offerStep['expect'] as Map).cast<String, dynamic>();
        for (final key in [
          'deletionPendingOfferedBeforeDeletionCount',
          'deletionPendingOfferedAfterDeletion',
          'requestRecordWriteBeforeConfirmCount',
          'cancelRecordWriteCount',
          'movedBeforeConfirmCount',
          'freshLedgerBeforeConfirmCount',
          'automaticRestartCount',
          'originalBytesChangedBeforeConfirmCount',
        ]) {
          expect(
            actual[key],
            expected[key],
            reason:
                'case61 restart_offer_matrix_before_user_confirmation server deletion / $key (actual=$actual)',
          );
        }
      },
      timeout: const Timeout(Duration(minutes: 20)),
    );

    test(
      'case61 offerMatrix with includeServerDeletion fails loudly without local stack',
      () async {
        if (notRun()) return;
        final missing = Directory(
          '${Directory.systemTemp.path}/case61-missing-stack-${DateTime.now().microsecondsSinceEpoch}',
        );
        expect(missing.existsSync(), isFalse);
        final driver = AndroidSharingRestartGoldenDriver();
        addTearDown(driver.dispose);
        await driver.reset(const {});
        await expectLater(
          driver.offerMatrix(
            const [],
            const [],
            const ['deletion_pending'],
            includeServerDeletion: true,
            case61StackDir: missing.path,
          ),
          throwsStateError,
          reason:
              'server deletion without the local stack must fail instead of passing quietly',
        );
      },
      timeout: const Timeout(Duration(minutes: 20)),
    );
  });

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
