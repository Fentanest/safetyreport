// AP21 (원 시험: authprod_integration_test.dart:360) — 같은 generation의 교체 DB를
// 옛 lazy factory·ticket이 채택하지 않는다. 유지 public API만으로 단언한다.
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart' as core;
import 'package:safetyreport/community/auth/authorized_sql.dart';
import 'package:safetyreport/community/auth/product_auth_fence.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../support/authorized_sql_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AuthorizedSqlFixture f;
  setUp(() async {
    f = AuthorizedSqlFixture();
    await f.open();
    await f.base.store.setMeta('db_incarnation', 'db-1');
  });
  tearDown(() => f.close());

  test(
    'old lazy factory and opaque ticket do not adopt a replacement DB at the same generation',
    () async {
      var creates = 0;
      final lazy = LazyProductAuthFence(
        f.base.store,
        () => (store, uuid) {
          creates++;
          return ProductAuthFence(store, uuid);
        },
      );
      late AuthTicket original;
      final first = f.port('first')..uuid = 'db-1';
      await core.AuthExecutionContext.run(first, (e) async {
        original = await lazy.captureTicket(
          f.reader,
          execution: e,
          scope: f.scope,
        );
      });
      await f.base.store.setMeta('db_incarnation', 'replacement');
      final second = f.port('second')..uuid = 'replacement';
      await core.AuthExecutionContext.run(second, (e) async {
        await expectLater(
          lazy.captureTicket(f.reader, execution: e, scope: f.scope),
          throwsA(isA<AuthUnavailable>()),
        );
        await expectLater(
          lazy.withAuthWrite<void>(
            ticket: original,
            execution: e,
            action: (tx, wc) async {
              fail('old factory write');
            },
          ),
          throwsA(isA<AuthStale>()),
        );
      });
      expect(creates, 1);
      expect(first.begin, 0);
      expect(second.begin, 0);
    },
  );
}
