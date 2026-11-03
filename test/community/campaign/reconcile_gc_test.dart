import '../../support/algorithm_sql_runner.dart';
import 'reconcile_gc_fixture.dart';
// M1d D32 GC·총량 경보·gc_state CAS 시험 (실제 SQLite).
import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/manifest.dart';
import 'package:safetyreport/community/campaign/reconcile_cert.dart';
import 'package:safetyreport/community/campaign/reconcile_gc.dart';
import 'package:safetyreport/community/campaign/reconcile_gc_receipts.dart';
import 'package:safetyreport/community/campaign/reconcile_model.dart';
import 'package:safetyreport/community/campaign/reconcile_rec_store.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/client.dart' show V3Failure;
import 'package:safetyreport/community/v3/wire.dart' show v3Hash, v3SourceKey;

import 'reconcile_test_support.dart';

// K의 scope는 run의 (account, dataset, local)에서 파생되는 값이어야 GR-C가 소유를 인정한다.
final scope = v3StateScope(
  owner: accountId,
  dataset: 'd' * 64,
  local: gcLocalId,
);

void main() {
  late Harness h;
  late DateTime now;
  const k1 = '33333333-3333-4333-8333-333333333331';

  /// 원본 body에서 sha/size를 실제로 계산한다(재계산 검증을 통과하는 정상 fixture).
  String sha(String s) => sha256.convert(utf8.encode(s)).toString();
  const rawBody = gcRawBody;
  Map<String, Object?> suppObj = gcSuppObj;

  Map<String, Object?> qbatch(
    String sourceId,
    int rev, {
    String body = rawBody,
    String? eventId,
    String conn = bindConn,
    String grant = bindGrant,
  }) => {
    'request_id': 'r',
    'account_id': accountId,
    'dataset_key': 'd' * 64,
    'connection_id': conn,
    'consent_grant_id': grant,
    'writer_epoch': 1,
    'events': [gcEvent(k: eventId ?? k1, sid: sourceId, rev: rev, body: body)],
  };

  Map<String, Object?> markerOf(Map<String, Object?> qb) {
    final e = (qb['events'] as List).single as Map;
    return {
      'reason': 'x',
      'source_report_id': e['source_report_id'],
      'raw_sha256': (e['raw'] as Map)['sha256'],
      'supplement_sha256': e['supplement_sha256'],
      'connection_id': qb['connection_id'],
      'consent_grant_id': qb['consent_grant_id'],
      'writer_epoch': qb['writer_epoch'],
    };
  }

  Map<String, Object?> repairOf(String k, Map<String, Object?> qb) => {
    ...markerOf(qb),
    'event_id': k,
    'requested': true,
  };

  Future<void> put(String key, Map<String, Object?> v, {String? sc}) =>
      h.db.insert('v3_client_state', {
        'scope': sc ?? scope,
        'key': key,
        'value': jsonEncode(v),
      });
  Future<bool> has(String key, {String? sc}) async => (await h.db.query(
    'v3_client_state',
    where: 'scope=? AND key=?',
    whereArgs: [sc ?? scope, key],
  )).isNotEmpty;

  /// 정상 격리: marker·qbatch·qack·qguard·qintent. repair=true면 repair 요청도 둔다.
  Future<void> quarantine(
    String k,
    Map<String, Object?> body, {
    bool repair = true,
  }) async {
    await gcQuarantine(h.db, scope: scope, k: k, body: body, repair: repair);
  }

  /// 실제 정착 경로(step)로 device certificate를 저장한다 → cert:device + cert_gc_v2 + done.
  Future<void> deviceEvidence(List<CampaignItem> its) async {
    final fix = (await h.store.loadRun(keyOf()))!;
    final cp = jsonDecode(jsonEncode(fix.checkpoint)) as Map<String, Object?>;
    final cfix = CampaignManifestFix(
      manifestVersion: cp['manifest_version'] as String,
      totalPages: cp['total_pages'] as int,
      totalItems: cp['total_items'] as int,
      manifestSha256: cp['manifest_sha256'] as String,
      pageShas: [for (final e in cp['page_shas'] as List) '$e'],
    );
    h.transport.handler = (b) async =>
        h.accountComplete(cfix, device: h.deviceComplete(cfix, its));
    await h.step();
  }

  ReconcileGc gc({
    Duration minAge = const Duration(days: 14),
    ChdispGate? gate,
    GcNormalEvidence? normal,
  }) => ReconcileGc(
      writeRunner: algorithmSqlRunner((h.store).db),
    executionGuard: const GcTestGuard(),
    challengePolicy: gate == null
        ? GcChallengePolicy.disabled
        : GcChallengePolicy.requireDisposition,
    store: h.store,
    clock: () => now,
    minAge: minAge,
    chdispGate: gate,
    normalEvidence: normal,
  );

  Future<void> bulk(int n) async {
    final b = h.db.batch();
    for (var i = 0; i < n; i++) {
      b.insert('v3_client_state', {
        'scope': scope,
        'key': 'qbatch:e$i',
        'value': jsonEncode({'x': i}),
      });
    }
    await b.commit(noResult: true);
  }

  late List<CampaignItem> items;
  setUp(() async {
    h = await gcHarness();
    now = t0;
    await SqlV3State(h.db, scope).initialize();
    // 내용: sourceId 'rep-1' → key v3SourceKey, rev 1
    final key1 = v3SourceKey('rep-1');
    items = [
      CampaignItem(
        sourceReportKey: key1,
        rawSha256: sha(rawBody),
        supplementSha256: v3Hash(suppObj),
        contentRevision: 1,
        state: 'candidate',
        exclusionReason: null,
      ),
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

  test(
    'GR-C 정상: gcres 기록 → 14일·reopen 전에는 삭제 0 → 조건 충족 시 qevidence 선삽입 후 삭제',
    () async {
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
      expect(await has(gcGuardKey(qbatch('rep-1', 1))), isTrue);
      expect(await has('gcres:$k1'), isTrue);
      final ev = (await h.db.query(
        'v3_client_state',
        where: 'scope=? AND key=?',
        whereArgs: [scope, 'qevidence:$k1'],
      )).single;
      expect(jsonDecode(ev['value'] as String)['raw_sha256'], sha(rawBody));
      // 멱등: 다시 돌려도 추가 삭제 0, qevidence 1행
      r = await g.gcStep();
      expect(r.deleted, 0);
    },
  );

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
    await h.db.delete('v3_client_state', where: "key='repair:$k1'");
    expect((await g.gcStep()).deleted, 0);
    await put('repair:$k1', repairOf(k1, qbatch('rep-1', 1)));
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
      "CREATE TRIGGER fail_del BEFORE DELETE ON v3_client_state WHEN OLD.key LIKE 'qbatch:%' BEGIN SELECT RAISE(ABORT,'boom'); END",
    );
    final failed = await g.gcStep();
    expect(failed.deleted, 0);
    expect(failed.remaining, isTrue);
    expect(await has('qbatch:$k1'), isTrue);
    expect(await has('qack:$k1'), isTrue);
    expect(await has('qevidence:$k1'), isFalse); // qevidence도 롤백
    await h.db.execute('DROP TRIGGER fail_del');
    expect((await g.gcStep()).deleted, 1);
    final ev = await h.db.query(
      'v3_client_state',
      where: "key LIKE 'qevidence:%'",
    );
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
    await h.db.delete(
      'v3_client_state',
      where: "key IN (${List.filled(30, '?').join(',')})",
      whereArgs: [for (var i = 0; i < 30; i++) 'qbatch:e$i'],
    );
    q = await g.evaluateQuota(h.db);
    expect(q.softExceeded, isTrue);
    await h.db.delete(
      'v3_client_state',
      where: "key IN (${List.filled(20, '?').join(',')})",
      whereArgs: [for (var i = 30; i < 50; i++) 'qbatch:e$i'],
    );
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
    expect(
      (await h.db.query(
        'v3_client_state',
        where: "key LIKE 'qbatch:%'",
      )).length,
      800,
    );
  });

  test(
    'gc_state CAS: GC 관측 후 terminal 신호가 commit되면 옛 due 저장은 거절, 신호 보존',
    () async {
      final rec = RecStore(h.db);
      final g0 = (await rec.readGc()).reqGen;
      await rec.signalGc(now); // terminal 신호
      final saved = await rec.casGcDue(
        g0,
        now.add(const Duration(hours: 24)).millisecondsSinceEpoch,
        now,
      );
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
      expect(
        await RecStore(h.db).casGcDue(
          g1,
          now.add(const Duration(hours: 24)).millisecondsSinceEpoch,
          now,
        ),
        isTrue,
      );
      expect(
        ((await nextGcDue(h.store, now: now)) as RunnableAt).at,
        now.add(const Duration(hours: 24)),
      );
    },
  );

  test('gcStep: 예산 소진은 1초 뒤, 후보 없으면 24시간 뒤 due (eval 세대 소비)', () async {
    final g = gc();
    final r = await g.gcStep();
    expect(r.remaining, isFalse);
    expect(
      ((await nextGcDue(h.store, now: now)) as RunnableAt).at,
      now.add(const Duration(hours: 24)),
    );
  });

  group('GR-N 어댑터 (M1c receipt)', () {
    const e2 = '66666666-6666-4666-8666-666666666666';
    const rc1 = '77777777-7777-4777-8777-777777777771';
    const rc2 = '77777777-7777-4777-8777-777777777772';
    Map<String, Object?> body(String sid, int rev) => qbatch(sid, rev);
    Future<void> kRows() => quarantine(k1, body('rep-1', 1));
    Future<void> e2Rows({
      String status = 'stored',
      bool validated = true,
      bool attested = true,
      String state = 'published',
      String rid = rc1,
      String receiptRid = rc1,
      String sid = 'rep-1',
      int rev = 1,
      Map<String, Object?>? binding,
      bool quarantinedE2 = false,
      String? contentRaw,
    }) async {
      final content = {
        'source_report_key': v3SourceKey(sid),
        'raw_sha256': contentRaw ?? sha(rawBody),
        'supplement_sha256': v3Hash(suppObj),
        'content_revision': rev,
      };
      await put('tracking:$e2', {
        'event_id': e2,
        'purpose': 'upload',
        'head_namespace': '',
        'event': {
          'event_id': e2,
          'source_report_id': sid,
          'source_revision': rev,
          'raw': {'sha256': sha(rawBody)},
          'supplement_sha256': v3Hash(suppObj),
        },
        'ack': {
          'protocol': 3,
          'dataset_revision': '1',
          'eligibility_revision': '1',
          'request_id': '88888888-8888-4888-8888-888888888881',
          'request_digest': 'e' * 64,
          'results': [
            {
              'event_id': e2,
              'status': status,
              'parse_status': 'pending',
              'publication_status': 'pending',
              'not_public_reason': null,
              'durable': true,
              'attested': true,
              'receipt_id': rid,
              'content': content,
            },
          ],
        },
        'request_id': '88888888-8888-4888-8888-888888888881',
        'request_digest': 'e' * 64,
        'account_id': accountId,
        'dataset_key': 'd' * 64,
        'binding':
            binding ??
            {
              'connection_id': bindConn,
              'consent_grant_id': bindGrant,
              'writer_epoch': 1,
            },
      });
      await put('receipt:$e2', {
        'event_id': e2,
        'receipt_id': receiptRid,
        'state': state,
        'attested': attested,
        '_validated': validated,
        '_ack_bound': true,
        '_binding': v3Hash(
          binding ??
              {
                'connection_id': bindConn,
                'consent_grant_id': bindGrant,
                'writer_epoch': 1,
              },
        ),
        '_head_namespace': '',
        'content': content,
        'not_public_reason': null,
      });
      final tracking = (await SqlV3State(h.db, scope).read('tracking:$e2'))!;
      await put('ack:$e2', {
        ...(tracking['ack'] as Map).cast<String, Object?>(),
        'challenge': null,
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
      await kRows();
      await e2Rows();
      expect(await gcAll(grn()), 1);
      final res = (await h.db.query(
        'v3_client_state',
        where: 'scope=? AND key=?',
        whereArgs: [scope, 'gcres:$k1'],
      )).single;
      expect(jsonDecode(res['value'] as String)['type'], 'GR-N');
    });

    for (final c in <String, Future<void> Function()>{
      'receipt state가 published 아님': () => e2Rows(state: 'pending'),
      'attested=false': () => e2Rows(attested: false),
      '_validated 아님': () => e2Rows(validated: false),
      'ACK rejected': () => e2Rows(status: 'rejected'),
      'ACK quarantined': () => e2Rows(status: 'quarantined'),
      'receipt_id 불일치': () => e2Rows(receiptRid: rc2),
      '다른 revision': () => e2Rows(rev: 2),
      '다른 content(raw)': () => e2Rows(contentRaw: 'f' * 64),
      '다른 binding': () => e2Rows(
        binding: {
          'connection_id': bindConn.replaceFirst('4', '5'),
          'consent_grant_id': bindGrant,
          'writer_epoch': 1,
        },
      ),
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
      await kRows();
      await put('tracking:$k1', {
        'event': {'source_report_id': 'rep-1', 'source_revision': 1},
      });
      expect(await gcAll(grn()), 0);
    });

    test('삭제 직전 재검증: E2 receipt가 사라지면 삭제 0', () async {
      await kRows();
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
      rawSha256: sha(rawBody),
      supplementSha256: v3Hash(suppObj),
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
        await h.db.insert('v3_client_state', {
          'scope': 'other',
          'key': 'qbatch:o$i',
          'value': '{}',
        });
      }
      installQuarantineQuotaAdmission(gc());
      await quarantineNew('n5');
      expect(await has('quarantined:n5'), isTrue);
    });

    test('GC로 건수가 내려가면 다시 허용 (자동 삭제 없이 해결 증거 경로로만)', () async {
      await quarantine(k1, qbatch('rep-1', 1));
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
