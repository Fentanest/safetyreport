// D221 D2 skeleton (RECOVERY-PLAN v2 §3.2). NOT a golden PASS: the full android dart_native golden run is added
// with the D2 executor once native's control-only recovery path (K1a/K1b) is in this tree; until then every
// action listed with a gap throws NOT_IMPLEMENTED. This file checks only:
//  1. the driver's action table is exactly the contract's android dart_native recovery actions (46–56), so a
//     contract action cannot go missing or be invented;
//  2. a gap action is refused as NOT_IMPLEMENTED, never answered;
//  3. the one real handler (case 46 step 1) builds a bound ledger through the product bootstrap in an actual
//     host process, writes both auxiliary faults into that original family, and measures continuity from the
//     files (the golden expect value is not used by the driver).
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

  test('the action table is exactly the contract recovery actions (46–56)', () {
    expect(recovery.map((s) => s['caseId']), [46, 47, 49, 50, 52, 53, 54, 56]);
    final actions = {
      for (final s in recovery)
        for (final step in s['steps'] as List) (step as Map)['action'],
    };
    expect(recoveryGoldenActions.keys.toSet(), actions);
  });

  test('a gap action is NOT_IMPLEMENTED, never answered', () async {
    final driver = AndroidRecoveryGoldenDriver();
    addTearDown(driver.dispose);
    await driver.reset(const {});
    await expectLater(
      driver.act('recovery_inject_source_fault_matrix', const {}),
      throwsA(
        isA<ControlV2GoldenNotImplemented>().having(
          (e) => e.reason,
          'reason',
          RecoveryGoldenGap.nativeRecoveryPath,
        ),
      ),
    );
  });

  test(
    'case 46 step 1 on the actual host: both faults land, continuity measured readable',
    () async {
      final step =
          (recovery.firstWhere((s) => s['caseId'] == 46)['steps'] as List).first
              as Map;
      final driver = AndroidRecoveryGoldenDriver();
      addTearDown(driver.dispose);
      await driver.reset(const {});
      final reply = await driver.act(
        step['action'] as String,
        (step['args'] as Map).cast<String, dynamic>(),
      );
      expect(reply, {'originalContinuityReadable': true});
      // The faults are really in the original family (measured independently of the driver's reply).
      final db = await databaseFactoryFfi.openDatabase(
        driver.controlFile.path,
        options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
      );
      try {
        // A corrupt root page makes quick_check either report or throw "malformed" (the probe's two paths).
        Object? check;
        try {
          check = (await db.rawQuery('PRAGMA quick_check')).first.values.single;
        } on DatabaseException catch (error) {
          check = '$error'.contains('malformed') ? 'malformed' : error;
        }
        expect(check, isNot('ok'));
        expect(check, isNot(isA<DatabaseException>()));
        final broken = await db.rawQuery(
          "SELECT body FROM barrier WHERE id='d221-golden'",
        );
        expect(broken.single['body'], '{broken');
      } finally {
        await db.close();
      }
    },
  );

  test(
    'case 46 on the actual host: product bootstrap recovers the control-only family (§3.3-1)',
    () async {
      final steps =
          (recovery.firstWhere((s) => s['caseId'] == 46)['steps'] as List)
              .cast<Map>();
      final driver = AndroidRecoveryGoldenDriver();
      addTearDown(driver.dispose);
      await driver.reset(const {});
      for (final step in steps) {
        final actual = await driver.act(
          step['action'] as String,
          (step['args'] as Map).cast<String, dynamic>(),
        );
        for (final expected in (step['expect'] as Map).entries) {
          expect(
            actual[expected.key],
            expected.value,
            reason: '${step['action']} / ${expected.key} (actual=$actual)',
          );
        }
      }
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
