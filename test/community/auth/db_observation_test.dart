import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'auth_fence_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FenceFixture fixture;
  setUp(() async {
    fixture = FenceFixture();
    await fixture.open();
  });
  tearDown(() async {
    await fixture.close();
  });
  for (final observed in <String?>[null, 'db-other', 'db-1']) {
    test(
      'actual UUID $observed: SQL settled before typed observation, identical value has no notice',
      () async {
        await AuthExecutionContext.run(fixture.native, (execution) async {
          final ticket = await fixture.ticket(execution);
          if (observed == null) {
            await fixture.store.db.delete(
              'meta',
              where: 'key=?',
              whereArgs: ['db_incarnation'],
            );
          } else {
            await fixture.store.setMeta('db_incarnation', observed);
          }
          if (observed == 'db-1') {
            await fixture.fence.withAuthWrite(
              ticket: ticket,
              action: (tx, _) => fixture.put(tx, 'committed'),
            );
            expect(fixture.native.dbObservations, isEmpty);
          } else {
            await expectLater(
              fixture.fence.withAuthWrite(
                ticket: ticket,
                action: (tx, _) => fixture.put(tx, 'forbidden'),
              ),
              throwsA(isA<AuthDbObservedMismatch>()),
            );
            expect(fixture.native.dbObservations, hasLength(1));
            expect(
              fixture.native.dbObservations.single.observedDbUuid,
              observed,
            );
            expect(fixture.native.dbObservations.single.expectedDbUuid, 'db-1');
            expect(await fixture.keys, isEmpty);
          }
        });
      },
    );
  }
  test(
    'write-side UUID mutation rolls back before evidence leaves original writer',
    () async {
      await AuthExecutionContext.run(fixture.native, (execution) async {
        final ticket = await fixture.ticket(execution);
        await expectLater(
          fixture.fence.withAuthWrite(
            ticket: ticket,
            action: (tx, _) async {
              await fixture.put(tx, 'rolled-back');
              await tx.delete(
                'meta',
                where: 'key=?',
                whereArgs: ['db_incarnation'],
              );
            },
          ),
          throwsA(isA<AuthDbObservedMismatch>()),
        );
        expect(await fixture.keys, isEmpty);
        expect(await fixture.store.meta('db_incarnation'), 'db-1');
        expect(fixture.native.dbObservations.single.observedDbUuid, isNull);
      });
    },
  );
  test(
    'read failure is unknown, never a fabricated null observation',
    () async {
      await AuthExecutionContext.run(fixture.native, (execution) async {
        final ticket = await fixture.ticket(execution);
        await fixture.store.db.execute(
          'ALTER TABLE meta RENAME TO unreadable_meta',
        );
        await expectLater(
          fixture.fence.withAuthWrite(
            ticket: ticket,
            action: (tx, _) => fixture.put(tx, 'forbidden'),
          ),
          throwsA(isA<AuthStorageWait>()),
        );
        expect(fixture.native.dbObservations, isEmpty);
        expect(await fixture.keys, isEmpty);
      });
    },
  );
}
