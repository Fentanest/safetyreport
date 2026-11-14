// OPTLINK-CONTROL-INT14: the 14 `dart_native` contract cases run by the real
// Dart product transport against the actual Kotlin JSON-lines host.
//
// Explicit invocation, after the Kotlin owner builds the host:
// SR_CONTROL_V2_HOST=/absolute/launcher flutter test <this file>
//
// Rules (see .team/briefs/OPTLINK-CONTROL-INT14-muse.md):
// - Expected values come from contracts/campaign-control-v2/golden-transitions.json
//   and are asserted ONLY on the Dart side. The host receives action/args only.
// - Dart drives real public product APIs (ControlV2Transport typed v2 intents).
//   No fake gateway, no fake session, no weakened assertions.
// - Cases that cannot run at this baseline are markTestSkipped as
//   NOT_IMPLEMENTED/NOT_RUN with the missing piece named. Skips never count as PASS.
// - Capability/ticket/nonce/session material is never printed or logged.
//
// Without SR_CONTROL_V2_HOST the host-backed cases report NOT_RUN (skip) instead
// of failing, so a plain `flutter test` run stays green.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';

import '../../support/control_v2_int14_harness.dart';

const _consumer = '30000000-0000-4000-8000-000000000001';
const _database = '30000000-0000-4000-8000-000000000002';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Int14Host host;
  late ControlV2Transport transport;
  late Int14WireLog wire;

  Future<void> withHost(
    Future<void> Function() body,
  ) async {
    final executable = Platform.environment['SR_CONTROL_V2_HOST'];
    if (executable == null || !File(executable).existsSync()) {
      // NOTE: markTestSkipped does not abort the body here — return explicitly.
      markTestSkipped(
        'NOT_RUN: SR_CONTROL_V2_HOST가 실제 Kotlin v2 launcher를 가리켜야 함',
      );
      return;
    }
    host = await Int14Host.boot();
    wire = Int14WireLog();
    transport = ControlV2Transport(
      wire.wrap(host.process.invoke),
      newNonce: controlV2NewNonce,
    );
    try {
      await body();
    } finally {
      await host.close();
    }
  }

  ControlRequestIntent req(
    String method,
    Map<String, Object?> payload, {
    ControlV2Reducer? consume,
  }) => transport.intent(
    method: method,
    payload: payload,
    consumerOwner: _consumer,
    consume: consume ?? (_, _) => ControlConsumption.metadataRegistered,
  );

  Future<String> bootstrap() async {
    String? capability;
    await transport.execute(
      req(
        'beginBootstrap',
        {},
        consume: (_, result) {
          expect(result.code, 'Granted');
          capability = result.data['capability'] as String;
          return ControlConsumption.bootstrapOwned;
        },
      ),
    );
    await transport.execute(
      req('bootstrapDbVerified', {
        'capability': capability,
        'dbUuid': _database,
      }, consume: (_, result) {
        expect(result.code, 'Ready');
        return ControlConsumption.cleanupConfirmed;
      }),
    );
    return capability!;
  }

  Future<(String, int)> acquireHeldBarrier(String owner) async {
    String? barrier;
    int? generation;
    await transport.execute(
      req('acquireStop', {'ownerId': owner, 'ttlMs': 60000},
          consume: (_, result) {
        expect(result.code, 'Held');
        barrier = result.data['barrierId'] as String;
        generation = result.data['generation'] as int;
        return ControlConsumption.metadataRegistered;
      }),
    );
    await transport.execute(
      req('drain', {
        'barrierId': barrier,
        'ownerId': owner,
        'generation': generation,
      }, consume: (_, result) {
        expect(result.code, 'Drained');
        return ControlConsumption.metadataRegistered;
      }),
    );
    return (barrier!, generation!);
  }

  Future<int> settleAccepted() async =>
      Int14Host.laneCursors(await host.snapshot(), 'settle')['acceptedThrough']!;

  test('case17 release_stop_reply_loss_retains_original_cleanup', () async {
    await withHost(() async {
      int14GoldenExpects(17);
    await bootstrap();
    final (barrier, generation) = await acquireHeldBarrier('int14-case17');
    final before = await settleAccepted();
    const owner = 'int14-case17';

    final release = req('releaseStop', {
      'barrierId': barrier,
      'ownerId': owner,
      'generation': generation,
    }, consume: (_, _) => ControlConsumption.cleanupConfirmed);
    // The lane sequence (and request id) is issued by the first attempt even
    // when its reply is lost afterwards.
    expect(release.requestId, isNull);

    // Real delivery loss AFTER the native commit.
    host.process.dropReply = 'executeRequest';
    await expectLater(transport.execute(release), throwsStateError);
    expect(host.process.dropReply, isNull,
        reason: 'one-shot drop must be consumed');
    final firstRequestId = release.requestId;
    expect(firstRequestId, isNotNull);

    // Retry is the SAME logical intent: no new request id is minted.
    await transport.execute(release);
    expect(release.retired, isTrue);
    expect(release.requestId, firstRequestId,
        reason: 'golden newIntentOnRetry: 0');

    // Exactly one native release execution (golden releaseLogicalRequestCount: 1).
    expect(await settleAccepted(), before + 1);
    // No leftover barrier, receipts, heads or bodies (barrier/bodyCount: 0).
    int14ExpectNoLeftoverWork(await host.counts());
    // No pending Dart intent (pendingCleanupCount: 0).
    expect(transport.pendingCount, 0);
    });
  });

  test('case18 release_stop_failure_is_pending_not_swallowed', () async {
    await withHost(() async {
      int14GoldenExpects(18);
    await bootstrap();
    final (barrier, generation) = await acquireHeldBarrier('int14-case18');
    final before = await settleAccepted();
    const owner = 'int14-case18';

    // Arm a real storage rollback on the next releaseStop receipt.
    final armed = await host.process.command({
      'op': 'inject_tx_failure',
      'businessMethod': 'releaseStop',
      'point': 'before_receipt',
    });
    expect(armed['ok'], true);

    final release = req('releaseStop', {
      'barrierId': barrier,
      'ownerId': owner,
      'generation': generation,
    }, consume: (_, _) => ControlConsumption.cleanupConfirmed);

    // The failure surfaces as an error — it is not swallowed into a release.
    await expectLater(
      transport.execute(release),
      throwsA(isA<ControlV2NativeError>()),
    );
    final firstRequestId = release.requestId;
    expect(firstRequestId, isNotNull);
    expect(release.retired, isFalse,
        reason: 'failed release stays pending, not confirmed');

    // Pending, not collected, not falsely released (golden mid-step expects).
    expect(transport.pendingCount, 1);
    expect(Int14Host.intField(await host.snapshot(), 'rootCount'), 1,
        reason: 'golden rootGcCount: 0');
    await transport.execute(
      req('drain', {
        'barrierId': barrier,
        'ownerId': owner,
        'generation': generation,
      }, consume: (_, result) {
        expect(result.code, 'Drained',
            reason: 'golden falseReleasedCount: 0 — barrier still held');
        return ControlConsumption.metadataRegistered;
      }),
    );

    // Retry is the SAME logical intent; the one-shot rollback is consumed.
    await transport.execute(release);
    expect(release.retired, isTrue);
    expect(release.requestId, firstRequestId,
        reason: 'golden newIntentOnRetry: 0');
    // Exactly one native release execution for this logical request
    // (golden releaseLogicalRequestCount: 1): the failed attempt rolled back
    // and the retry committed once. The wire reply shape of the retry
    // (replay-suppressed grant) is a transport detail; native lane truth is
    // the accepted cursor, which must advance by exactly one.
    expect(await settleAccepted(), before + 1);
    int14ExpectNoLeftoverWork(await host.counts());
    expect(transport.pendingCount, 0,
        reason: 'golden pendingCleanupCount: 0 after retry');
    });
  });

  for (final entry in const [
    (12, 'auth_write_100008_controls_bound_to_real_sql',
        'NOT_IMPLEMENTED: 실제 공유 쓰기 경로(NormalProductAuthority+실제 CommunityStore+AuthCommitFence)와 FLOW 공유 판정이 필요 — UPLOAD·Dart 담당 이행 대기'),
    (13, 'normal_short_roots_1000_leave_zero',
        'NOT_IMPLEMENTED: 정상 root 폐기의 실제 Dart 경로(prepareOwnedCompletion+finishOwnedScope, Dart 담당)가 필요 — 원시 end()만으로는 실제 폐기 경로를 타지 않음'),
    (15, 'unselected_phone_all_three_native_gates',
        'NOT_IMPLEMENTED: 실제 FLOW SharingStatusService의 미선택 판정 + lazy attach 배선 필요 (FLOW 갈래 소유)'),
    (16, 'auth_preparation_does_not_require_active_consent',
        'NOT_IMPLEMENTED: 실제 FLOW 서비스의 mayQueryServer/isSharingActive 구분 + typed-v2 위 auth 준비 제품 경로 필요 (Dart 담당 이행 대기)'),
    (19, 'actual_sql_child_raw_future_and_finalizer_delay_gc',
        'NOT_IMPLEMENTED: 소유 완료 수집기(prepareOwnedCompletion+related-source collector) 필요 — finish_transport가 finishOwnedScope이며 Dart API 미완료'),
    (21, 'original_revision_normal_writer_and_lock_order',
        'NOT_IMPLEMENTED: UPLOAD normal writer 실제 경로 + HTTP 구간(서버 없음) + 제품 client typed-v2 이행 필요 — host facade가 protocol-1을 받지 않음'),
    (22, 'closed_root_never_reopens_for_late_callback',
        'NOT_IMPLEMENTED: Dart prepareOwnedCompletion + transport.finishOwnedScope 필요 (Dart 담당). host는 finishOwnedScope 지원'),
    (24, 'owned_worker_session_then_real_completion_source',
        'NOT_IMPLEMENTED: Dart worker completion 배선(bindWorkerSession/collector/sendWorkerFinish 위임, Dart 담당) 필요'),
    (26, 'related_close_failure_never_mints_completion',
        'NOT_IMPLEMENTED: 수집기 sealed RelatedCloseResult 경로 + 레거시 void helper 정리 필요 (Dart 담당)'),
    (27, 'owned_completion_reply_loss_is_one_lifecycle',
        'NOT_IMPLEMENTED: 수집기 + transport.finishOwnedScope 동일 ID 재시도 필요 (Dart 담당)'),
    (28, 'never_attached_worker_has_zero_control_calls',
        'NOT_IMPLEMENTED: Dart worker 완료 배선의 NoControlScope 경로 필요 (Dart 담당). host worker.ready/finish facade는 준비됨'),
    (29, 'completion_barrier_orders_late_native_and_finalizer',
        'NOT_IMPLEMENTED: 수집기 + finishOwnedScope + barrier 순서 API 필요 (Dart 담당)'),
  ]) {
    test('case${entry.$1} ${entry.$2}', () {
      int14GoldenExpects(entry.$1);
      markTestSkipped(entry.$3);
    });
  }
}
