// R1/R2: barrier·참가자·permit (T01~T07, T10~T13, T33, T34, T38) + 상태표 열거.
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_types.dart';

import 'control_harness.dart';

void main() {
  late CH h;
  setUp(() async => h = await CH.create());
  tearDown(() async => h.dispose());

  test('T01 정상 Reserve→Enter→Write→End→Stop→Drain: 업무 commit 1, End 뒤 Drained', () async {
    var commits = 0;
    final handle = await h.running();
    final w = await h.l.beginWrite(handle, h.req());
    expect(w.status, 'Granted');
    final permit = w.data['permit'] as String;
    expect((await h.l.enterWrite(permit, h.req())).status, 'FirstExecutionGrant');
    commits++; // 업무 transaction
    expect((await h.l.actualTxnEnd(permit, h.req())).status, 'Ok');
    final b = await h.stop();
    final id = b.data['id'] as String;
    expect((await h.l.drain('o1', id)).status, 'DrainedFenced',
        reason: 'Running이 stop으로 Fenced가 됨(쓰기 permit 0)');
    expect((await h.l.end(handle, h.req())).status, 'Ok');
    expect((await h.l.drain('o1', id)).status, 'Drained');
    expect(commits, 1);
  });

  test('T02 Start와 AcquireStop 양방향: 등록 먼저면 revoke, stop 먼저면 입장 0', () async {
    final a = await h.running();
    await h.stop();
    expect(await h.pstate(a), 'fenced');
    final denied = await h.l.reserveUnit(requestId: h.req(), unit: 'U-N', dbUuid: 'dbA');
    expect(denied.status, 'Denied');
    expect(denied.data['why'], 'stopped');
    expect(await h.count('participant', where: "state!='ended'"), 1);
  });

  test('T03 Reserved→반환 유실→Stop→늦은 Enter: never_entered, body 0', () async {
    final r = await h.l.reserveUnit(requestId: h.req(), unit: 'U-R', dbUuid: 'dbA');
    final handle = r.data['handle'] as String;
    await h.stop();
    expect(await h.pstate(handle), 'ended');
    final e = await h.l.enterUnit(handle, h.req());
    expect(e.status, 'Ended');
    expect(await h.state('participant', 'end_reason', 'handle', handle), 'never_entered');
  });

  test('T04 BeginWrite Granted→Stop→EnterWrite: enter 거절, DB tx 0', () async {
    final handle = await h.running();
    final w = await h.l.beginWrite(handle, h.req());
    await h.stop();
    // stop은 아직 enter되지 않은 Granted를 실행권 없이 취소한다 (정본 §3.2): 늦은 enter는 Closed.
    expect(await h.state('permit', 'state', 'id', w.data['permit'] as String), 'closed');
    final e = await h.l.enterWrite(w.data['permit'] as String, h.req());
    expect(e.status, 'Closed');
    expect(await h.count('permit', where: "state='inUse'"), 0);
  });

  test('T05 InUse write→Stop→transaction 지연→Drain: 종료 전 Timeout, 끝난 뒤에만 Fenced', () async {
    final handle = await h.running();
    final w = await h.l.beginWrite(handle, h.req());
    final permit = w.data['permit'] as String;
    await h.l.enterWrite(permit, h.req());
    final b = await h.stop();
    expect(await h.pstate(handle), 'revoking');
    expect((await h.l.drain('o1', b.data['id'] as String)).status, 'Timeout');
    expect((await h.l.beginWrite(handle, h.req())).status, 'Denied');
    await h.l.actualTxnEnd(permit, h.req());
    expect(await h.pstate(handle), 'fenced');
    expect((await h.l.drain('o1', b.data['id'] as String)).status, 'DrainedFenced');
  });

  test('T06 body pending + heartbeat 중단: Fenced 유지, 시간만으로 삭제 0', () async {
    final handle = await h.running();
    final b = await h.stop();
    h.mono += 10 * 60 * 1000; // heartbeat 없이 오래 지남
    h.wall += 10 * 60 * 1000;
    expect(await h.pstate(handle), 'fenced');
    expect((await h.l.heartbeat(handle)).status, 'Cancel');
    expect((await h.l.drain('o1', b.data['id'] as String)).status,
        isNot('Drained'));
  });

  test('T07 child pending→부모 End: busy, child 실제 종료 뒤만 End', () async {
    final parent = await h.running();
    final child = await h.running(unit: 'U-C.local', parent: parent);
    expect((await h.l.end(parent, h.req())).status, 'Busy');
    expect((await h.l.end(child, h.req())).status, 'Ok');
    expect((await h.l.end(parent, h.req())).status, 'Ok');
    expect((await h.l.end(parent, h.req(), resourcesDone: false)).status, 'Ok',
        reason: '이미 Ended는 멱등 no-op');
  });

  test('End는 자원 미종료면 busy (timeout 반환은 종료가 아님)', () async {
    final handle = await h.running();
    expect((await h.l.end(handle, h.req(), resourcesDone: false)).status, 'Busy');
    expect(await h.pstate(handle), 'running');
  });

  test('T10 Held→보호 permit InUse→만료→다른 Acquire/Start: Stale, takeover·입장 0', () async {
    final b = await h.stop('o1');
    final id = b.data['id'] as String;
    final p = await h.l.beginProtected('o1', id, PermitKind.communityPrepare, h.req());
    final permit = p.data['permit'] as String;
    await h.l.enterProtected(permit, h.req());
    h.mono += 120000; // TTL 경과
    expect(await h.l.barrierState(), BarrierState.stale);
    expect((await h.l.acquireStop('o2', h.req())).status, 'Busy');
    expect((await h.l.reserveUnit(requestId: h.req(), unit: 'U-R', dbUuid: 'dbA')).status,
        'Denied');
    expect((await h.l.renewStop('o1', id, h.req())).status, 'Lost', reason: 'Stale 복권 금지');
    expect((await h.l.releaseStop('o1', id, h.req())).status, 'Busy');
    await h.l.closeProtected(permit, h.req());
    final t = await h.l.acquireStop('o2', h.req());
    expect(t.status, 'Acquired');
    expect(t.data['gen'], isNot(b.data['gen']), reason: '새 ID/gen');
  });

  test('T11 Held→Drained 반환→expiry/takeover→옛 beginProtected: 거절', () async {
    final b = await h.stop('o1');
    final id = b.data['id'] as String;
    expect((await h.l.drain('o1', id)).status, 'Drained');
    h.mono += 120000;
    final t = await h.l.acquireStop('o2', h.req());
    expect(t.status, 'Acquired');
    final p = await h.l.beginProtected('o1', id, PermitKind.personalDestructive, h.req());
    expect(p.status, 'Rejected');
    expect(await h.count('permit'), 0);
  });

  test('T12 release 반환 유실 재호출/다른 owner release/late End', () async {
    final b = await h.stop('o1');
    final id = b.data['id'] as String;
    final rid = h.req();
    expect((await h.l.releaseStop('o1', id, rid)).status, 'Ok');
    final again = await h.l.releaseStop('o1', id, rid);
    expect(again.status, 'Ok');
    expect(again.data['replay'], true);
    expect((await h.l.releaseStop('o2', id, h.req())).status, 'Lost');
    final nb = await h.stop('o3');
    expect(await h.l.barrierState(), BarrierState.held);
    final oldAgain = await h.l.releaseStop('o1', id, h.req());
    expect(oldAgain.status, 'Ok', reason: '이미 release된 동일 ID는 no-op');
    expect(oldAgain.data['noop'], true);
    expect((await h.l.releaseStop('o1', nb.data['id'] as String, h.req())).status, 'Lost',
        reason: '다른 owner의 새 barrier는 건드리지 못한다');
    expect(await h.l.barrierState(), BarrierState.held, reason: '남의 barrier 불변');
    expect(nb.status, 'Acquired');
  });

  test('T13 공개 wakeIssue/Submit/Ack: Unsupported, ticket 0', () async {
    expect((await h.l.wakeIssue()).status, 'Unsupported');
    expect((await h.l.wakeSubmit()).status, 'Unsupported');
    expect((await h.l.wakeAck()).status, 'Unsupported');
    expect(await h.count('delivery'), 0);
  });

  test('T34 Fenced + 보호 permit 종류별: community_prepare만 허용', () async {
    await h.running();
    final b = await h.stop();
    final id = b.data['id'] as String;
    expect((await h.l.drain('o1', id)).status, 'DrainedFenced');
    expect((await h.l.beginProtected('o1', id, PermitKind.communityPrepare, h.req())).status,
        'Granted');
    expect((await h.l.beginProtected('o1', id, PermitKind.personalDestructive, h.req())).status,
        'Rejected');
    expect((await h.l.beginProtected('o1', id, PermitKind.dbReset, h.req())).status,
        'Rejected');
  });

  test('T38 one-shot grant 응답 유실→같은 ID 재호출: 관찰만, 실행권 두 번 0', () async {
    final r = await h.l.reserveUnit(requestId: 'start-1', unit: 'U-R', dbUuid: 'dbA');
    final again = await h.l.reserveUnit(requestId: 'start-1', unit: 'U-R', dbUuid: 'dbA');
    expect(again.data['handle'], r.data['handle']);
    expect(await h.count('participant'), 1);
    final handle = r.data['handle'] as String;
    expect((await h.l.enterUnit(handle, 'enter-1')).status, 'FirstExecutionGrant');
    final replay = await h.l.enterUnit(handle, 'enter-1');
    expect(replay.status, 'FirstExecutionGrant');
    expect(replay.data['replay'], true, reason: '저장 결과일 뿐, 새 실행권이 아니다');
    expect((await h.l.enterUnit(handle, 'enter-2')).status, 'AlreadyEntered');
    final w = await h.l.beginWrite(handle, 'bw');
    final permit = w.data['permit'] as String;
    await h.l.enterWrite(permit, 'ew');
    expect((await h.l.enterWrite(permit, 'ew2')).status, 'AlreadyEntered');
  });

  test('T33 engine detach 같은 일(heartbeat 끊김)로는 참가 의무를 지우지 않는다', () async {
    final handle = await h.running();
    final w = await h.l.beginWrite(handle, h.req());
    await h.l.enterWrite(w.data['permit'] as String, h.req());
    h.mono += 24 * 3600 * 1000;
    final b = await h.stop();
    expect((await h.l.drain('o1', b.data['id'] as String)).status, 'Timeout');
    expect(await h.count('permit', where: "state='inUse'"), 1);
  });

  test('R7 Running→beginWrite(Granted)→Stop: 미사용 Granted Closed, 참가자는 Fenced', () async {
    final handle = await h.running();
    final w = await h.l.beginWrite(handle, h.req());
    await h.stop();
    expect(await h.state('permit', 'state', 'id', w.data['permit'] as String), 'closed');
    expect(await h.pstate(handle), 'fenced');
  });

  test('R8 보호 permit Granted→TTL 만료(enter 없음)→다른 owner acquire: 취소되어 획득 가능', () async {
    final b = await h.stop('o1');
    final p = await h.l.beginProtected(
        'o1', b.data['id'] as String, PermitKind.communityPrepare, h.req());
    h.mono += 120000;
    expect((await h.l.acquireStop('o2', h.req())).status, 'Acquired');
    expect(await h.state('permit', 'state', 'id', p.data['permit'] as String), 'closed');
  });

  group('상태표 열거', () {
    test('참가자 6상태 × (Reserve/Enter/BeginWrite/Revoke/End/ProcessGone) → 정확히 한 결과, 후퇴 0', () async {
      const states = ['none', 'reserved', 'running', 'revoking', 'fenced', 'ended'];
      const rank = {'reserved': 0, 'running': 1, 'revoking': 2, 'fenced': 3, 'ended': 4};
      for (final s in states) {
        for (final ev in ['enter', 'beginWrite', 'revoke', 'end', 'processGone']) {
          final x = await CH.create();
          String handle = 'ghost';
          if (s != 'none') {
            final r = await x.l.reserveUnit(requestId: x.req(), unit: 'U-R', dbUuid: 'dbA');
            handle = r.data['handle'] as String;
            // 상태를 직접 구성 (원장 장애/불법 조합 주입 대신 정의된 상태)
            await x.l.database.update('participant', {'state': s}, where: 'handle=?', whereArgs: [handle]);
          }
          Res res;
          switch (ev) {
            case 'enter':
              res = await x.l.enterUnit(handle, x.req());
            case 'beginWrite':
              res = await x.l.beginWrite(handle, x.req());
            case 'revoke':
              res = await x.l.revoke(handle, x.req());
            case 'end':
              res = await x.l.end(handle, x.req());
            default:
              await x.restart();
              res = const Res('Ok');
          }
          expect(res.status, isNotEmpty, reason: '$s×$ev');
          expect(res.status, isNot('Fault'), reason: '$s×$ev');
          final after = await x.pstate(handle);
          if (s != 'none' && ev != 'processGone') {
            expect(rank[after]! >= rank[s]!, isTrue, reason: '$s×$ev 후퇴 $after');
          }
          if (ev == 'processGone' && s != 'none') {
            expect(after, 'ended', reason: '$s×processGone');
          }
          if (s == 'ended' && ev == 'enter') expect(res.status, 'Ended');
          if (s == 'none') expect(res.status, isIn(['Foreign', 'Ok']), reason: '$s×$ev');
          await x.dispose();
        }
      }
    });

    test('barrier 3상태(없음/Held/Stale) × 사건 → 정확히 한 결과', () async {
      for (final b in ['none', 'held', 'stale']) {
        for (final ev in ['acquireOther', 'renew', 'release', 'status', 'start', 'drain', 'protected']) {
          final x = await CH.create();
          String id = 'ghost';
          if (b != 'none') {
            final a = await x.l.acquireStop('o1', x.req());
            id = a.data['id'] as String;
            if (b == 'stale') x.mono += 10 * 60 * 1000;
          }
          Res res;
          switch (ev) {
            case 'acquireOther':
              res = await x.l.acquireStop('o2', x.req());
            case 'renew':
              res = await x.l.renewStop('o1', id, x.req());
            case 'release':
              res = await x.l.releaseStop('o1', id, x.req());
            case 'status':
              final st = await x.l.barrierState();
              res = Res(st!.name);
            case 'start':
              res = await x.l.reserveUnit(requestId: x.req(), unit: 'U-R', dbUuid: 'dbA');
            case 'drain':
              res = await x.l.drain('o1', id);
            default:
              res = await x.l.beginProtected('o1', id, PermitKind.communityPrepare, x.req());
          }
          expect(res.status, isNotEmpty, reason: '$b×$ev');
          expect(res.status, isNot('Fault'), reason: '$b×$ev');
          // 표의 핵심 칸
          if (b == 'none' && ev == 'renew') expect(res.status, 'Lost');
          if (b == 'none' && ev == 'start') expect(res.status, 'Granted');
          if (b != 'none' && ev == 'start') expect(res.status, 'Denied', reason: '$b: Held/Stale 모두 입장 차단');
          if (b == 'stale' && ev == 'renew') expect(res.status, 'Lost');
          if (b == 'stale' && ev == 'drain') expect(res.status, 'NotHeld');
          if (b == 'stale' && ev == 'protected') expect(res.status, 'Rejected');
          if (b == 'held' && ev == 'acquireOther') expect(res.status, 'Busy');
          if (b == 'stale' && ev == 'acquireOther') expect(res.status, 'Acquired');
          await x.dispose();
        }
      }
    });

    test('permit 4상태 × (Begin/Enter/Abandon/ActualEnd/Revoke) → 정확히 한 결과', () async {
      for (final s in ['none', 'granted', 'inUse', 'closed']) {
        for (final ev in ['beginSame', 'enter', 'abandon', 'actualEnd', 'stop']) {
          final x = await CH.create();
          final handle = await x.running();
          String permit = 'ghost';
          const brid = 'bw-same';
          if (s != 'none') {
            final w = await x.l.beginWrite(handle, brid);
            permit = w.data['permit'] as String;
            if (s == 'inUse' || s == 'closed') await x.l.enterWrite(permit, x.req());
            if (s == 'closed') await x.l.actualTxnEnd(permit, x.req());
          }
          Res res;
          switch (ev) {
            case 'beginSame':
              res = await x.l.beginWrite(handle, s == 'none' ? 'fresh' : brid);
            case 'enter':
              res = await x.l.enterWrite(permit, x.req());
            case 'abandon':
              res = await x.l.abandonWrite(permit, x.req());
            case 'actualEnd':
              res = await x.l.actualTxnEnd(permit, x.req());
            default:
              await x.stop();
              res = const Res('Ok');
          }
          expect(res.status, isNotEmpty, reason: '$s×$ev');
          if (s == 'inUse' && ev == 'beginSame') expect(res.data['replay'], true);
          if (s == 'granted' && ev == 'actualEnd') expect(res.status, 'InvalidTransition');
          if (s == 'inUse' && ev == 'abandon') expect(res.status, 'InvalidTransition');
          if (s == 'closed' && ev == 'enter') expect(res.status, 'Closed');
          if (s == 'granted' && ev == 'stop') {
            expect(await x.state('permit', 'state', 'id', permit), 'closed',
                reason: '미사용 Granted는 stop과 함께 취소');
            expect((await x.l.enterWrite(permit, x.req())).status, 'Closed');
          }
          if (s == 'inUse' && ev == 'stop') {
            expect(await x.state('permit', 'state', 'id', permit), 'inUse', reason: '강제 중단 0');
          }
          await x.dispose();
        }
      }
    });
  });
}
