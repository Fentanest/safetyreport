// R3-P2-A 원 반례(reviews/mobile-m1d-f48a394b.md): link와 settlement의 identity/source_id가 양쪽
// 모두 누락이면 null==null로 상관된 것으로 보고 raw를 지우던 결함. 공개 API만 사용하므로
// 이전 SHA의 lib에서도 수정 없이 실행되어 실패/통과를 비교할 수 있다(역검증).
import '../../support/algorithm_sql_runner.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/reconcile_gc.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/wire.dart' show v3Hash;

import 'reconcile_gc_fixture.dart';
import 'reconcile_test_support.dart';

void main() {
  late Harness h;
  var now = t0;
  const item = '99999999-9999-4999-8999-999999999991';
  final q = '$accountId/${'d' * 64}/$gcLocalId';
  final suffix = '${v3Hash(q)}:$item';

  Map<String, Object?> link() => {
    'scope': q,
    'item_id': item,
    'identity': gcIdentity(),
    'source_id': 'rep-1',
    'state': 'ready',
    'event_id': gcK1,
    'source_revision': 1,
  };
  Map<String, Object?> settlement() => {
    'scope': q,
    'item_id': item,
    'identity': gcIdentity(),
    'source_id': 'rep-1',
    'state': 'ready',
    'event_id': gcK1,
    'kind': 'quarantinedDurable',
    'reference': 'quarantined:$gcK1',
  };

  Future<int> deleted() async {
    final g = ReconcileGc(
      writeRunner: algorithmSqlRunner((h.store).db),
      executionGuard: const GcTestGuard(),
      challengePolicy: GcChallengePolicy.disabled,
      store: h.store,
      clock: () => now,
    );
    await g.recordReopen();
    await g.gcStep();
    await g.recordReopen();
    now = now.add(const Duration(days: 15));
    return (await g.gcStep()).deleted;
  }

  Future<bool> hasBatch() async => (await h.db.query(
    'v3_client_state',
    where: 'scope=? AND key=?',
    whereArgs: [gcScope, 'qbatch:$gcK1'],
  )).isNotEmpty;

  setUp(() async {
    h = await gcHarness();
    now = t0;
    await SqlV3State(h.db, gcScope).initialize();
    final items = [gcItem()];
    await h.start(items: items);
    await gcEvidence(h, items);
    await gcQuarantine(h.db);
  });
  tearDown(() => h.dispose());

  for (final field in ['identity', 'source_id']) {
    test('$field가 link·settlement 양쪽 모두 누락 → 삭제 0 (null==null 금지)', () async {
      await gcPut(h.db, gcScope, 'intent_item:$suffix', link()..remove(field));
      await gcPut(
        h.db,
        gcScope,
        'settlement:$suffix',
        settlement()..remove(field),
      );
      expect(await deleted(), 0);
      expect(await hasBatch(), isTrue);
    });
  }

  test('대조: 필드가 모두 있는 완전 상관 settlement → 삭제 1', () async {
    await gcPut(h.db, gcScope, 'intent_item:$suffix', link());
    await gcPut(h.db, gcScope, 'settlement:$suffix', settlement());
    expect(await deleted(), 1);
    expect(await hasBatch(), isFalse);
  });
}
