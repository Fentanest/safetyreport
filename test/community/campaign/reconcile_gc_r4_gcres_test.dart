import 'package:flutter_test/flutter_test.dart';
import 'reconcile_gc_r4_fixture.dart';

void main() {
  for (final mode in ['valid', 'missing_tuple', 'float_version']) {
    test('GcResolutionV2 complete type $mode', () async {
      final f = Scene();
      await f.open();
      addTearDown(f.close);
      await f.gc().recordReopen(guard: AuthorizedGuard(f.scope));
      await f.gc().gcStep(
        guard: AuthorizedGuard(f.scope),
        budgetTime: const Duration(minutes: 1),
      );
      if (mode != 'valid') {
        await f.mutate('gcres:$k', (m) {
          if (mode == 'missing_tuple') {
            m.remove('tuple');
          } else {
            m['schema_version'] = 2.0;
          }
        });
      }
      f.now = f.now.add(const Duration(days: 15));
      await f.h.reopen();
      await f.gc().recordReopen(guard: AuthorizedGuard(f.scope));
      final result = await f.gc().gcStep(
        guard: AuthorizedGuard(f.scope),
        budgetTime: const Duration(minutes: 1),
      );
      expect(result.deleted, mode == 'valid' ? 1 : 0);
    });
  }
}
