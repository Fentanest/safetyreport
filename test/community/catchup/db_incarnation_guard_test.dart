// P3-2 DB 식별값(db_incarnation) 보호 — authprod_incarnation_followup_test의
// M2 engine 차량이 삭제되어 유지 public API로 다시 쓴다. 원 단언과 1:1이다:
// 불일치 → 쓰기 거부·롤백·불변 투영 보존. M2 outcome enum 매핑과 tx 중 명시 재조회는
// 삭제 엔진의 것이라, 유지 fence의 capture/checkInTx 거부 코드(db_replaced) 단언으로 둔다.
// 요구 자체(불일치 DB에 쓰지 않고 기존 기록을 보존)는 같다.
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/authorized_sql.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../support/authorized_sql_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AuthorizedSqlFixture f;
  setUp(() async {
    f = AuthorizedSqlFixture();
    await f.open();
  });
  tearDown(() => f.close());

  Future<List<Map<String, Object?>>> journal() => f.base.store.db.rawQuery(
    'SELECT k, v FROM probe ORDER BY k',
  );
  Future<String?> incarnation() =>
      f.base.store.meta('db_incarnation');
  Future<List<Map<String, Object?>>> authority() =>
      f.base.store.db.rawQuery(
        'SELECT * FROM auth_authority ORDER BY id',
      );

  test(
    'prepared ticket then DB replacement immediately before writer is denied, storage preserved',
    () async {
      await f.base.store.db.insert('probe', {'k': 'keep', 'v': 'v1'});
      final before = await journal();
      final beforeAuthority = await authority();
      expect(before, hasLength(1));
      // capture 전에 교체: capture 경로 거부.
      await f.base.store.setMeta('db_incarnation', 'replacement');
      await f.inUnit('w', (e) async {
        await expectLater(
          f.capture(e),
          throwsA(
            isA<AuthUnavailable>().having(
              (x) => x.reason,
              'reason',
              'db_replaced',
            ),
          ),
        );
      });
      expect(await incarnation(), 'replacement');
      expect(await journal(), before);
      expect(await authority(), beforeAuthority);
    },
  );

  test(
    'DB replacement after capture is denied at tx entry and rolled back before body',
    () async {
      await f.base.store.db.insert('probe', {'k': 'keep', 'v': 'v1'});
      final before = await journal();
      final beforeAuthority = await authority();
      // capture 뒤·쓰기 직전 교체: checkInTx 경로 거부. 같은 execution에서 수행한다.
      await f.inUnit('w', (e) async {
        final ticket = await f.capture(e);
        await f.base.store.setMeta('db_incarnation', 'replacement');
        await expectLater(
          f.authority.withAuthWrite<void>(
            ticket: ticket,
            execution: e,
            action: (tx, wc) async {
              await tx.insert('probe', {'k': 'evil', 'v': 'v2'});
            },
          ),
          throwsA(
            isA<AuthStale>().having((x) => x.reason, 'reason', 'db_replaced'),
          ),
        );
      });
      expect(await incarnation(), 'replacement');
      expect(await journal(), before);
      expect(await authority(), beforeAuthority);
    },
  );
}
