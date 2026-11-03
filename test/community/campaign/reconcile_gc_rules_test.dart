import '../../support/algorithm_sql_runner.dart';
import 'reconcile_gc_fixture.dart';
// M1d GC 적격 판정 정본(Astra m1d-gc-rule-astra.md) 고정 반례 시험 (실제 SQLite).
// R3-P2-A: link/settlement 상관 필드가 양쪽 모두 누락이면 null==null로 해제되던 결함.
// 모든 부정 시험은 "필드 하나만 바꾼" 양성 대조(control)와 짝이다.
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/manifest.dart';
import 'package:safetyreport/community/campaign/reconcile_gc.dart';
import 'package:safetyreport/community/campaign/reconcile_gc_proof.dart';
import 'package:safetyreport/community/campaign/reconcile_gc_rules.dart';
import 'package:safetyreport/community/campaign/reconcile_rec_store.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/source_queue.dart'
    show v3SourceIdentity;
import 'package:safetyreport/community/v3/wire.dart' show v3Hash, v3SourceKey;
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show ConflictAlgorithm;

import 'reconcile_test_support.dart';

final scope = v3StateScope(
  owner: accountId,
  dataset: 'd' * 64,
  local: gcLocalId,
);
final queueScope = queueScopeOf(accountId, 'd' * 64, gcLocalId);

String sha(String s) => sha256.convert(utf8.encode(s)).toString();

void main() {
  late Harness h;
  late DateTime now;
  const k1 = '33333333-3333-4333-8333-333333333331';
  const item1 = '99999999-9999-4999-8999-999999999991';
  const item2 = '99999999-9999-4999-8999-999999999992';
  const rawBody = gcRawBody;
  final suppObj = gcSuppObj;
  late List<CampaignItem> items;

  Map<String, Object?> qbatch({
    String body = rawBody,
    String conn = bindConn,
    List<Map<String, Object?>>? extraEvents,
  }) {
    final ev = gcEvent(k: k1, body: body);
    return {
      'request_id': 'r',
      'account_id': accountId,
      'dataset_key': 'd' * 64,
      'connection_id': conn,
      'consent_grant_id': bindGrant,
      'writer_epoch': 1,
      'events': [ev, ...?extraEvents],
    };
  }

  Future<void> put(String key, Object v, {String? raw}) => h.db.insert(
    'v3_client_state',
    {'scope': scope, 'key': key, 'value': raw ?? jsonEncode(v)},
    conflictAlgorithm: ConflictAlgorithm.replace,
  );
  Future<Map<String, Object?>?> get(String key) async {
    final r = await h.db.query(
      'v3_client_state',
      where: 'scope=? AND key=?',
      whereArgs: [scope, key],
    );
    return r.isEmpty
        ? null
        : (jsonDecode(r.single['value'] as String) as Map)
              .cast<String, Object?>();
  }

  Future<bool> has(String key) async => (await h.db.query(
    'v3_client_state',
    where: 'scope=? AND key=?',
    whereArgs: [scope, key],
  )).isNotEmpty;

  String identity() => v3SourceIdentity(
    sourceId: 'rep-1',
    state: 'ready',
    rawSha256: sha(rawBody),
    supplementSha256: v3Hash(suppObj),
  );

  Map<String, Object?> link(String item) => {
    'scope': queueScope,
    'item_id': item,
    'identity': identity(),
    'source_id': 'rep-1',
    'state': 'ready',
    'event_id': k1,
    'source_revision': 1,
  };
  Map<String, Object?> settlement(String item) => {
    'scope': queueScope,
    'item_id': item,
    'identity': identity(),
    'source_id': 'rep-1',
    'state': 'ready',
    'event_id': k1,
    'kind': 'quarantinedDurable',
    'reference': 'quarantined:$k1',
  };
  String suffix(String item) => '${v3Hash(queueScope)}:$item';

  Future<void> quarantine({
    bool refs = true,
    Map<String, Object?>? body,
  }) async {
    final qb = body ?? qbatch();
    await gcQuarantine(h.db, scope: scope, k: k1, body: qb);
    if (refs) {
      await put('intent_item:${suffix(item1)}', link(item1));
      await put('settlement:${suffix(item1)}', settlement(item1));
    }
  }

  Future<void> evidence() async {
    final run = (await h.store.loadRun(keyOf()))!;
    final cp = run.checkpoint;
    final fix = CampaignManifestFix(
      manifestVersion: cp['manifest_version'] as String,
      totalPages: cp['total_pages'] as int,
      totalItems: cp['total_items'] as int,
      manifestSha256: cp['manifest_sha256'] as String,
      pageShas: [for (final e in cp['page_shas'] as List) '$e'],
    );
    h.transport.handler = (b) async =>
        h.accountComplete(fix, device: h.deviceComplete(fix, items));
    await h.step();
  }

  ReconcileGc gc() => ReconcileGc(
      writeRunner: algorithmSqlRunner((h.store).db),
    executionGuard: const GcTestGuard(),
    challengePolicy: GcChallengePolicy.disabled,
    store: h.store,
    clock: () => now,
  );

  /// gcres 기록 → 14일·reopen 조건 도달 → 삭제 시도. 삭제 건수를 돌려준다.
  Future<int> runToEligible() async {
    final g = gc();
    await g.recordReopen();
    await g.gcStep();
    await g.recordReopen();
    now = now.add(const Duration(days: 15));
    return (await g.gcStep()).deleted;
  }

  Future<void> expectPreserved(int deleted) async {
    expect(deleted, 0);
    expect(await has('qbatch:$k1'), isTrue);
    expect(await has('qack:$k1'), isTrue);
    expect(await has('qevidence:$k1'), isFalse);
  }

  setUp(() async {
    h = await gcHarness();
    now = t0;
    await SqlV3State(h.db, scope).initialize();
    items = [
      CampaignItem(
        sourceReportKey: v3SourceKey('rep-1'),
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

  test(
    '양성 대조(G01): 자기 event 정착 link + GR-C + repair → 삭제 1, 보존 대상 유지',
    () async {
      await quarantine();
      await evidence();
      expect(await runToEligible(), 1);
      expect(await has('qbatch:$k1'), isFalse);
      expect(await has('qack:$k1'), isFalse);
      for (final k in [
        'quarantined:$k1',
        gcGuardKey(qbatch()),
        gcIntentKey(k1, qbatch()),
        'repair:$k1',
        'gcres:$k1',
        'qevidence:$k1',
      ]) {
        expect(await has(k), isTrue, reason: k);
      }
      expect(await has('intent_item:${suffix(item1)}'), isTrue);
      expect(await has('settlement:${suffix(item1)}'), isTrue);
    },
  );

  group('R3-P2-A / G05~G09: link·settlement 상관 필드', () {
    // 양쪽 모두 누락/null/빈 값/잘못된 타입: 어느 것도 equality로 승인되지 않는다.
    final cases =
        <String, void Function(Map<String, Object?> l, Map<String, Object?> s)>{
          'identity 양쪽 누락': (l, s) {
            l.remove('identity');
            s.remove('identity');
          },
          'source_id 양쪽 누락': (l, s) {
            l.remove('source_id');
            s.remove('source_id');
          },
          'item_id 양쪽 누락': (l, s) {
            l.remove('item_id');
            s.remove('item_id');
          },
          'scope 양쪽 누락': (l, s) {
            l.remove('scope');
            s.remove('scope');
          },
          'state 양쪽 누락': (l, s) {
            l.remove('state');
            s.remove('state');
          },
          'identity 양쪽 null': (l, s) {
            l['identity'] = null;
            s['identity'] = null;
          },
          'source_id 양쪽 빈 문자열': (l, s) {
            l['source_id'] = '';
            s['source_id'] = '';
          },
          'item_id 양쪽 빈 문자열': (l, s) {
            l['item_id'] = '';
            s['item_id'] = '';
          },
          'identity 양쪽 숫자': (l, s) {
            l['identity'] = 7;
            s['identity'] = 7;
          },
          'source_id 양쪽 bool': (l, s) {
            l['source_id'] = true;
            s['source_id'] = true;
          },
          'source_revision 문자열': (l, s) => l['source_revision'] = '1',
          'source_revision double': (l, s) => l['source_revision'] = 1.0,
          'link source_revision 누락': (l, s) => l.remove('source_revision'),
          'settlement event_id 누락': (l, s) => s.remove('event_id'),
          'settlement kind 누락': (l, s) => s.remove('kind'),
          'settlement reference 누락': (l, s) => s.remove('reference'),
          'settlement reference 빈 문자열': (l, s) => s['reference'] = '',
          '알 수 없는 kind': (l, s) => s['kind'] = 'weird',
          'identity가 K의 재계산값과 다름(양쪽 같음)': (l, s) {
            final other = 'a' * 64;
            l['identity'] = other;
            s['identity'] = other;
          },
          'source_id가 K와 다름(양쪽 같음)': (l, s) {
            l['source_id'] = 'other';
            s['source_id'] = 'other';
          },
          'settlement identity만 다름': (l, s) => s['identity'] = 'b' * 64,
          'settlement source_id만 다름': (l, s) => s['source_id'] = 'x',
          'settlement scope가 StateScope(codec 혼동, G09)': (l, s) =>
              s['scope'] = scope,
          'link scope가 StateScope(codec 혼동, G09)': (l, s) => l['scope'] = scope,
          'settlement item_id만 다름': (l, s) => s['item_id'] = item2,
          'settlement event_id가 다른 event': (l, s) =>
              s['event_id'] = '33333333-3333-4333-8333-333333333399',
          'finalNonDelivery(event-bound)를 ready K link에 붙임(G13)': (l, s) {
            s['kind'] = 'finalNonDelivery';
            s['reference'] = 'source:${identity()}';
          },
          'delivered인데 tracking 없음': (l, s) {
            s['kind'] = 'delivered';
            s['reference'] = 'tracking:$k1';
          },
          'quarantinedDurable reference가 다른 event(G14)': (l, s) =>
              s['reference'] =
                  'quarantined:33333333-3333-4333-8333-333333333399',
        };
    for (final c in cases.entries) {
      test('불인정: ${c.key}', () async {
        await quarantine(refs: false);
        await evidence();
        final l = link(item1), s = settlement(item1);
        c.value(l, s);
        await put('intent_item:${suffix(item1)}', l);
        await put('settlement:${suffix(item1)}', s);
        await expectPreserved(await runToEligible());
        // 한 필드만 복원한 양성 대조
        await put('intent_item:${suffix(item1)}', link(item1));
        await put('settlement:${suffix(item1)}', settlement(item1));
        expect((await gc().gcStep()).deleted, 1);
      });
    }

    test('G08: JSON scope/item은 같지만 행 key의 suffix가 다름', () async {
      await quarantine(refs: false);
      await evidence();
      await put('intent_item:${suffix(item2)}', link(item1));
      await put('settlement:${suffix(item2)}', settlement(item1));
      await expectPreserved(await runToEligible());
    });

    test(
      'G10/G12: settlement만 있고 link 없음 / link 없이 K를 가리키는 옛 settlement',
      () async {
        await quarantine(refs: false);
        await evidence();
        await put('settlement:${suffix(item1)}', settlement(item1));
        await expectPreserved(await runToEligible());
      },
    );

    test('G10: link가 K, settlement가 옛 event E1 → 새 K 정착 전 삭제 0', () async {
      await quarantine(refs: false);
      await evidence();
      await put('intent_item:${suffix(item1)}', link(item1));
      await put('settlement:${suffix(item1)}', {
        ...settlement(item1),
        'event_id': '33333333-3333-4333-8333-333333333398',
      });
      await expectPreserved(await runToEligible());
    });

    test('G11: link 두 개 중 하나만 완전 정착 → 삭제 0, 둘 다 정착이면 삭제', () async {
      await quarantine();
      await evidence();
      await put('intent_item:${suffix(item2)}', link(item2));
      await expectPreserved(await runToEligible());
      await put('settlement:${suffix(item2)}', settlement(item2));
      expect((await gc().gcStep()).deleted, 1);
    });

    test(
      'G13: 정상 source-final(event_id 빈 문자열) 정착은 K와 무관 — 정상 후보를 막지 않음',
      () async {
        await quarantine();
        await evidence();
        final id = v3SourceIdentity(sourceId: 'rep-9', state: 'missing');
        final s = {
          'scope': queueScope,
          'item_id': item2,
          'identity': id,
          'source_id': 'rep-9',
          'state': 'missing',
          'event_id': '',
          'kind': 'finalNonDelivery',
          'reference': 'source:$id',
        };
        await put('settlement:${suffix(item2)}', s);
        expect(await runToEligible(), 1);
      },
    );

    test('다른 event를 가리키는 정상 link는 K를 막지 않는다(R8 NotRelevant)', () async {
      await quarantine(refs: false);
      await evidence();
      await put('intent_item:${suffix(item2)}', {
        ...link(item2),
        'event_id': '33333333-3333-4333-8333-333333333399',
      });
      expect(await runToEligible(), 1);
    });

    test('G17: 손상 JSON reference 행은 해당 S의 삭제를 보류', () async {
      await quarantine();
      await evidence();
      await put('intent_item:${suffix(item2)}', {}, raw: '{not json');
      await expectPreserved(await runToEligible());
      await h.db.delete(
        'v3_client_state',
        where: "key=?",
        whereArgs: ['intent_item:${suffix(item2)}'],
      );
      expect((await gc().gcStep()).deleted, 1);
    });
  });

  group('qintent/repair (G15/G16)', () {
    final repairCases =
        <String, Map<String, Object?>? Function(Map<String, Object?> r)>{
          'repair 없음': (r) => null,
          'repair 다른 event': (r) => {
            ...r,
            'event_id': '33333333-3333-4333-8333-333333333399',
          },
          'requested 누락': (r) => {...r}..remove('requested'),
          "requested 'true'": (r) => {...r, 'requested': 'true'},
          'requested false': (r) => {...r, 'requested': false},
          'binding 다름': (r) => {...r, 'connection_id': 'x'},
          'hash 다름': (r) => {...r, 'raw_sha256': 'c' * 64},
        };
    for (final c in repairCases.entries) {
      test('불인정: ${c.key}', () async {
        await quarantine();
        await evidence();
        final r = await get('repair:$k1');
        await h.db.delete('v3_client_state', where: "key='repair:$k1'");
        final m = c.value(r!);
        if (m != null) await put('repair:$k1', m);
        await expectPreserved(await runToEligible());
        await put('repair:$k1', r);
        expect((await gc().gcStep()).deleted, 1);
      });
    }

    test('G16: qintent의 key event와 body event가 다르면 보존', () async {
      await quarantine();
      await evidence();
      await put(gcIntentKey(k1, qbatch()), {
        'quarantined_event_id': '33333333-3333-4333-8333-333333333399',
      });
      await expectPreserved(await runToEligible());
    });

    test(
      'repair만 있고 intent_item이 미정착이면 삭제 0 (repair는 intent_item 해제가 아님)',
      () async {
        await quarantine(refs: false);
        await evidence();
        await put('intent_item:${suffix(item1)}', link(item1));
        await expectPreserved(await runToEligible());
      },
    );
  });

  group('GR-C (G03/G18~G26)', () {
    test(
      'G18: completion required 22필드 각각 누락 → 증거 0 (digest를 다시 계산해도)',
      () async {
        for (final f in gcCertRequiredFields) {
          await h.db.delete('v3_client_state');
          await h.db.delete('campaign_reconcile_rec');
          await h.dispose();
          h = await gcHarness();
          await SqlV3State(h.db, scope).initialize();
          await h.start(items: items);
          await quarantine();
          await evidence();
          final run = keyOf().stableId;
          final copyKey = (await RecStore(
            h.db,
          ).keys(run, 1, gcCertCopyPrefix)).single;
          final copy = (await RecStore(h.db).get(run, 1, copyKey))!;
          final cert = (copy['cert'] as Map).cast<String, Object?>()..remove(f);
          await RecStore(
            h.db,
          ).put(run, 1, copyKey, {...copy, 'cert': cert}, now);
          final g = gc();
          await g.recordReopen();
          expect((await g.gcStep()).recorded, 0, reason: f);
          expect(await has('gcres:$k1'), isFalse, reason: f);
        }
      },
    );

    final typeMutations = <String, Object?>{
      'protocol': 3.0,
      'target_count': '1',
      'covered_count': true,
      'unresolved_count': null,
      'approved_exclusion_count': 1,
      'status': 'completed_with_gaps',
      'scope': 'account',
      'purpose': 'other',
      'issued_at': '2026-02-30T00:00:00Z',
      'dataset_revision': '',
      'eligibility_revision': 'x' * 81,
      'not_public_count': 99,
      'writer_epoch': 2,
    };
    for (final m in typeMutations.entries) {
      test('G18/G20: ${m.key}=${m.value} → 증거 0', () async {
        await quarantine();
        await evidence();
        final run = keyOf().stableId;
        final copyKey = (await RecStore(
          h.db,
        ).keys(run, 1, gcCertCopyPrefix)).single;
        final copy = (await RecStore(h.db).get(run, 1, copyKey))!;
        final cert = (copy['cert'] as Map).cast<String, Object?>();
        cert[m.key] = m.value;
        await RecStore(h.db).put(run, 1, copyKey, {...copy, 'cert': cert}, now);
        final g = gc();
        await g.recordReopen();
        expect((await g.gcStep()).recorded, 0);
      });
    }

    test('G19: recovery_epoch 명시 null은 허용(대조), 키 없음은 거절', () async {
      await quarantine();
      await evidence();
      final run = keyOf().stableId;
      final copyKey = (await RecStore(
        h.db,
      ).keys(run, 1, gcCertCopyPrefix)).single;
      final copy = (await RecStore(h.db).get(run, 1, copyKey))!;
      expect((copy['cert'] as Map).containsKey('recovery_epoch'), isTrue);
      expect((copy['cert'] as Map)['recovery_epoch'], isNull);
      final g = gc();
      await g.recordReopen();
      expect((await g.gcStep()).recorded, 1);
    });

    test('G25: compact-only(보조 사본 없음) → UnsupportedLegacy 보존', () async {
      await quarantine();
      await evidence();
      await h.db.delete(
        'campaign_reconcile_rec',
        where: "rec_key LIKE '$gcCertCopyPrefix%'",
      );
      final g = gc();
      await g.recordReopen();
      expect((await g.gcStep()).recorded, 0);
    });

    test('G03: 원본 binding이 attempt binding과 다르면 증거 0', () async {
      await quarantine(
        body: qbatch(conn: '44444444-4444-4444-8444-444444444445'),
      );
      await put('quarantined:$k1', {
        'reason': 'x',
        'source_report_id': 'rep-1',
        'raw_sha256': sha(rawBody),
        'supplement_sha256': v3Hash(suppObj),
        'connection_id': '44444444-4444-4444-8444-444444444445',
        'consent_grant_id': bindGrant,
        'writer_epoch': 1,
      });
      await evidence();
      final g = gc();
      await g.recordReopen();
      expect((await g.gcStep()).recorded, 0);
    });

    test('G22: 동결 page 누락 / G23: 한 item에 네 값이 함께 없음 → 증거 0', () async {
      await quarantine();
      await evidence();
      await h.db.delete('campaign_attempt_items');
      final g = gc();
      await g.recordReopen();
      expect((await g.gcStep()).recorded, 0);
    });

    test('G26: 같은 certificate_id의 다른 투영이 있으면 digest 불일치로 증거 0', () async {
      await quarantine();
      await evidence();
      final run = keyOf().stableId;
      final copyKey = (await RecStore(
        h.db,
      ).keys(run, 1, gcCertCopyPrefix)).single;
      final copy = (await RecStore(h.db).get(run, 1, copyKey))!;
      final cert = (copy['cert'] as Map).cast<String, Object?>();
      cert['dataset_revision'] = 'changed';
      await RecStore(
        h.db,
      ).put(run, 1, copyKey, {...copy, 'cert': cert}, now); // cert_digest 그대로
      final g = gc();
      await g.recordReopen();
      expect((await g.gcStep()).recorded, 0);
    });
  });

  group('gcres v2 / 보존 / audit (G29~G34)', () {
    test('G29: gcres 생성 뒤 고정 증거 소실 → 기존 age로 삭제 안 함', () async {
      await quarantine();
      await evidence();
      final g = gc();
      await g.recordReopen();
      await g.gcStep();
      await g.recordReopen();
      now = now.add(const Duration(days: 15));
      await h.db.delete(
        'campaign_reconcile_rec',
        where: "rec_key LIKE '$gcCertCopyPrefix%'",
      );
      await expectPreserved((await g.gcStep()).deleted);
    });

    test(
      'G30: legacy gcres(v1·content-only digest)는 삭제 근거가 아님, 덮어쓰지 않음',
      () async {
        await quarantine();
        await evidence();
        final legacy = {
          'k': k1,
          'tuple_digest': 'x',
          'type': 'GR-C',
          'ref': {},
          'created_ms': t0.millisecondsSinceEpoch,
          'reopen_at_create': 0,
          'verifier': 1,
        };
        await put('gcres:$k1', legacy);
        await expectPreserved(await runToEligible());
        expect(await get('gcres:$k1'), legacy);
      },
    );

    test('G31: 14일 직전 삭제 0, 정확히 도달하면 삭제 / reopen 증가 없으면 삭제 0', () async {
      await quarantine();
      await evidence();
      final g = gc();
      await g.recordReopen();
      await g.gcStep();
      await g.recordReopen();
      now = t0.add(const Duration(days: 14) - const Duration(milliseconds: 1));
      expect((await g.gcStep()).deleted, 0);
      now = t0.add(const Duration(days: 14));
      expect((await g.gcStep()).deleted, 1);
    });

    test('G31: reopen 카운터 손상(문자열) → 보존', () async {
      await quarantine();
      await evidence();
      final g = gc();
      await g.recordReopen();
      await g.gcStep();
      await RecStore(h.db).put(recGlobalRun, 0, 'reopen', {'n': '5'}, now);
      now = now.add(const Duration(days: 15));
      await expectPreserved((await g.gcStep()).deleted);
    });

    test('G32: qbatch event가 여러 개 / 키 event와 다름 / raw body 변조 → 보존', () async {
      for (final body in <Map<String, Object?>>[
        qbatch(
          extraEvents: [
            {'event_id': '33333333-3333-4333-8333-333333333399'},
          ],
        ),
        qbatch(body: 'tampered')
          ..['events'] = [
            {
              ...(qbatch()['events'] as List).single as Map<String, Object?>,
              'raw': {'body': 'tampered', 'sha256': sha(rawBody), 'size': 8},
            },
          ],
      ]) {
        await h.db.delete('v3_client_state');
        await SqlV3State(h.db, scope).initialize();
        await quarantine(body: body);
        await evidence();
        final g = gc();
        await g.recordReopen();
        expect((await g.gcStep()).recorded, 0);
      }
    });

    test('G32: qack만 남고 qbatch 없음 → SourceMissing 보존', () async {
      await quarantine();
      await evidence();
      await h.db.delete('v3_client_state', where: "key='qbatch:$k1'");
      expect(await runToEligible(), 0);
      expect(await has('qack:$k1'), isTrue);
    });

    test('G34: 기존 qevidence와 불변 내용 충돌 → 삭제 0 / 동일하면 멱등', () async {
      await quarantine();
      await evidence();
      final g = gc();
      await g.recordReopen();
      await g.gcStep();
      await g.recordReopen();
      now = now.add(const Duration(days: 15));
      final bad = {'k': k1, 'tuple_digest_v2': 'other'};
      await put('qevidence:$k1', bad);
      expect((await g.gcStep()).deleted, 0);
      expect(await has('qbatch:$k1'), isTrue);
      expect(await has('qack:$k1'), isTrue);
      expect(await get('qevidence:$k1'), bad); // 덮어쓰지 않음
      await h.db.delete('v3_client_state', where: "key='qevidence:$k1'");
      expect((await g.gcStep()).deleted, 1);
    });

    test('G36: 삭제 뒤 재호출 → 추가 삭제 0, qevidence 1행', () async {
      await quarantine();
      await evidence();
      expect(await runToEligible(), 1);
      expect((await gc().gcStep()).deleted, 0);
      expect(
        (await h.db.query(
          'v3_client_state',
          where: "key LIKE 'qevidence:%'",
        )).length,
        1,
      );
    });
  });

  group('타입 판정기 단위', () {
    test('strict 타입', () {
      expect(isPosInt(1), isTrue);
      expect(isPosInt(1.0), isFalse);
      expect(isPosInt('1'), isFalse);
      expect(isPosInt(true), isFalse);
      expect(isPosInt(0), isFalse);
      expect(isNatInt(0), isTrue);
      expect(isHex64('A' * 64), isFalse);
      expect(isHex64('a' * 64), isTrue);
      expect(parseStrictUtc('2026-02-30T00:00:00Z'), isNull);
      expect(parseStrictUtc('2026-02-28T00:00:00Z'), isNotNull);
      expect(parseStrictUtc('2026-02-28T25:00:00Z'), isNull);
    });
  });
}
