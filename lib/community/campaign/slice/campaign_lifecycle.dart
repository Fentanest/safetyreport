// #23 B 소비 (정본 §7 stopAndPrepareAccountChange, §3.4, §9).
//
// acquireStop → drain(관찰, 매번 새 requestId) → beginProtected → enterProtected →
// 실제 동작 → closeProtected → release. 반환된 Drained 값은 허가가 아니다.
library;

import 'dart:async';

import '../control/control_channel.dart';

enum ProtectedKind { communityPrepare, personalDestructive, dbReset }

class LifecycleResult<T> {
  LifecycleResult(this.status, [this.value, this.detail]);
  final String status; // Done | Busy | Timeout | NotAllowed | Denied | Lost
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
        final e = await client.enterProtected(permit);
        if (!e.grant) {
          await client.closeProtected(permit);
          return LifecycleResult('Denied', null, e.code);
        }
        final actual = Future<T>.sync(body);
        try {
          return LifecycleResult('Done', await actual);
        } finally {
          try {
            await actual.then<void>((_) {}, onError: (_) {});
          } catch (_) {}
          await client.closeProtected(permit);
        }
      }

      if (withExistingAdmission == null) return await protectedPart();
      final scoped = await withExistingAdmission<LifecycleResult<T>>(protectedPart);
      return scoped ?? LifecycleResult('NotAllowed', null, 'existing_gate');
    } finally {
      // 열린 보호 permit이 있으면 native가 release를 거절한다 (다음 관찰/복구 대상).
      try {
        await client.releaseStop(barrierId: barrier, ownerId: ownerId, generation: gen);
      } catch (_) {}
    }
  }
}
