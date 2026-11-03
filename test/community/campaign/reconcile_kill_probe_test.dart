// M1d **실제 프로세스 강제 종료** probe: 별도 flutter_tester 프로세스가 정착 tx의
// commit 직전/직후에 SIGKILL로 죽고, 부모가 같은 파일 DB를 다시 열어 상태를 확인한다.
// (예외 rollback·정상 close/reopen 시험과 구분한다.)
import '../../support/algorithm_sql_runner.dart';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/campaign_store.dart';
import 'package:safetyreport/community/campaign/manifest.dart';
import 'package:safetyreport/community/campaign/reconcile_model.dart';
import 'package:safetyreport/community/campaign/reconcile_gc.dart';
import 'package:safetyreport/community/campaign/reconcile_rec_store.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/client.dart' show V3Failure;

import 'reconcile_gc_fixture.dart';
import 'reconcile_test_support.dart';

String? _flutterBin() {
  final candidates = [
    Platform.environment['M1D_FLUTTER'],
    if (Platform.environment['FLUTTER_ROOT'] != null)
      '${Platform.environment['FLUTTER_ROOT']}/bin/flutter',
    '/home/better0101/development/flutter-3.47.5/bin/flutter',
  ];
  for (final c in candidates) {
    if (c != null && File(c).existsSync()) return c;
  }
  return null;
}

void main() {
  final flutter = _flutterBin();
  late Harness h;
  late CampaignManifestFix fix;
  final items = [item(1), item(2)];
  late String rid;

  setUp(() async {
    h = await gcHarness();
    fix = await h.start(items: items);
    // 요청을 보낸 상태(K=sent)로 만들어 두고 DB를 닫는다.
    h.transport.handler = (b) async =>
        throw const V3Failure('ingest_paused', retryable: true);
    await h.step();
    rid = h.transport.bodies.single['request_id'] as String;
    await h.db.close();
  });
  tearDown(() async {
    await h.dir.delete(recursive: true);
  });

  Future<({int code, String mark})> runChild(String mode) async {
    final mark = File('${h.dir.path}/mark.txt');
    final args = jsonEncode({
      'attempt': 1,
      'rid': rid,
      'now_ms': h.clock.millisecondsSinceEpoch,
      'response': h.accountComplete(fix, device: h.deviceComplete(fix, items)),
    });
    final p = await Process.run(
      flutter!,
      [
        'test',
        'test/community/campaign/reconcile_kill_child_test.dart',
        '--plain-name',
        'writer',
      ],
      environment: {
        'M1D_KILL_MODE': mode,
        'M1D_KILL_DB': h.path,
        'M1D_KILL_ARGS': args,
        'M1D_KILL_MARK': mark.path,
      },
      workingDirectory: Directory.current.path,
    );
    return (
      code: p.exitCode,
      mark: mark.existsSync() ? mark.readAsStringSync() : '',
    );
  }

  test(
    'commit 직전 SIGKILL: 정착 전부 미반영 → 재오픈 뒤 같은 rid 재전송으로 정착',
    () async {
      final r = await runChild('before');
      expect(
        r.mark,
        'reached:before_commit',
        reason: '자식이 commit 직전까지 도달해야 한다',
      );
      expect(r.code, isNot(0), reason: '자식은 SIGKILL로 죽었다');
      await h.open();
      final rec = RecStore(h.db);
      final run = keyOf().stableId;
      expect(await rec.get(run, 1, 'cert:account'), isNull);
      expect(await rec.get(run, 1, 'scope:account'), isNull);
      expect((await rec.readRequest(run, 1, rid))!.phase, KPhase.sent);
      expect(
        (await h.store.loadRun(keyOf()))!.state,
        isNot(CampaignStates.complete),
      );
      expect((await rec.readGc()).reqGen, 0);
      // 같은 요청이 그대로 재전송되어 정상 정착
      h.transport.handler = (b) async =>
          h.accountComplete(fix, device: h.deviceComplete(fix, items));
      h.clock = h.clock.add(const Duration(minutes: 6));
      final step = await h.step();
      expect((step as StepSettled).terminal, isTrue);
      expect(h.transport.bodies.last['request_id'], rid);
    },
    skip: flutter == null ? 'flutter 바이너리를 찾지 못했다(판정불가)' : false,
    timeout: const Timeout(Duration(minutes: 4)),
  );

  test(
    'commit 직후 SIGKILL: 정착 전부 반영(terminal·cert·GC 신호 함께) → 재응답은 LateIgnore',
    () async {
      final r = await runChild('after');
      expect(r.mark, startsWith('reached:after_commit'), reason: r.mark);
      expect(r.code, isNot(0));
      await h.open();
      final rec = RecStore(h.db);
      final run = keyOf().stableId;
      expect((await h.store.loadRun(keyOf()))!.state, CampaignStates.complete);
      expect(await rec.get(run, 1, 'cert:account'), isNotNull);
      expect(await rec.get(run, 1, 'cert:device'), isNotNull);
      expect((await rec.readRequest(run, 1, rid))!.phase, KPhase.settled);
      final gc = await rec.readGc();
      expect(gc.reqGen, 1); // terminal과 같은 tx의 GC 신호
      // 같은 응답 재도착 → terminal이라 아무것도 바꾸지 않는다
      h.transport.handler = (b) async => h.accountComplete(fix);
      expect(await h.step(), isA<StepIdle>());
      expect(h.transport.calls, 1);
    },
    skip: flutter == null ? 'flutter 바이너리를 찾지 못했다(판정불가)' : false,
    timeout: const Timeout(Duration(minutes: 4)),
  );

  test(
    'GC 삭제 tx commit 직전 SIGKILL: qevidence·삭제 전부 미반영(raw 보존) → 재실행 시 정상 삭제',
    () async {
      // 준비(부모): 격리 K + 해결 증거(GR-C) + gcres 기록 + reopen 카운터 + 14일 경과 시각.
      await h.dispose();
      h = await gcHarness();
      final sc = v3StateScope(
        owner: accountId,
        dataset: 'd' * 64,
        local: gcLocalId,
      );
      await SqlV3State(h.db, sc).initialize();
      final gitems = [gcItem()];
      await h.start(items: gitems);
      await gcEvidence(h, gitems);
      await gcQuarantine(h.db, scope: sc);
      final gcP = ReconcileGc(
      writeRunner: algorithmSqlRunner((h.store).db),
        executionGuard: const GcTestGuard(),
        challengePolicy: GcChallengePolicy.disabled,
        store: h.store,
        clock: () => h.clock,
      );
      await gcP.recordReopen();
      final rr0 = await gcP.gcStep(); // gcres 기록
      expect(rr0.recorded, 1);
      await gcP.recordReopen();
      final later = h.clock.add(const Duration(days: 15));
      await h.db.close();

      final mark = File('${h.dir.path}/gcmark.txt');
      final p = await Process.run(
        flutter!,
        [
          'test',
          'test/community/campaign/reconcile_kill_child_test.dart',
          '--plain-name',
          'gc writer',
        ],
        environment: {
          'M1D_KILL_MODE': 'gc',
          'M1D_KILL_DB': h.path,
          'M1D_KILL_ARGS': jsonEncode({'now_ms': later.millisecondsSinceEpoch}),
          'M1D_KILL_MARK': mark.path,
        },
        workingDirectory: Directory.current.path,
      );
      expect(
        mark.existsSync() ? mark.readAsStringSync() : '',
        'reached:gc_before_commit',
      );
      expect(p.exitCode, isNot(0));

      await h.open();
      Future<bool> has(String k) async => (await h.db.query(
        'v3_client_state',
        where: 'scope=? AND key=?',
        whereArgs: [sc, k],
      )).isNotEmpty;
      expect(await has('qbatch:$gcK1'), isTrue);
      expect(await has('qack:$gcK1'), isTrue);
      expect(await has('qevidence:$gcK1'), isFalse); // 선삽입도 함께 롤백
      expect(await has('gcres:$gcK1'), isTrue);
      // 재실행(시간 경과)하면 정상 삭제
      final gcAfter = ReconcileGc(
      writeRunner: algorithmSqlRunner((h.store).db),
        executionGuard: const GcTestGuard(),
        challengePolicy: GcChallengePolicy.disabled,
        store: h.store,
        clock: () => later,
      );
      final r = await gcAfter.gcStep();
      expect(r.deleted, 1);
      expect(await has('qbatch:$gcK1'), isFalse);
      expect(await has('qevidence:$gcK1'), isTrue);
      expect(await has('quarantined:$gcK1'), isTrue);
    },
    skip: flutter == null ? 'flutter 바이너리를 찾지 못했다(판정불가)' : false,
    timeout: const Timeout(Duration(minutes: 4)),
  );
}
