// M1d D32 GC·총량 경보·gc_state CAS 시험 (실제 SQLite).
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/manifest.dart';
import 'package:safetyreport/community/campaign/reconcile_cert.dart';
import 'package:safetyreport/community/campaign/reconcile_gc.dart';
import 'package:safetyreport/community/campaign/reconcile_gc_receipts.dart';
import 'package:safetyreport/community/campaign/reconcile_model.dart';
import 'package:safetyreport/community/campaign/reconcile_rec_store.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/client.dart' show V3Failure;
import 'package:safetyreport/community/v3/wire.dart' show v3SourceKey;

import 'reconcile_test_support.dart';

// K의 scope는 run의 (account, dataset, local)에서 파생되는 값이어야 GR-C가 소유를 인정한다.
final scope = v3StateScope(owner: accountId, dataset: 'd' * 64, local: 'local-1');

void main() {
  late Harness h;
  late DateTime now;
  const k1 = 'evt-1';

  Map<String, Object?> qbatch(String sourceId, int rev, {String raw = 'a', String supp = 'b'}) => {
        'request_id': 'r',
        'account_id': accountId,
        'dataset_key': 'd' * 64,
        'connection_id': 'conn',
        'consent_grant_id': 'grant',
        'writer_epoch': 1,
        'events': [
          {
            'source_report_id': sourceId,
            'source_revision': rev,
            'raw': {'sha256': raw * 64},
            'supplement_sha256': supp * 64,
          }
        ],
      };

  Future<void> put(String key, Map<String, Object?> v, {String? sc}) =>
      h.db.insert('v3_client_state', {'scope': sc ?? scope, 'key': key, 'value': jsonEncode(v)});
  Future<bool> has(String key, {String? sc}) async =>
      (await h.db.query('v3_client_state', where: 'scope=? AND key=?', whereArgs: [sc ?? scope, key])).isNotEmpty;

  Future<void> quarantine(String k, Map<String, Object?> body) async {
    await put('quarantined:$k', {'reason': 'x'});
    await put('qbatch:$k', body);
    await put('qack:$k', {'protocol': 3});
    await put('qguard:g', {'quarantined_event_id': k});
  }

  /// device certificate 완료 + 동결 판 → GR-C 근거를 만든다.
  Future<void> deviceEvidence(List<CampaignItem> items) async {
    final run = keyOf().stableId;
    final cert = {
      'certificate_id': '99999999-9999-4999-8999-999999999999',
      'status': 'complete',
      'target_sha256': deviceTargetSha256(items),
      'manifest_version': 'v1',
    };
    await RecStore(h.db).put(run, 1, 'cert:device', cert, now);
  }

  ReconcileGc gc({Duration minAge = const Duration(days: 14), ChdispGate? gate, GcNormalEvidence? normal}) =>
      ReconcileGc(store: h.store, clock: () => now, minAge: minAge, chdispGate: gate, normalEvidence: normal);

  Future<void> bulk(int n) async {
    final b = h.db.batch();
    for (var i = 0; i < n; i++) {
      b.insert('v3_client_state',
          {'scope': scope, 'key': 'qbatch:e$i', 'value': jsonEncode({'x': i})});
    }
    await b.commit(noResult: true);
  }

  late List<CampaignItem> items;
  setUp(() async {
    h = await Harness.create();
    now = t0;
    await SqlV3State(h.db, scope).initialize();
    // 내용: sourceId 'rep-1' → key v3SourceKey, rev 1
    final key1 = v3SourceKey('rep-1');
    items = [
      CampaignItem(
          sourceReportKey: key1,
          rawSha256: 'a' * 64,
          supplementSha256: 'b' * 64,
          contentRevision: 1,
          state: 'candidate',
          exclusionReason: null),
    ];
    await h.start(items: items);
  });
  tearDown(() => h.dispose());

  test('해결 증거 없음(qack만/결합 실패): gcres 0, 삭제 0 — 영구 보존', () async {
    await quarantine(k1, qbatch('rep-1', 1));
    await gc().recordReopen();
    now = now.add(const Duration(days: 30));
    final r = await gc().gcStep();
    expect(r.deleted, 0);
    expect(await has('qbatch:$k1'), isTrue);
    expect(await has('qack:$k1'), isTrue);
    expect(await has('gcres:$k1'), isFalse);
  });

  test('GR-C 정상: gcres 기록 → 14일·reopen 전에는 삭제 0 → 조건 충족 시 qevidence 선삽입 후 삭제', () async {
    await quarantine(k1, qbatch('rep-1', 1));
    await deviceEvidence(items);
    final g = gc();
    await g.recordReopen();
    var r = await g.gcStep();
    expect(r.recorded, 1);
    expect(r.deleted, 0);
    expect(await has('gcres:$k1'), isTrue);
    // 14일 지났으나 reopen 증가 없음 → 삭제 0
    now = now.add(const Duration(days: 15));
    r = await g.gcStep();
    expect(r.deleted, 0);
    await g.recordReopen();
    r = await g.gcStep();
    expect(r.deleted, 1);
    expect(await has('qbatch:$k1'), isFalse);
    expect(await has('qack:$k1'), isFalse);
    // 보존 대상
    expect(await has('quarantined:$k1'), isTrue);
    expect(await has('qguard:g'), isTrue);
    expect(await has('gcres:$k1'), isTrue);
    final ev = (await h.db.query('v3_client_state', where: 'scope=? AND key=?', whereArgs: [scope, 'qevidence:$k1'])).single;
    expect(jsonDecode(ev['value'] as String)['raw_sha256'], 'a' * 64);
    // 멱등: 다시 돌려도 추가 삭제 0, qevidence 1행
    r = await g.gcStep();
    expect(r.deleted, 0);
  });

  test('GR-C 대조: 같은 key 다른 revision/hash, completed_with_gaps는 불인정', () async {
    await quarantine(k1, qbatch('rep-1', 2)); // revision 불일치
    await deviceEvidence(items);
    await gc().recordReopen();
    now = now.add(const Duration(days: 1));
    expect((await gc().gcStep()).recorded, 0);
    await h.db.delete('v3_client_state');
    await SqlV3State(h.db, scope).initialize();
    await quarantine('evt-2', qbatch('rep-1', 1));
    final run = keyOf().stableId;
    await RecStore(h.db).put(run, 1, 'cert:device', {
      'certificate_id': '99999999-9999-4999-8999-999999999999',
      'status': 'completed_with_gaps',
      'target_sha256': deviceTargetSha256(items),
    }, now);
    expect((await gc().gcStep()).recorded, 0);
  });

  test('GR-C: manifest fix(동결 판)가 사라지면 삭제 0', () async {
    await quarantine(k1, qbatch('rep-1', 1));
    await deviceEvidence(items);
    final g = gc();
    await g.recordReopen();
    await g.gcStep();
    await g.recordReopen();
    now = now.add(const Duration(days: 15));
    await h.db.delete('campaign_attempt_items');
    final r = await g.gcStep();
    expect(r.deleted, 0);
    expect(await has('qbatch:$k1'), isTrue);
  });

  test('미해결 qintent가 K를 가리키면 삭제 0 (repair 있으면 허용)', () async {
    await quarantine(k1, qbatch('rep-1', 1));
    await deviceEvidence(items);
    final g = gc();
    await g.recordReopen();
    await g.gcStep();
    await g.recordReopen();
    now = now.add(const Duration(days: 15));
    await put('qintent:x:1', {'quarantined_event_id': k1});
    expect((await g.gcStep()).deleted, 0);
    await put('repair:$k1', {'requested': true});
    expect((await g.gcStep()).deleted, 1);
  });

  test('M1e chdisp 요구: 게이트가 false면 삭제 0, true면 삭제', () async {
    await quarantine(k1, qbatch('rep-1', 1));
    await deviceEvidence(items);
    var allow = false;
    final g = gc(gate: (tx, s, k) async => allow);
    await g.recordReopen();
    await g.gcStep();
    await g.recordReopen();
    now = now.add(const Duration(days: 15));
    expect((await g.gcStep()).deleted, 0);
    allow = true;
    expect((await g.gcStep()).deleted, 1);
  });

  test('UnitFence revoked: gcres 기록·삭제·due 저장 모두 0', () async {
    await quarantine(k1, qbatch('rep-1', 1));
    await deviceEvidence(items);
    final g = gc();
    await g.recordReopen();
    final guard = RevokedGuard()..valid_ = false;
    final before = await RecStore(h.db).readGc();
    final r = await g.gcStep(guard: guard);
    expect(r.recorded, 0);
    expect(await has('gcres:$k1'), isFalse);
    final after = await RecStore(h.db).readGc();
    expect(after.nextMs, before.nextMs);
  });

  test('삭제 tx 실패 주입: 한 사건은 전부 삭제 또는 전부 보존 (qevidence 중복 0)', () async {
    await quarantine(k1, qbatch('rep-1', 1));
    await deviceEvidence(items);
    // qbatch 삭제를 막는 trigger → tx 전체 롤백
    final g = gc();
    await g.recordReopen();
    await g.gcStep();
    await g.recordReopen();
    now = now.add(const Duration(days: 15));
    await h.db.execute(
        "CREATE TRIGGER fail_del BEFORE DELETE ON v3_client_state WHEN OLD.key LIKE 'qbatch:%' BEGIN SELECT RAISE(ABORT,'boom'); END");
    final failed = await g.gcStep();
    expect(failed.deleted, 0);
    expect(failed.remaining, isTrue);
    expect(await has('qbatch:$k1'), isTrue);
    expect(await has('qack:$k1'), isTrue);
    expect(await has('qevidence:$k1'), isFalse); // qevidence도 롤백
    await h.db.execute('DROP TRIGGER fail_del');
    expect((await g.gcStep()).deleted, 1);
    final ev = await h.db.query('v3_client_state', where: "key LIKE 'qevidence:%'");
    expect(ev.length, 1);
  });

  test('UnitFence revoked: 총량 경보 상태·GC 신호·reopen 카운터도 쓰지 않는다', () async {
    await bulk(200);
    final g = gc();
    final guard = RevokedGuard()..valid_ = false;
    await g.recordReopen(guard: guard);
    await g.gcStep(guard: guard);
    expect(await RecStore(h.db).get('*gc', 0, 'quota'), isNull);
    expect(await RecStore(h.db).get('*gc', 0, 'reopen'), isNull);
    expect((await RecStore(h.db).readGc()).reqGen, 0);
  });

  test('총량 경보: 소프트 건수 초과 on(+GC 신호), 80% 아래로 내려와야 off (히스테리시스)', () async {
    await bulk(200);
    final g = gc();
    var q = await g.evaluateQuota(h.db);
    expect(q.softExceeded, isTrue);
    final gcState = await RecStore(h.db).readGc();
    expect(gcState.reqGen, 1); // on 전환은 GC 신호
    // 170건(85%)으로 줄여도 on 유지
    await h.db.delete('v3_client_state', where: "key IN (${List.filled(30, '?').join(',')})",
        whereArgs: [for (var i = 0; i < 30; i++) 'qbatch:e$i']);
    q = await g.evaluateQuota(h.db);
    expect(q.softExceeded, isTrue);
    await h.db.delete('v3_client_state', where: "key IN (${List.filled(20, '?').join(',')})",
        whereArgs: [for (var i = 30; i < 50; i++) 'qbatch:e$i']);
    q = await g.evaluateQuota(h.db);
    expect(q.softExceeded, isFalse);
  });

  test('하드 상한: 새 격리 저장 불허(typed wait 신호), 자동 삭제로 용량을 만들지 않음', () async {
    await bulk(800);
    final g = gc();
    expect(await quarantineWriteAllowed(g, h.db), isFalse);
    now = now.add(const Duration(days: 100));
    await g.recordReopen();
    await g.gcStep();
    expect((await h.db.query('v3_client_state', where: "key LIKE 'qbatch:%'")).length, 800);
  });

  test('gc_state CAS: GC 관측 후 terminal 신호가 commit되면 옛 due 저장은 거절, 신호 보존', () async {
    final rec = RecStore(h.db);
    final g0 = (await rec.readGc()).reqGen;
    await rec.signalGc(now); // terminal 신호
    final saved = await rec.casGcDue(g0, now.add(const Duration(hours: 24)).millisecondsSinceEpoch, now);
    expect(saved, isFalse);
    final s = await rec.readGc();
    expect(s.reqGen, 1);
    expect(s.nextMs, lessThanOrEqualTo(now.millisecondsSinceEpoch));
    final due = await nextGcDue(h.store, now: now);
    expect((due as RunnableAt).at, now);
    // reopen 뒤에도 동일
    await h.reopen();
    expect(((await nextGcDue(h.store, now: now)) as RunnableAt).at, now);
    // 신호 이후의 새 평가는 정상적으로 미래 due를 저장
    final g1 = (await RecStore(h.db).readGc()).reqGen;
    expect(await RecStore(h.db).casGcDue(g1, now.add(const Duration(hours: 24)).millisecondsSinceEpoch, now), isTrue);
    expect(((await nextGcDue(h.store, now: now)) as RunnableAt).at, now.add(const Duration(hours: 24)));
  });

  test('gcStep: 예산 소진은 1초 뒤, 후보 없으면 24시간 뒤 due (eval 세대 소비)', () async {
    final g = gc();
    final r = await g.gcStep();
    expect(r.remaining, isFalse);
    expect(((await nextGcDue(h.store, now: now)) as RunnableAt).at, now.add(const Duration(hours: 24)));
  });

  group('GR-N 어댑터 (M1c receipt)', () {
    const e2 = 'evt-2';
    Map<String, Object?> body(String sid, int rev, {Map<String, Object?>? extra}) => {
          ...qbatch(sid, rev),
          'connection_id': 'c',
          'consent_grant_id': 'g',
          'writer_epoch': 1,
        };
    Future<void> e2Rows({
      String status = 'stored',
      bool validated = true,
      bool attested = true,
      String state = 'published',
      String rid = 'rc1',
      String receiptRid = 'rc1',
      String sid = 'rep-1',
      int rev = 1,
      Map<String, Object?>? binding,
      bool quarantinedE2 = false,
      String? contentRaw,
    }) async {
      final content = {
        'source_report_key': v3SourceKey(sid),
        'raw_sha256': contentRaw ?? ('a' * 64),
        'supplement_sha256': 'b' * 64,
        'content_revision': rev,
      };
      await put('tracking:$e2', {
        'event': {
          'event_id': e2,
          'source_report_id': sid,
          'source_revision': rev,
          'raw': {'sha256': 'a' * 64},
          'supplement_sha256': 'b' * 64,
        },
        'ack': {
          'results': [
            {'event_id': e2, 'status': status, 'receipt_id': rid, 'content': content}
          ]
        },
        'binding': binding ?? {'connection_id': 'c', 'consent_grant_id': 'g', 'writer_epoch': 1},
      });
      await put('receipt:$e2', {
        'event_id': e2,
        'receipt_id': receiptRid,
        'state': state,
        'attested': attested,
        '_validated': validated,
        '_ack_bound': true,
        'content': content,
      });
      if (quarantinedE2) await put('quarantined:$e2', {'reason': 'x'});
    }

    Future<int> gcAll(ReconcileGc g) async {
      await g.recordReopen();
      await g.gcStep();
      await g.recordReopen();
      now = now.add(const Duration(days: 15));
      return (await g.gcStep()).deleted;
    }

    ReconcileGc grn() => gc(normal: const V3ReceiptGcEvidence());

    test('정상 E2(published+attested+상관+같은 binding): GR-N 인정 → 삭제', () async {
      await put('quarantined:$k1', {'r': 1});
      await put('qbatch:$k1', body('rep-1', 1));
      await put('qack:$k1', {'x': 1});
      await e2Rows();
      expect(await gcAll(grn()), 1);
      final res = (await h.db.query('v3_client_state', where: 'scope=? AND key=?', whereArgs: [scope, 'gcres:$k1'])).single;
      expect(jsonDecode(res['value'] as String)['type'], 'GR-N');
    });

    for (final c in <String, Future<void> Function()>{
      'receipt state가 published 아님': () => e2Rows(state: 'pending'),
      'attested=false': () => e2Rows(attested: false),
      '_validated 아님': () => e2Rows(validated: false),
      'ACK rejected': () => e2Rows(status: 'rejected'),
      'ACK quarantined': () => e2Rows(status: 'quarantined'),
      'receipt_id 불일치': () => e2Rows(receiptRid: 'other'),
      '다른 revision': () => e2Rows(rev: 2),
      '다른 content(raw)': () => e2Rows(contentRaw: 'f' * 64),
      '다른 binding': () => e2Rows(binding: {'connection_id': 'x', 'consent_grant_id': 'g', 'writer_epoch': 1}),
      'E2 자신이 격리됨': () => e2Rows(quarantinedE2: true),
    }.entries) {
      test('불인정: ${c.key} → gcres 0, 삭제 0', () async {
        await put('quarantined:$k1', {'r': 1});
        await put('qbatch:$k1', body('rep-1', 1));
        await put('qack:$k1', {'x': 1});
        await c.value();
        expect(await gcAll(grn()), 0);
        expect(await has('gcres:$k1'), isFalse);
        expect(await has('qbatch:$k1'), isTrue);
      });
    }

    test('E2가 없거나 K 자신뿐이면 불인정 (settlement·qack는 근거 아님)', () async {
      await put('quarantined:$k1', {'r': 1});
      await put('qbatch:$k1', body('rep-1', 1));
      await put('qack:$k1', {'x': 1});
      await put('tracking:$k1', {'event': {'source_report_id': 'rep-1', 'source_revision': 1}});
      expect(await gcAll(grn()), 0);
    });

    test('삭제 직전 재검증: E2 receipt가 사라지면 삭제 0', () async {
      await put('quarantined:$k1', {'r': 1});
      await put('qbatch:$k1', body('rep-1', 1));
      await put('qack:$k1', {'x': 1});
      await e2Rows();
      final g = grn();
      await g.recordReopen();
      await g.gcStep();
      await g.recordReopen();
      now = now.add(const Duration(days: 15));
      await h.db.delete('v3_client_state', where: "key='receipt:$e2'");
      expect((await g.gcStep()).deleted, 0);
      expect(await has('qbatch:$k1'), isTrue);
    });
  });

  group('하드 상한 집행 배선 (M1c quarantineEntry)', () {
    tearDown(uninstallQuarantineQuotaAdmission);

    Future<void> quarantineNew(String id) => quarantineEntry(
          SqlV3State(h.db, scope),
          keyId: id,
          body: {'request_id': 'r$id', 'events': const []},
          reason: 'test',
          sourceReportId: 'rep-$id',
          rawSha256: 'a' * 64,
          supplementSha256: 'b' * 64,
        );

    test('훅 미설치(기본): 상한과 무관하게 기존 동작', () async {
      await bulk(800);
      await quarantineNew('n1');
      expect(await has('quarantined:n1'), isTrue);
    });

    test('하드 상한(800건)이면 새 격리는 typed storage wait, 원본·기존 행 무변화', () async {
      await bulk(800);
      installQuarantineQuotaAdmission(gc());
      final before = (await h.db.query('v3_client_state')).length;
      await expectLater(quarantineNew('n2'), throwsA(isA<V3Failure>()));
      expect((await h.db.query('v3_client_state')).length, before); // 아무것도 안 썼다
      expect(await has('quarantined:n2'), isFalse);
    });

    test('상한 미만이면 정상 저장, 이미 격리된 event의 재정상화는 상한에서도 막지 않는다', () async {
      installQuarantineQuotaAdmission(gc());
      await quarantineNew('n3');
      expect(await has('quarantined:n3'), isTrue);
      await bulk(800);
      await quarantineNew('n3'); // 같은 event 재호출: marker 이미 있음 → 허용(멱등)
      await expectLater(quarantineNew('n4'), throwsA(isA<V3Failure>()));
    });

    test('다른 scope의 상한은 이 scope를 막지 않는다 (앱 전체 256MiB 미만)', () async {
      for (var i = 0; i < 800; i++) {
        await h.db.insert('v3_client_state',
            {'scope': 'other', 'key': 'qbatch:o$i', 'value': '{}'});
      }
      installQuarantineQuotaAdmission(gc());
      await quarantineNew('n5');
      expect(await has('quarantined:n5'), isTrue);
    });

    test('GC로 건수가 내려가면 다시 허용 (자동 삭제 없이 해결 증거 경로로만)', () async {
      await put('quarantined:$k1', {'r': 1});
      await put('qbatch:$k1', qbatch('rep-1', 1));
      await put('qack:$k1', {'x': 1});
      await deviceEvidence(items);
      await bulk(799); // 800건 = 상한
      installQuarantineQuotaAdmission(gc());
      await expectLater(quarantineNew('n6'), throwsA(isA<V3Failure>()));
      final g = gc();
      await g.recordReopen();
      await g.gcStep();
      await g.recordReopen();
      now = now.add(const Duration(days: 15));
      expect((await g.gcStep()).deleted, 1);
      await quarantineNew('n6');
      expect(await has('quarantined:n6'), isTrue);
    });
  });
}
