// M1d → M3a resolution 생산자 시험 (fixture M3 어댑터).
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/reconcile_resolution.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:sqflite/sqflite.dart';

import 'reconcile_test_support.dart';

const scope = 's';
const origin = 'o1';

class FakeM3 implements ReadsM3Disposition {
  M3Snapshot? snap;
  @override
  Future<M3Snapshot?> read(DatabaseExecutor tx, String s, String o) async =>
      o == origin ? snap : null;
}

class FakeEvidence implements ResolutionEvidence {
  bool repair = true;
  bool legit = true;
  @override
  Future<bool> repairRequested(DatabaseExecutor tx, String s, String e1) async => repair;
  @override
  Future<bool> e2Legitimate(DatabaseExecutor tx, String s, String e1, String e2) async => legit;
  @override
  Future<Map<String, Object?>> validationRef(
          DatabaseExecutor tx, String s, String e1, String e2) async =>
      {'guard': 'ok', 'e1': e1, 'e2': e2};
}

M3Snapshot snap({int disp = 10, int h = 3, int gen = 7, int hw = 0, String stage = 'sealed_history'}) =>
    M3Snapshot(
        origin: origin,
        dispositionVersion: disp,
        hVersion: h,
        targetGeneration: gen,
        hStage: stage,
        boundEventId: 'E1',
        consumedSeqHighWater: hw);

void main() {
  late Harness h;
  late FakeM3 m3;
  late FakeEvidence ev;
  ReconcileResolutionProducer prod() =>
      ReconcileResolutionProducer(store: h.store, m3: m3, evidence: ev, clock: () => h.clock);
  ResolutionRequest req(M3Snapshot base, {String e2 = 'E2', int policy = 1}) => ResolutionRequest(
      scope: scope, base: base, newEventId: e2, policyVersion: policy,
      originFingerprint: {'fp': 'x'}, requestedBy: 'user');

  Future<bool> has(String key) async => (await h.db
      .query('v3_client_state', where: 'scope=? AND key=?', whereArgs: [scope, key])).isNotEmpty;
  Future<int> countKeys(String prefix) async => (await h.db.query('v3_client_state',
      where: "scope=? AND substr(key,1,?)=?", whereArgs: [scope, prefix.length, prefix])).length;

  setUp(() async {
    h = await Harness.create();
    await SqlV3State(h.db, scope).initialize();
    await h.db.insert('v3_client_state',
        {'scope': scope, 'key': 'quarantined:E1', 'value': jsonEncode({'reason': 'x'})});
    m3 = FakeM3()..snap = snap();
    ev = FakeEvidence();
  });
  tearDown(() => h.dispose());

  test('적법한 요청: 새 seq 1회, 인덱스·카운터·본문 함께', () async {
    final r = await prod().produce(req(snap()));
    expect(r, isA<ResolutionProduced>());
    final rec = (r as ResolutionProduced).record;
    expect(rec['seq'], 1);
    expect((rec['base_snapshot'] as Map)['disposition_version'], 10);
    expect(await has('m1dres:$origin:1'), isTrue);
    expect(await has('m1dres_seq:$origin'), isTrue);
    expect(await countKeys('m1dres_idx:'), 1);
    // E1 marker는 그대로(활성화 0)
    expect(await has('quarantined:E1'), isTrue);
  });

  test('같은 base·E2 정확 재생: 기존 기록 반환, 새 seq 0', () async {
    await prod().produce(req(snap()));
    final r = await prod().produce(req(snap()));
    expect(r, isA<ResolutionExisting>());
    expect(await countKeys('m1dres:'), 1);
  });

  test('처분 version만 변한 새 base: 새 seq=2, 옛 기록 본문 불변 + sup 행 추가', () async {
    final first = (await prod().produce(req(snap()))) as ResolutionProduced;
    final before = await h.db.query('v3_client_state',
        where: 'scope=? AND key=?', whereArgs: [scope, 'm1dres:$origin:1']);
    m3.snap = snap(disp: 11);
    // 옛 base 요청은 생산 0
    expect(await prod().produce(req(snap())), isA<ResolutionRefused>());
    final second = await prod().produce(req(snap(disp: 11)));
    expect((second as ResolutionProduced).record['seq'], 2);
    final after = await h.db.query('v3_client_state',
        where: 'scope=? AND key=?', whereArgs: [scope, 'm1dres:$origin:1']);
    expect(after.single['value'], before.single['value']);
    expect(await has('m1dres_sup:$origin:1'), isTrue);
    expect(first.record['digest'], isNot(second.record['digest']));
  });

  test('h_version만 변한 base, 다른 E2, 다른 정책은 각각 새 seq', () async {
    await prod().produce(req(snap()));
    m3.snap = snap(h: 4);
    expect(((await prod().produce(req(snap(h: 4)))) as ResolutionProduced).record['seq'], 2);
    expect(((await prod().produce(req(snap(h: 4), e2: 'E3'))) as ResolutionProduced).record['seq'], 3);
    expect(((await prod().produce(req(snap(h: 4), e2: 'E3', policy: 2))) as ResolutionProduced).record['seq'], 4);
    // 정확 재생
    expect(await prod().produce(req(snap(h: 4), e2: 'E3', policy: 2)), isA<ResolutionExisting>());
  });

  test('repair 요청 없음·E2 부적법·M3 읽기 불가·E1 marker 없음·다른 origin: 생산 0', () async {
    ev.repair = false;
    expect(((await prod().produce(req(snap()))) as ResolutionRefused).reason, 'repair_not_requested');
    ev.repair = true;
    ev.legit = false;
    expect(((await prod().produce(req(snap()))) as ResolutionRefused).reason, 'e2_not_legit');
    ev.legit = true;
    m3.snap = null;
    expect(((await prod().produce(req(snap()))) as ResolutionRefused).reason, 'not_ready');
    m3.snap = snap();
    await h.db.delete('v3_client_state', where: "key='quarantined:E1'");
    expect(((await prod().produce(req(snap()))) as ResolutionRefused).reason, 'e1_marker_missing');
    expect(await countKeys('m1dres'), 0);
  });

  test('이미 소비된 high-water 뒤의 낮은 seq는 재생산되지 않는다 (옛 base 생산 0)', () async {
    await prod().produce(req(snap()));
    m3.snap = snap(disp: 12, hw: 1); // 1 소비됨
    expect(await prod().produce(req(snap())), isA<ResolutionRefused>());
    final r = await prod().produce(req(snap(disp: 12, hw: 1)));
    expect((r as ResolutionProduced).record['seq'], 2);
    expect(await has('m1dres_sup:$origin:1'), isFalse); // 소비된 seq에는 sup 없음
  });

  test('생산 tx 실패 주입: seq 카운터·기록·인덱스 전부 미반영', () async {
    await h.db.execute(
        "CREATE TRIGGER fail_idx BEFORE INSERT ON v3_client_state WHEN NEW.key LIKE 'm1dres_idx:%' BEGIN SELECT RAISE(ABORT,'boom'); END");
    await expectLater(prod().produce(req(snap())), throwsA(anything));
    expect(await countKeys('m1dres'), 0);
    await h.db.execute('DROP TRIGGER fail_idx');
    await h.reopen();
    final r = await prod().produce(req(snap()));
    expect((r as ResolutionProduced).record['seq'], 1);
  });

  test('UnitFence revoked: 생산 0', () async {
    final g = RevokedGuard()..valid_ = false;
    final r = await prod().produce(req(snap()), guard: g);
    expect(r, isA<ResolutionRefused>());
    expect(await countKeys('m1dres'), 0);
  });
}
