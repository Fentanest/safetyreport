import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/v3/legacy_outbox.dart';
import 'package:safetyreport/community/v3/persistence.dart';

class _Trace implements DatabaseExecutor {
  _Trace(this.base, {this.failMigration = false});
  final DatabaseExecutor base;
  final bool failMigration;
  final queries = <String>[];
  @override
  Future<List<Map<String, Object?>>> rawQuery(
    String sql, [
    List<Object?>? arguments,
  ]) {
    queries.add(sql);
    return base.rawQuery(sql, arguments);
  }

  @override
  Future<void> execute(String sql, [List<Object?>? arguments]) {
    if (failMigration &&
        sql.startsWith('INSERT INTO legacy_outbox_handoff_items')) {
      throw const V3StorageWait();
    }
    return base.execute(sql, arguments);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('unexpected executor call ${invocation.memberName}');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  late LegacyOutbox legacy;
  final scope = LegacyScope(
    owner: 'owner',
    dataset: 'dataset',
    local: 'local',
    fingerprint: 'fingerprint',
    binding: {
      'connection_id': 'connection',
      'consent_grant_id': 'grant',
      'writer_epoch': 1,
    },
  );
  setUp(() async {
    sqfliteFfiInit();
    dir = await Directory.systemTemp.createTemp('m3b-h-index-');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', 
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    legacy = LegacyOutbox(
      sqlState: (tx, scope) => SqlV3State(tx, scope),
      db: store.db,
      scope: scope,
      current: (_) async => true,
    );
    await legacy.initialize();
  });
  tearDown(() async {
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });
  Future<void> oldH(int n) async {
    await store.db.execute('DROP TABLE legacy_outbox_handoff_items');
    final batch = store.db.batch();
    for (var i = 0; i < n; i++) {
      batch.insert('legacy_outbox_handoff', {
        'origin': 'origin$i',
        'value': jsonEncode({
          'format_version': 1,
          'storage_scope': scope.stateScope,
          'stage': i == 0 ? 'reserved' : 'event_bound',
          'item_id': 'item$i',
        }),
      });
    }
    await batch.commit(noResult: true);
  }

  test(
    'review_p3_handoff_index_migrates_20000_rows_and_uses_single_IN_lookup',
    () async {
      await oldH(20000);
      final original = (await store.db.query(
        'legacy_outbox_handoff',
        where: 'origin=?',
        whereArgs: ['origin0'],
      )).single;
      await legacy.initialize();
      expect(
        (await store.db.rawQuery(
          'SELECT COUNT(*) n FROM legacy_outbox_handoff_items',
        )).single['n'],
        20000,
      );
      final plan = await store.db.rawQuery(
        'EXPLAIN QUERY PLAN SELECT h.origin,h.value FROM legacy_outbox_handoff_items i JOIN legacy_outbox_handoff h ON h.origin=i.origin WHERE i.item_id IN (?,?) AND (i.storage_scope=? OR i.storage_scope IS NULL)',
        ['item0', 'none', scope.stateScope],
      );
      final details = plan.map((r) => r['detail']).join(' ');
      expect(details, contains('legacy_handoff_item_lookup'));
      expect(details, isNot(contains('SCAN h')));
      await store.db.transaction((tx) async {
        final trace = _Trace(tx);
        final state = SqlV3State(trace, scope.stateScope);
        final reservations = await LegacyOutbox.reservationsFor(state, [
          'item0',
          'none',
          'other',
        ]);
        expect(reservations.keys, ['origin0']);
        expect(
          trace.queries
              .where(
                (sql) => sql.contains('FROM legacy_outbox_handoff_items i'),
              )
              .length,
          1,
        );
        expect(trace.queries.any((sql) => sql.contains('json_extract')), false);
        final empty = await LegacyOutbox.reservationsFor(state, ['none']);
        final queries = trace.queries.length;
        await LegacyOutbox.bindSelected(state, {}, [
          'none',
        ], reservations: empty);
        expect(
          trace.queries.length,
          queries,
        ); // cached empty is not queried twice
      });
      expect(
        (await store.db.query(
          'legacy_outbox_handoff',
          where: 'origin=?',
          whereArgs: ['origin0'],
        )).single,
        original,
      );
    },
  );

  test('review_index_migration_crash_is_atomic_and_reopen_can_retry', () async {
    await oldH(3);
    await expectLater(
      store.db.transaction((tx) async {
        await LegacyOutbox.reservationsFor(
          SqlV3State(_Trace(tx, failMigration: true), scope.stateScope),
          ['item0'],
        );
      }),
      throwsA(isA<V3StorageWait>()),
    );
    await CommunityStore.closeForTest(store.path);
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', 
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    expect(
      await store.db.rawQuery(
        "SELECT 1 FROM sqlite_master WHERE name='legacy_outbox_handoff_items'",
      ),
      isEmpty,
    );
    expect(
      (await store.db.rawQuery(
        'SELECT COUNT(*) n FROM legacy_outbox_handoff',
      )).single['n'],
      3,
    );
    legacy = LegacyOutbox(
      sqlState: (tx, scope) => SqlV3State(tx, scope),
      db: store.db,
      scope: scope,
      current: (_) async => true,
    );
    await legacy.initialize();
    expect(
      await LegacyOutbox.hasReservation(
        SqlV3State(store.db, scope.stateScope),
        ['item0'],
      ),
      true,
    );
    expect(
      await LegacyOutbox.hasReservation(
        SqlV3State(store.db, scope.stateScope),
        ['item1'],
      ),
      false,
    );
  });
}
