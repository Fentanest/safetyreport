// SQL helpers consume the real product unit's original opaque ticket/tx/WC.
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart' as core;
import 'package:safetyreport/community/auth/authorized_sql.dart';
import 'package:safetyreport/community/auth/product_auth_fence.dart';
import 'package:safetyreport/community/campaign/campaign_store.dart';
import 'package:safetyreport/community/campaign/run_key.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import '../../../support/authorized_sql_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AuthorizedSqlFixture f;
  setUp(() async {
    f = AuthorizedSqlFixture();
    await f.open();
  });
  tearDown(() => f.close());
  final key = CampaignRunKey(
    accountId: 'A',
    datasetKey: 'a' * 64,
    localDatasetId: 'fixture-local',
    generation: 1,
  );
  Future<T?> run<T>(Future<T> Function(UnitAuthSession) body) async {
    final task = f.prepare<T>('sql-unit', body);
    await task.prepared;
    task.start();
    return task.actual;
  }

  test(
    'schema, helper transaction and V3 atomic share one original product SQL context',
    () async {
      await run<void>((session) async {
        await session.write<void>((tx, wc) async {
          final campaign = CampaignStore.inWrite(
            f.base.store.db,
            executor: tx,
            ticket: session.ticket,
            writeContext: wc,
          );
          await campaign.init();
          await campaign.transaction<void>((same) async {
            expect(identical(same, tx), isTrue);
            expect(identical(core.AuthWriteContext.current, wc), isTrue);
            await campaign.observeSignal(key, now: DateTime.utc(2026, 11, 3));
          });
          expect((await campaign.loadRun(key))!.attemptSeq, 1);
          final state = await authorizedV3State(
            tx: tx,
            writeContext: wc,
            ticket: session.ticket,
            scope: 'unit-scope',
          );
          await state.initialize();
          await state.atomic<void>((inner) async {
            expect(identical((inner as SqlBacked).executor, tx), isTrue);
            await inner.write('ack:one', {'protocol': 3});
          });
        });
      });
      expect(
        (await CampaignStore(f.base.store.db).loadRun(key))!.attemptSeq,
        1,
      );
      expect(await SqlV3State(f.base.store.db, 'unit-scope').read('ack:one'), {
        'protocol': 3,
      });
      expect(f.port('sql-unit').begin, 1);
      expect(f.port('sql-unit').end, 1);
    },
  );
  test(
    'false declines rollback earlier SQL helpers and Close exactly once',
    () async {
      await run<void>((session) async {
        await expectLater(
          session.write<bool>((tx, wc) async {
            final campaign = CampaignStore.inWrite(
              f.base.store.db,
              executor: tx,
              ticket: session.ticket,
              writeContext: wc,
            );
            await campaign.init();
            await campaign.observeSignal(key, now: DateTime.utc(2026, 11, 3));
            await tx.insert('meta', {
              'key': 'unit_sql_false',
              'value': 'rollback',
            });
            return false;
          }),
          throwsA(isA<AuthBusinessWriteDeclined>()),
        );
      });
      expect(await f.base.store.meta('unit_sql_false'), isNull);
      expect(f.port('sql-unit').end, 1);
      expect(f.port('sql-unit').open, 0);
    },
  );
  test(
    'closed SQL views reject reuse before invoking another action',
    () async {
      await run<void>((session) async {
        late CampaignStore campaign;
        late SqlV3State state;
        await session.write<void>((tx, wc) async {
          campaign = CampaignStore.inWrite(
            f.base.store.db,
            executor: tx,
            ticket: session.ticket,
            writeContext: wc,
          );
          state = await authorizedV3State(
            tx: tx,
            writeContext: wc,
            ticket: session.ticket,
            scope: 'unit-scope',
          );
          await campaign.init();
          await state.initialize();
        });
        var invoked = 0;
        await expectLater(
          campaign.transaction<void>((_) async {
            invoked++;
          }),
          throwsA(isA<AuthStale>()),
        );
        await expectLater(state.write('closed', {'x': 1}), throwsA(anything));
        await expectLater(campaign.init(), throwsA(isA<AuthStale>()));
        expect(invoked, 0);
      });
      expect(f.port('sql-unit').begin, 1);
      expect(f.port('sql-unit').end, 1);
    },
  );
  test(
    'naked root executor is denied and writer rolls back its schema too',
    () async {
      await run<void>((session) async {
        await expectLater(
          session.write<void>((tx, wc) async {
            final campaign = CampaignStore.inWrite(
              f.base.store.db,
              executor: tx,
              ticket: session.ticket,
              writeContext: wc,
            );
            await campaign.init();
            await campaign.observeSignal(
              key,
              now: DateTime.utc(2026, 11, 3),
              executor: f.base.store.db,
            );
          }),
          throwsA(isA<AuthStale>()),
        );
      });
      expect(
        await f.base.store.db.query(
          'sqlite_master',
          where: 'name=?',
          whereArgs: ['campaign_runs'],
        ),
        isEmpty,
      );
      expect(f.port('sql-unit').end, 1);
    },
  );
  test(
    'upload lease acquire/renew/owner-scoped release join the original writer tx',
    () async {
      await run<void>((session) async {
        await session.write<void>((tx, wc) async {
          await f.base.store.transaction<void>((same) async {
            expect(identical(same, tx), isTrue);
            expect(
              await f.base.store.acquireLease(
                'upload',
                'owner',
                const Duration(minutes: 1),
                executor: tx,
              ),
              isTrue,
            );
            expect(
              await f.base.store.renewLease(
                'upload',
                'owner',
                const Duration(minutes: 2),
                tx,
              ),
              isTrue,
            );
            await f.base.store.releaseLease('upload', 'different', tx);
            expect(
              (await f.base.store.leaseRow('upload', tx))!['owner'],
              'owner',
            );
            await f.base.store.releaseLease('upload', 'owner', tx);
            expect(await f.base.store.leaseRow('upload', tx), isNull);
          }, executor: tx);
        });
      });
      expect(await f.base.store.leaseRow('upload'), isNull);
      expect(f.port('sql-unit').begin, 1);
      expect(f.port('sql-unit').end, 1);
    },
  );
  test('native denial reaches no SQL helper', () async {
    f.port('sql-unit').stop = true;
    var body = 0;
    await expectLater(
      run<void>((session) async {
        await session.write<void>((tx, wc) async {
          body++;
          await CampaignStore.inWrite(
            f.base.store.db,
            executor: tx,
            ticket: session.ticket,
            writeContext: wc,
          ).init();
        });
      }),
      throwsA(
        isA<core.AuthFenceWait>().having(
          (e) => e.code,
          'code',
          'write_not_granted',
        ),
      ),
    );
    expect(body, 0);
    expect(f.port('sql-unit').begin, 1);
    expect(f.port('sql-unit').enter, 0);
    expect(f.port('sql-unit').end, 0);
  });
}
