import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart' as core;
import 'package:safetyreport/community/auth/authorized_sql.dart';
import 'package:safetyreport/community/campaign/campaign_store.dart';
import 'package:safetyreport/community/campaign/run_key.dart';
import '../../../support/authorized_sql_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AuthorizedSqlFixture f;
  late CampaignRunKey key;
  setUp(() async {
    f = AuthorizedSqlFixture();
    await f.open();
    await f.base.store.setContext({
      'contributor_fingerprint': 'fp',
      'dataset_key': 'a' * 64,
      'connection_id': 'connection',
      'consent_grant_id': 'grant',
      'writer_epoch': 1,
    });
    f.scope['dataset'] = 'a' * 64;
    key = CampaignRunKey(
      accountId: 'A',
      datasetKey: 'a' * 64,
      localDatasetId: f.scope['local'] as String,
      generation: 1,
    );
  });
  tearDown(() => f.close());
  Future<T?> run<T>(Future<T> Function(UnitAuthSession) body) async {
    final unit = f.prepare<T>('store-unit', body);
    await unit.prepared;
    unit.start();
    return unit.actual;
  }

  test(
    'root without a writer is read-only and denies init before any permit',
    () async {
      await expectLater(
        CampaignStore(f.base.store.db).init(),
        throwsA(isA<AuthUnavailable>()),
      );
      expect(f.ports, isEmpty);
      expect(
        await f.base.store.db.query(
          'sqlite_master',
          where: 'name=?',
          whereArgs: ['campaign_runs'],
        ),
        isEmpty,
      );
    },
  );
  test(
    'real product runner reaches schema and campaign helpers, one permit per transaction',
    () async {
      await run<void>((session) async {
        final store = CampaignStore(
          f.base.store.db,
          writeRunner: session.write,
        );
        await store.init();
        await store.observeSignal(key, now: DateTime.utc(2026, 11, 3));
        expect((await store.loadRun(key))!.attemptSeq, 1);
        expect(
          await store.acquireLease(
            key,
            'owner',
            const Duration(minutes: 1),
            now: DateTime.utc(2026, 11, 3),
          ),
          isTrue,
        );
        await store.releaseLease(key, 'owner', now: DateTime.utc(2026, 11, 3));
      });
      final port = f.port('store-unit');
      expect(port.begin, 4);
      expect(port.enter, 4);
      expect(port.end, 4);
    },
  );
  test(
    'ordinary business false maps only after the declined transaction rolled back and closed',
    () async {
      await run<void>((session) async {
        final store = CampaignStore(
          f.base.store.db,
          writeRunner: session.write,
        );
        await store.init();
        await store.observeSignal(key, now: DateTime.utc(2026, 11, 3));
        expect(
          await store.acquireLease(
            key,
            'owner',
            const Duration(minutes: 5),
            now: DateTime.utc(2026, 11, 3),
          ),
          isTrue,
        );
        expect(
          await store.acquireLease(
            key,
            'foreign',
            const Duration(minutes: 5),
            now: DateTime.utc(2026, 11, 3),
          ),
          isFalse,
        );
        expect((await store.loadRun(key))!.leaseOwner, 'owner');
        expect(f.port('store-unit').open, 0);
      });
      expect(f.port('store-unit').end, 4);
    },
  );
  test(
    'denied admission never starts campaign SQL or reports a business false',
    () async {
      f.port('store-unit').stop = true;
      await expectLater(
        run<void>((session) async {
          await CampaignStore(
            f.base.store.db,
            writeRunner: session.write,
          ).init();
        }),
        throwsA(
          isA<core.AuthFenceWait>().having(
            (e) => e.code,
            'code',
            'write_not_granted',
          ),
        ),
      );
      expect(f.port('store-unit').begin, 1);
      expect(f.port('store-unit').enter, 0);
      expect(
        await f.base.store.db.query(
          'sqlite_master',
          where: 'name=?',
          whereArgs: ['campaign_runs'],
        ),
        isEmpty,
      );
    },
  );
  test('a stored replay observation never executes schema SQL', () async {
    f.port('store-unit').replay = true;
    await expectLater(
      run<void>((session) async {
        await CampaignStore(f.base.store.db, writeRunner: session.write).init();
      }),
      throwsA(
        isA<core.AuthFenceWait>().having(
          (e) => e.code,
          'code',
          'write_observation_only',
        ),
      ),
    );
    expect(f.port('store-unit').begin, 1);
    expect(f.port('store-unit').enter, 1);
    expect(f.port('store-unit').end, 0);
    expect(
      await f.base.store.db.query(
        'sqlite_master',
        where: 'name=?',
        whereArgs: ['campaign_runs'],
      ),
      isEmpty,
    );
  });
  test(
    'foreign Database is rejected before writer admission even with the same UUID',
    () async {
      final other = AuthorizedSqlFixture();
      await other.open();
      try {
        await expectLater(
          run<void>((session) async {
            await CampaignStore(
              other.base.store.db,
              writeRunner: session.write,
            ).init();
          }),
          throwsA(
            isA<AuthStale>().having(
              (e) => e.reason,
              'reason',
              'foreign_auth_ticket',
            ),
          ),
        );
        expect(f.port('store-unit').begin, 0);
      } finally {
        await other.close();
      }
    },
  );
  test(
    'a fixture SQL runner cannot bypass a live product unit writer',
    () async {
      await expectLater(
        run<void>((session) async {
          await CampaignStore.sqlFixture(
            f.base.store.db,
            transaction: <T>(a) => f.base.store.db.transaction<T>(a),
          ).init();
        }),
        throwsA(isA<AuthStale>()),
      );
      expect(f.port('store-unit').begin, 0);
    },
  );
}
