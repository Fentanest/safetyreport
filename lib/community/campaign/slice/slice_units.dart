// 유닛 어댑터. M2는 이 저장소에 있어 직접 연결하고, M1c lane·M1d·M1e·GC는 소유 단위가
// 구현하므로 ClosureUnit으로 연결 지점만 둔다.
library;

import '../../catchup/catchup_model.dart';
import '../../auth/authorized_sql.dart';
import '../../catchup/catchup_v3.dart';
import '../control/control_executor.dart';
import '../control/control_types.dart';
import 'slice_runner.dart';

class ClosureUnit extends SliceUnit {
  ClosureUnit({
    required this.name,
    required this.runFn,
    required this.dueFn,
    this.gateFn,
    this.identityFn,
  });
  @override
  final String name;
  final Future<UnitRunResult> Function(
    SliceContext c,
    UnitFence fence,
    List<Future<Object?>> children,
  )
  runFn;
  final Future<OwnerDue> Function(SliceContext c) dueFn;
  final Future<bool> Function(SliceContext c)? gateFn;
  final String Function(SliceContext c)? identityFn;

  @override
  Future<bool> gateAllows(SliceContext c) async =>
      gateFn == null ? true : gateFn!(c);

  @override
  Future<UnitRunResult> run(
    SliceContext c,
    UnitFence f,
    List<Future<Object?>> ch,
  ) => runFn(c, f, ch);

  @override
  Future<OwnerDue> due(SliceContext c) => dueFn(c);

  @override
  String workIdentity(SliceContext c) =>
      identityFn == null ? 'w0' : identityFn!(c);
}

/// D54: UploadPause·알려진 서버 ingest pause 중에는 U-R caller를 호출하지 않는다
/// (WaitExternal(upload_resume)). campaign paused/completed/신호 null은 U-R을 막지 않는다.
class UploadPauseGate extends SliceUnit {
  UploadPauseGate(this.inner, this.isPaused);
  final SliceUnit inner;
  final Future<bool> Function() isPaused;

  @override
  String get name => inner.name;

  @override
  Future<Map<String, Object?>> authScope(SliceContext c) => inner.authScope(c);

  @override
  Future<bool> gateAllows(SliceContext c) async {
    if (await isPaused()) return false;
    return inner.gateAllows(c);
  }

  @override
  Future<UnitRunResult> run(
    SliceContext c,
    UnitFence f,
    List<Future<Object?>> ch,
  ) => inner.run(c, f, ch);

  @override
  Future<OwnerDue> due(SliceContext c) async {
    if (await isPaused()) {
      return const OwnerDue.noWake(); // 재개 원인은 upload-resume이 유지
    }
    return inner.due(c);
  }

  @override
  String workIdentity(SliceContext c) => inner.workIdentity(c);
}

/// U-M2: M2 v4 `CatchupEngine.run`을 한 slice 호출로 감싼다.
class M2Unit extends SliceUnit {
  M2Unit({
    required this.engine,
    required this.protocol,
    required this.directive,
    required this.verify,
  });
  final CatchupEngine engine;
  final Future<CatchupProtocol> Function() protocol;
  final Future<CatchupDirective?> Function() directive;
  final Future<bool> Function() verify;
  CatchupResult? last;

  @override
  String get name => 'U-M2';

  @override
  Future<Map<String, Object?>> authScope(SliceContext c) =>
      engine.requestedAuthScope();

  @override
  Future<bool> gateAllows(SliceContext c) async =>
      await protocol() == CatchupProtocol.v3;

  @override
  Future<UnitRunResult> run(
    SliceContext c,
    UnitFence f,
    List<Future<Object?>> ch,
  ) async {
    final session = c.authSession;
    final execution = c.execution;
    if (session == null ||
        execution == null ||
        c.auth == null ||
        !identical(session.ticket, c.auth) ||
        execution.identity.handle != f.handle ||
        execution.identity.dbUuid != f.dbUuid) {
      throw const StopOrLostScope('auth_fence_unavailable');
    }
    final r = await engine.run(
      protocol: CatchupProtocol.v3,
      directive: await directive(),
      verify: verify,
      ticket: c.auth,
      execution: execution,
      expectedDbUuid: f.dbUuid,
      write: <T>(ticket, action) {
        if (!identical(ticket, session.ticket)) {
          AuthSqlInvocation.deny(const AuthStale('foreign_auth_ticket'));
        }
        return session.write<T>(action);
      },
    );
    last = r;
    // X3(Link)는 이미 연결된 Pass에서도 지나가므로(L-d) 일을 했다는 표지가 아니다.
    final worked = r.trace.any(
      (t) => const ['X1', 'X2', 'X4', 'X5'].contains(t),
    );
    switch (r.outcome) {
      case CatchupOutcome.progressed:
      case CatchupOutcome.done:
        return const UnitRunResult(UnitResultKind.progress);
      case CatchupOutcome.yielded:
        if (r.reason == 'budget') {
          return const UnitRunResult(UnitResultKind.yieldProgress);
        }
        return worked
            ? const UnitRunResult(UnitResultKind.progress)
            : const UnitRunResult(UnitResultKind.waitExternal);
      case CatchupOutcome.wait:
        // 인증 세대/권한 상실은 모든 유닛에 공통이다: 남은 유닛을 더 실행하지 않는다.
        if (const {
          'stale_owner',
          'stale_auth',
          'write_denied',
          'auth_fence_unavailable',
          'auth_session_mismatch',
          'owner_unknown',
        }.contains(r.reason)) {
          final d = r.detail;
          if (r.reason == 'write_denied' &&
              d != null &&
              d.startsWith('db_mismatch|')) {
            final seen = d.substring('db_mismatch|'.length);
            throw StopOrLostScope.dbIdentity(
              observedDb: seen.isEmpty ? null : seen,
            );
          }
          throw StopOrLostScope(r.reason);
        }
        return const UnitRunResult(UnitResultKind.waitExternal);
      default:
        return const UnitRunResult(UnitResultKind.blocked);
    }
  }

  @override
  Future<OwnerDue> due(SliceContext c) async {
    // last(어댑터 메모리)는 로그/최적화용이다. 예약 정당성은 영속 상태에서 도출한다.
    return engine.ownerDue(
      directive: await directive(),
      sampleNowMs: c.sampleNowMs,
    );
  }
}

/// 네트워크를 쓰는 유닛(U-N·U-R·U-C.recv)의 gate: 업로드용 gate·잠금·pause를 통과해야 한다.
/// 로컬 유닛(U-C.local·U-G)에는 씌우지 않는다 (C0/C1/C5만).
class NetworkGatedUnit extends SliceUnit {
  NetworkGatedUnit(this.inner);
  final SliceUnit inner;

  @override
  String get name => inner.name;

  @override
  Future<Map<String, Object?>> authScope(SliceContext c) => inner.authScope(c);

  Future<bool> _ok(SliceContext c) async =>
      c.networkAllowed == null ? true : await c.networkAllowed!();

  @override
  Future<bool> gateAllows(SliceContext c) async {
    if (!await _ok(c)) return false;
    return inner.gateAllows(c);
  }

  @override
  Future<UnitRunResult> run(
    SliceContext c,
    UnitFence f,
    List<Future<Object?>> ch,
  ) => inner.run(c, f, ch);

  @override
  Future<OwnerDue> due(SliceContext c) async =>
      await _ok(c) ? inner.due(c) : const OwnerDue.noWake();

  @override
  String workIdentity(SliceContext c) => inner.workIdentity(c);
}
