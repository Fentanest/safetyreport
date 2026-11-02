import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/reconcile_rec_store.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'reconcile_test_support.dart' as s;
import 'reconcile_gc_r4_fixture.dart';

void main() {
  for (final field in ['none', 'identity', 'source_id']) {
    test(
      'original null correlation with fully valid target $field',
      () async {
        final f = Scene();
        await f.open();
        addTearDown(f.close);
        await f.addRef();
        if (field != 'none') {
          final suffix = '${v3Hash(f.q)}:$itemId';
          await f.mutate('intent_item:$suffix', (m) => m.remove(field));
          await f.mutate('settlement:$suffix', (m) => m.remove(field));
        }
        final result = await f.collect();
        expect(result.$2, field == 'none' ? 1 : 0);
      },
    );
  }
  test('malformed canonical body is Keep not unhandled cast', () async {
    final f = Scene();
    await f.open();
    addTearDown(f.close);
    final rid = f.h.transport.bodies.single['request_id'] as String;
    final rec = RecStore(f.h.db), key = s.keyOf().stableId;
    final row = (await rec.get(key, 1, 'req:$rid'))!;
    row['canonical_body'] = [];
    await rec.put(key, 1, 'req:$rid', row, f.now);
    final result = await f.collect();
    expect(result.$2, 0);
  });
}
