// M1d due 계산 (addendum v4): planNext + eligibleAt 한 쌍. Step 입구와 owner due가
// 같은 영속 상태에서 같은 시각을 낸다 — 모든 kind × shape × 하한 조합.
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/manifest.dart';
import 'package:safetyreport/community/campaign/reconcile_due.dart';
import 'package:safetyreport/community/campaign/reconcile_model.dart';
import 'package:safetyreport/community/campaign/reconcile_rec_store.dart';
import 'package:safetyreport/community/v3/client.dart' show V3Failure;

import 'reconcile_test_support.dart';

enum Kind { resend, nextPage, newRequest }

void main() {
  late Harness h;
  late CampaignManifestFix fix;
  final items = [item(1), item(2)];
  setUp(() async {
    h = await Harness.create();
    fix = await h.start(items: items);
  });
  tearDown(() => h.dispose());

  Future<int> reqCount() async =>
      (await RecStore(h.db).keys(keyOf().stableId, 1, 'req:')).length;

  /// 시험이 영속 행에서 직접 계산하는 기대값 (구현 함수를 쓰지 않는다).
  DateTime expected(Kind kind, bool deviceOnly, Set<String> active, Map<String, DateTime> v) {
    var t = h.clock;
    DateTime mx(DateTime a, DateTime b) => b.isAfter(a) ? b : a;
    if (active.contains('B')) t = mx(t, v['B']!);
    if (active.contains('A')) t = mx(t, v['A']!);
    if (!deviceOnly && active.contains('WA')) t = mx(t, v['WA']!);
    if (kind == Kind.newRequest && active.contains('P')) t = mx(t, v['P']!);
    return t;
  }

  Future<void> inject(Set<String> active, Map<String, DateTime> v) async {
    final rec = RecStore(h.db);
    final run = keyOf().stableId;
    final past = h.clock.subtract(const Duration(minutes: 1)).millisecondsSinceEpoch;
    int ms(String k) => (active.contains(k) ? v[k]! : DateTime.fromMillisecondsSinceEpoch(past, isUtc: true)).millisecondsSinceEpoch;
    await rec.put(run, 0, 'backoff', {'until_ms': ms('B')}, h.clock);
    await rec.put(run, 1, 'wait:any', {'until_ms': ms('A')}, h.clock);
    await rec.put(run, 1, 'wait:account', {'until_ms': ms('WA')}, h.clock);
    final cur = await rec.get(run, 1, 'poll') ?? {};
    // poll은 활성이 아니어도 "미래 값이 남은" 경우를 별도로 시험하기 위해 아래에서 직접 설정
    await rec.put(run, 1, 'poll', {...cur, 'next_ms': ms('P')}, h.clock);
  }

  Set<Set<String>> subsets() {
    const all = ['B', 'A', 'WA', 'P'];
    final out = <Set<String>>{};
    for (var m = 0; m < 16; m++) {
      out.add({for (var i = 0; i < 4; i++) if (m & (1 << i) != 0) all[i]});
    }
    return out;
  }

  final v = <String, DateTime>{};

  Future<void> exhaustive(Kind kind, bool deviceOnly) async {
    v
      ..['B'] = h.clock.add(const Duration(minutes: 10))
      ..['A'] = h.clock.add(const Duration(minutes: 20))
      ..['WA'] = h.clock.add(const Duration(minutes: 30))
      ..['P'] = h.clock.add(const Duration(minutes: 40));
    for (final active in subsets()) {
      await inject(active, v);
      final want = expected(kind, deviceOnly, active, v);
      final owner = await nextReconcileDue(h.store, keyOf(), now: h.clock, uploadPause: false);
      expect(owner, isA<RunnableAt>(), reason: '$kind dev=$deviceOnly $active');
      expect((owner as RunnableAt).at, want, reason: 'owner $kind dev=$deviceOnly $active');
      if (want.isAfter(h.clock)) {
        final calls = h.transport.calls, reqs = await reqCount(), seq = h.seq;
        final r = await h.step();
        expect(r, isA<StepWait>(), reason: 'step $kind dev=$deviceOnly $active');
        expect((r as StepWait).until, want, reason: 'step==owner $kind dev=$deviceOnly $active');
        // 입구 부작용 0: HTTP·새 K·sequence 예약 0
        expect(h.transport.calls, calls);
        expect(await reqCount(), reqs);
        expect(h.seq, seq);
      }
    }
  }

  /// 도달 시각에 정상 재개 (HTTP 1회)
  Future<void> resumesAtDue(Kind kind, bool deviceOnly) async {
    await inject({'B', 'A', 'WA', 'P'}, v);
    final owner = (await nextReconcileDue(h.store, keyOf(), now: h.clock, uploadPause: false) as RunnableAt).at;
    h.clock = owner;
    final calls = h.transport.calls;
    // 하한이 모두 지난 뒤
    h.transport.handler = (b) async => h.accountPending(fix, missing: [3], next: null, unresolved: 2);
    final r = await h.step();
    expect(r, isNot(isA<StepWait>()), reason: '$kind dev=$deviceOnly');
    expect(h.transport.calls, calls + 1);
  }

  Future<void> toNewRequestChain() async {
    h.transport.handler = (b) async => h.accountPending(fix, missing: [1], next: null, unresolved: 2);
    await h.step();
  }

  Future<void> toNextPageChain() async {
    h.transport.handler = (b) async => h.accountPending(fix, missing: [1], next: h.key64(1), unresolved: 2);
    await h.step();
  }

  Future<void> toResendChain() async {
    h.transport.handler = (b) async => throw const V3Failure('ingest_paused', retryable: true);
    await h.step();
  }

  Future<void> toNewRequestDevice() async {
    h.transport.handler = (b) async => h.accountComplete(fix);
    await h.step();
    h.clock = h.clock.add(const Duration(hours: 3)); // poll 경과
  }

  Future<void> toResendDevice() async {
    await toNewRequestDevice();
    h.transport.handler = (b) async => throw const V3Failure('ingest_paused', retryable: true);
    await h.step();
  }

  test('newRequest × accountChain: 모든 하한 조합에서 Step 입구 == owner due, poll 포함', () async {
    await toNewRequestChain();
    await exhaustive(Kind.newRequest, false);
    await resumesAtDue(Kind.newRequest, false);
  });

  test('nextPage × accountChain: poll을 적용하지 않는다', () async {
    await toNextPageChain();
    await exhaustive(Kind.nextPage, false);
  });

  test('resend × accountChain: poll을 적용하지 않는다', () async {
    await toResendChain();
    await exhaustive(Kind.resend, false);
    await resumesAtDue(Kind.resend, false);
  });

  test('newRequest × deviceOnly: WA 제외, poll 포함', () async {
    await toNewRequestDevice();
    await exhaustive(Kind.newRequest, true);
    await resumesAtDue(Kind.newRequest, true);
  });

  test('resend × deviceOnly: WA·poll 제외', () async {
    await toResendDevice();
    await exhaustive(Kind.resend, true);
  });

  test('rec_step_poll_only_wait_equals_owner_due: poll만 활성 → 조기 Step은 K/서명/HTTP 0, reopen 뒤 동일', () async {
    await toNewRequestChain();
    final rec = RecStore(h.db);
    final run = keyOf().stableId;
    final pollAt = h.clock.add(const Duration(minutes: 12));
    await rec.put(run, 1, 'poll', {'k': 1, 'next_ms': pollAt.millisecondsSinceEpoch}, h.clock);
    final calls = h.transport.calls, reqs = await reqCount(), seq = h.seq;
    final r = await h.step();
    expect(r, isA<StepWait>());
    expect((r as StepWait).until, pollAt);
    expect(h.transport.calls, calls);
    expect(await reqCount(), reqs);
    expect(h.seq, seq); // sequence 예약·서명 0
    // 반환 유실 → owner 재조회 → reopen → 재조회
    final due1 = (await nextReconcileDue(h.store, keyOf(), now: h.clock, uploadPause: false) as RunnableAt).at;
    await h.reopen();
    final due2 = (await nextReconcileDue(h.store, keyOf(), now: h.clock, uploadPause: false) as RunnableAt).at;
    expect(due1, pollAt);
    expect(due2, pollAt);
  });

  test('rec_step_open_k_does_not_inherit_new_request_poll', () async {
    await toResendChain();
    final rec = RecStore(h.db);
    await rec.put(keyOf().stableId, 1, 'wait:any', {'until_ms': null}, h.clock);
    await rec.put(keyOf().stableId, 1, 'poll',
        {'k': 3, 'next_ms': h.clock.add(const Duration(hours: 1)).millisecondsSinceEpoch}, h.clock);
    final due = (await nextReconcileDue(h.store, keyOf(), now: h.clock, uploadPause: false) as RunnableAt).at;
    expect(due, h.clock); // poll 미적용
    h.transport.handler = (b) async => h.accountComplete(fix, device: h.deviceComplete(fix, items));
    final r = await h.step();
    expect(r, isA<StepSettled>());
  });

  test('상태 행 대조: terminal/UploadPause/NotReady/Stop/Blocked는 floor와 무관', () async {
    await toNewRequestChain();
    await inject({'B', 'A', 'WA', 'P'}, {
      'B': h.clock.add(const Duration(minutes: 10)),
      'A': h.clock.add(const Duration(minutes: 20)),
      'WA': h.clock.add(const Duration(minutes: 30)),
      'P': h.clock.add(const Duration(minutes: 40)),
    });
    expect(await nextReconcileDue(h.store, keyOf(), now: h.clock, uploadPause: true), isA<WaitExternalDue>());
    await RecStore(h.db).put(keyOf().stableId, 0, 'corrupt', {'reason': 'x'}, h.clock);
    expect(await nextReconcileDue(h.store, keyOf(), now: h.clock, uploadPause: false), isA<BlockedDue>());
    final r = await h.step();
    expect(r, isA<StepStopScopes>());
  });
}
