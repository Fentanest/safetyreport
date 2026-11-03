import '../../support/algorithm_sql_runner.dart';
import '../../support/campaign_sql_fixture.dart';
import 'reconcile_gc_fixture.dart';
// M1d 프로세스 kill probe의 **자식(writer)** 쪽. 일반 실행에서는 skip된다.
// 부모 시험(reconcile_kill_probe_test)이 환경 변수를 주고 `flutter test`로 띄운다.
//   M1D_KILL_MODE   before | after   (commit 직전 / commit 직후 SIGKILL)
//   M1D_KILL_DB     file DB 경로
//   M1D_KILL_ARGS   JSON {attempt, rid, response(Map)}
//   M1D_KILL_MARK   도달 표지 파일 경로
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/reconcile_finalize.dart';
import 'package:safetyreport/community/campaign/reconcile_gc.dart';
import 'package:safetyreport/community/campaign/reconcile_model.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'reconcile_test_support.dart';

void main() {
  testLocalId = gcLocalId;
  final mode = Platform.environment['M1D_KILL_MODE'];
  test(
    'gc writer: 삭제 tx의 commit 직전에 SIGKILL',
    () async {
      sqfliteFfiInit();
      final db = await databaseFactoryFfi.openDatabase(
        Platform.environment['M1D_KILL_DB']!,
      );
      final args =
          jsonDecode(Platform.environment['M1D_KILL_ARGS']!)
              as Map<String, Object?>;
      final mark = File(Platform.environment['M1D_KILL_MARK']!);
      final gc = ReconcileGc(
      writeRunner: algorithmSqlRunner((campaignSqlFixture(db)).db),
        executionGuard: const GcTestGuard(),
        challengePolicy: GcChallengePolicy.disabled,
        store: campaignSqlFixture(db),
        clock: () => DateTime.fromMillisecondsSinceEpoch(
          args['now_ms'] as int,
          isUtc: true,
        ),
        testBeforeCommit: () {
          mark.writeAsStringSync('reached:gc_before_commit');
          Process.killPid(pid, ProcessSignal.sigkill);
        },
      );
      await gc.gcStep();
      mark.writeAsStringSync('finished_without_kill');
    },
    skip: mode == 'gc' ? false : 'parent probe only',
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'writer: 정착 tx를 실행하고 지정 지점에서 자기 자신을 SIGKILL',
    () async {
      sqfliteFfiInit();
      final db = await databaseFactoryFfi.openDatabase(
        Platform.environment['M1D_KILL_DB']!,
      );
      final store = campaignSqlFixture(db);
      final args =
          jsonDecode(Platform.environment['M1D_KILL_ARGS']!)
              as Map<String, Object?>;
      final mark = File(Platform.environment['M1D_KILL_MARK']!);
      void killSelf(String where) {
        mark.writeAsStringSync('reached:$where');
        Process.killPid(pid, ProcessSignal.sigkill);
      }

      final settler = ReconcileSettler(
        writeRunner: algorithmSqlRunner((store).db),
        store: store,
        key: keyOf(),
        leaseToken: owner,
        guard: const AlwaysValidGuard(),
        scopeFence: (tx, wc) async => true,
        clock: () => DateTime.fromMillisecondsSinceEpoch(
          args['now_ms'] as int,
          isUtc: true,
        ),
        testBeforeCommit: mode == 'before'
            ? () => killSelf('before_commit')
            : null,
      );
      final out = await settler.settle(
        ResponseCtx(
          attempt: args['attempt'] as int,
          requestId: args['rid'] as String,
        ),
        (args['response'] as Map).cast<String, Object?>(),
      );
      if (mode == 'after') killSelf('after_commit:${out.kind.name}');
      mark.writeAsStringSync('finished_without_kill:${out.kind.name}');
    },
    skip: (mode == 'before' || mode == 'after') ? false : 'parent probe only',
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
