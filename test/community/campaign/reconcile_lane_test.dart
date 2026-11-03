// M1d 제품 진입 runReconcileStep: D54 UploadPause는 어떤 I/O도 하기 전에 반환한다.
import 'dart:typed_data';
import 'package:safetyreport/community/community_store.dart';
import '../../support/algorithm_sql_runner.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/reconcile_lane.dart';
import 'package:safetyreport/community/campaign/reconcile_model.dart';

import 'reconcile_test_support.dart';

void main() {
  test('uploadPause: 세션 발급·store 열기·HTTP 0, WaitExternal(upload_resume)', () async {
    var sessionCalls = 0, signCalls = 0, fenceCalls = 0, currentCalls = 0;
    final h = await Harness.create();
    addTearDown(h.dispose);
    final r = await runReconcileStep(
      store: CommunityStore.attached(h.db),
      writeRunner: algorithmSqlRunner(h.db),
      key: keyOf(),
      expectedAttemptSeq: 1,
      leaseToken: owner,
      runId: runId,
      uploadPause: true,
      sessionFactory: () async {
        sessionCalls++;
        throw StateError('must not be called');
      },
      sign: (Uint8List b) async {
        signCalls++;
        return Uint8List(0);
      },
      scopeFence: (tx, wc) async {
        fenceCalls++;
        return true;
      },
      current: () async {
        currentCalls++;
        return true;
      },
    );
    expect(r, isA<StepWaitExternal>());
    expect((r as StepWaitExternal).reason, 'upload_resume');
    expect([sessionCalls, signCalls, fenceCalls, currentCalls], [0, 0, 0, 0]);
  });
}
