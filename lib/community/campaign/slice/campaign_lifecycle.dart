// #23 B 소비 (정본 §7 stopAndPrepareAccountChange, §3.4, §9).
//
// acquireStop → drain(관찰, 매번 새 requestId) → beginProtected → enterProtected →
// 실제 동작 → closeProtected → release. 반환된 Drained 값은 허가가 아니다.
library;

import 'dart:async';

import '../control/control_channel.dart';
import '../control/control_executor.dart' show UnitCleanupPending, permitClosedConfirmed, retryConfirmed;

enum ProtectedKind { communityPrepare, personalDestructive, dbReset }

class LifecycleResult<T> {
  LifecycleResult(this.status, [this.value, this.detail]);
  final String status; // Done | Busy | Timeout | NotAllowed | Denied | Lost | CleanupPending
  final T? value;
  final String? detail;
}

/// #23의 기존 admission/file gate + 소유권 검증 범위. gate를 잡은 채 [inner]를 실행하고
/// 그 결과를 돌려준다. 거절이면 [inner]를 실행하지 않고 null. 반환 뒤 gate를 놓는다.
typedef ExistingAdmissionScope = Future<R?> Function<R>(Future<R> Function() inner);

class CampaignLifecycle {
  CampaignLifecycle(this.client, {this.ttlMs = 60000});
  final CampaignControlClient client;
  final int ttlMs;

  String _kind(ProtectedKind k) => switch (k) {
    ProtectedKind.communityPrepare => 'community_prepare',
    ProtectedKind.personalDestructive => 'personal_destructive',
    ProtectedKind.dbReset => 'db_reset',
  };

  /// [body]는 실제 외부 로컬 동작이며 그 Future가 settled 된 뒤에만 Close한다.
  /// [withExistingAdmission]은 #23의 기존 admission/file gate + 소유권 검증 범위(주입).
  /// personalDestructive에서는 필수다(없으면 NotAllowed/existing_admission_required).
  /// beginProtected~body~closeProtected 전체가 그 범위 안에서 실행된다(body 동안 gate 보유).
  Future<LifecycleResult<T>> stopAndPrepare<T>({
    required String ownerId,
    required ProtectedKind kind,
    required String dbUuid,
    required Future<T> Function() body,
    ExistingAdmissionScope? withExistingAdmission,
    Duration drainTimeout = const Duration(seconds: 5),
    Duration pollEvery = const Duration(milliseconds: 20),
    DateTime Function()? now,
  }) async {
    final clock = now ?? DateTime.now;
    // 개인 자료 파괴는 #23의 기존 admission/file gate 소유권 증거가 있어야 한다. 누락(null)은
    // 증거가 아니다: native를 건드리기 전에 거절하고 body를 실행하지 않는다.
    if (kind == ProtectedKind.personalDestructive && withExistingAdmission == null) {
      return LifecycleResult('NotAllowed', null, 'existing_admission_required');
    }
    final stop = await client.acquireStop(ownerId: ownerId, ttlMs: ttlMs);
    if (stop.code != 'Held') return LifecycleResult('Busy', null, stop.code);
    final barrier = stop.data['barrierId'] as String;
    final gen = stop.data['generation'] as int;
    try {
      final deadline = clock().add(drainTimeout);
      String code = 'Timeout';
      while (true) {
        final d = await client.drain(barrierId: barrier, ownerId: ownerId, generation: gen);
        code = d.code;
        if (code == 'Drained' || code == 'DrainedFenced' || code == 'NotHeld') break;
        if (!clock().isBefore(deadline)) break;
        await Future<void>.delayed(pollEvery);
      }
      final okDrain = kind == ProtectedKind.communityPrepare
          ? (code == 'Drained' || code == 'DrainedFenced')
          : code == 'Drained';
      if (!okDrain) return LifecycleResult(code == 'NotHeld' ? 'Lost' : 'Timeout', null, code);
      Future<LifecycleResult<T>> protectedPart() async {
        final p = await client.beginProtected(
          barrierId: barrier, ownerId: ownerId, generation: gen,
          dbUuid: dbUuid, kind: _kind(kind),
        );
        if (p.code != 'Granted') return LifecycleResult('Denied', null, p.code);
        final permit = p.data['permitId'] as String;
        // Closed가 확인될 때까지 재시도한다(Busy·예외는 성공 아님). 못 닫으면 숨기지 않는다.
        Future<Object?> closePermit() => retryConfirmed(
            () async => (await client.closeProtected(permit)).toRes(), permitClosedConfirmed);
        final ControlReply e;
        try {
          e = await client.enterProtected(permit);
        } catch (_) {
          // 입장 결과 불명: 미진입 grant는 native가 만료/release에서 닫는다. InUse일 수 있으므로
          // closeProtected로 닫지 않고 의무를 보존해 알린다.
          return LifecycleResult('CleanupPending', null, permit);
        }
        if (!e.grant) {
          // 최초 실행권이 아니다: native가 거절하며 Closed로 처리했거나(Denied), 다른 실행이 이미
          // 들어와 있다(AlreadyEntered/InUse). 후자는 **관찰**일 뿐 미사용 permit이 아니므로 우리가
          // 닫지 않는다 — 그 실행의 실제 종료 뒤 그 호출이 Close한다.
          return LifecycleResult('Denied', null, e.code);
        }
        final actual = Future<T>.sync(body);
        try {
          return LifecycleResult('Done', await actual);
        } finally {
          try {
            await actual.then<void>((_) {}, onError: (_) {});
          } catch (_) {}
          final err = await closePermit();
          if (err != null) throw UnitCleanupPending(permit, err);
        }
      }

      Future<LifecycleResult<T>> guarded() async {
        try {
          return await protectedPart();
        } on UnitCleanupPending catch (e) {
          // 보호 permit을 닫지 못했다: 동작 결과를 완료로 위장하지 않고 의무를 알린다.
          return LifecycleResult('CleanupPending', null, e.handle);
        }
      }

      if (withExistingAdmission == null) return await guarded();
      final scoped = await withExistingAdmission<LifecycleResult<T>>(guarded);
      return scoped ?? LifecycleResult('NotAllowed', null, 'existing_gate');
    } finally {
      // 열린 보호 permit이 있으면 native가 release를 거절한다 (다음 관찰/복구 대상).
      try {
        await client.releaseStop(barrierId: barrier, ownerId: ownerId, generation: gen);
      } catch (_) {}
    }
  }
}
