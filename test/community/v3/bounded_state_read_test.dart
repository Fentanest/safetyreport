import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/upload.dart';

class _BoundedState extends SqlV3State {
  _BoundedState(super.db, super.scope, {super.writeExecutor});
  int maximumPage = 0, unboundedReads = 0;
  @override
  Future<Map<String, Map<String, Object?>>> entries(String prefix) async {
    unboundedReads++;
    throw StateError('unbounded raw state enumeration: $prefix');
  }

  @override
  Future<Map<String, Map<String, Object?>>> entriesPage(
    String prefix, {
    required String after,
    int limit = 20,
  }) {
    if (limit > maximumPage) maximumPage = limit;
    return super.entriesPage(prefix, after: after, limit: limit);
  }
}

class _TransactionTrapState extends SqlV3State {
  _TransactionTrapState(super.db, super.scope);
  static final _inside = Object();
  int escapedReads = 0;
  @override
  Future<T> atomic<T>(Future<T> Function(V3State tx) action) => super.atomic(
    (tx) => runZoned(() => action(tx), zoneValues: {_inside: true}),
  );
  @override
  Future<Map<String, Object?>?> read(String key) {
    if (Zone.current[_inside] == true) {
      escapedReads++;
      throw StateError('root read escaped original transaction');
    }
    return super.read(key);
  }
}

class _NoHttp implements V3Api {
  int calls = 0;
  @override
  Future<Map<String, Object?>> post(
    String route,
    Map<String, Object?> body, {
    bool compressed = false,
  }) async {
    calls++;
    throw StateError('idle scope must not do HTTP');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  for (final count in [20000, 100000]) {
    test(
      '$count stored raw heads: idle read is compact, bounded and write/network free',
      () async {
        final dir = await Directory.systemTemp.createTemp('bounded-v3-');
        final store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope',
          path: '${dir.path}/community.db',
          factory: databaseFactoryFfi,
        );
        final state = _BoundedState(
          store.db,
          'original-scope',
          writeExecutor: store.transaction,
        );
        await state.initialize();
        try {
          final seed = Stopwatch()..start();
          for (var start = 0; start < count; start += 500) {
            final batch = store.db.batch();
            for (var i = start; i < (start + 500).clamp(0, count); i++) {
              final id =
                  '00000000-0000-4000-8000-${i.toString().padLeft(12, '0')}';
              final event = {
                'event_id': id,
                'source_report_id': 'synthetic-$i',
                'source_revision': 1,
                'raw': {'sha256': 'a' * 64, 'data': 'x' * 1024},
                'supplement_sha256': 'b' * 64,
              };
              for (final entry in {
                'head:synthetic-$i': {'event': event, 'revision': 1},
                'tracking:$id': {
                  'purpose': 'upload',
                  'event': {'event_id': id, 'source_report_id': 'synthetic-$i'},
                  'ack': {
                    'results': [
                      {'status': 'stored'},
                    ],
                  },
                },
                'receipt:$id': {
                  'event_id': id,
                  '_validated': true,
                  'attested': true,
                  'state': 'published',
                },
              }.entries) {
                batch.insert('v3_client_state', {
                  'scope': state.scope,
                  'key': entry.key,
                  'value': jsonEncode(entry.value),
                });
              }
            }
            await batch.commit(noResult: true);
          }
          seed.stop();
          final at = DateTime.now().toUtc();
          expect(await v3NextDue(state, now: at), isNull);
          final future = DateTime.fromMillisecondsSinceEpoch(
            at.millisecondsSinceEpoch,
            isUtc: true,
          ).add(const Duration(minutes: 20));
          final last =
              '00000000-0000-4000-8000-${(count - 1).toString().padLeft(12, '0')}';
          await state.write('receipt:$last', {
            'event_id': last,
            '_validated': true,
            'attested': true,
            'state': 'not_public',
            '_next_poll_ms': future.millisecondsSinceEpoch,
          });
          await state.write('receipt_due:$last', {
            'ms': future.millisecondsSinceEpoch,
          });
          final before = (await store.db.rawQuery(
            'SELECT total_changes() n',
          )).single['n'];
          final api = _NoHttp();
          var sessions = 0;
          final clock = Stopwatch()..start();
          expect(await v3NextDue(state, now: DateTime.now().toUtc()), future);
          final result =
              await V3Upload(
                api: api,
                state: state,
                session: () async {
                  sessions++;
                  throw StateError('idle session');
                },
                sequence: (_) async => 1,
                sign: (_) async => Uint8List(0),
                current: () async => true,
                runId: () async => 'unused',
              ).run(
                inputs: [],
                version: '2.7.6',
                trigger: 'recovery',
                datasetKey: 'a' * 64,
              );
          clock.stop();
          expect(result['sent'], 0);
          expect(api.calls, 0);
          expect(sessions, 0);
          expect(state.unboundedReads, 0);
          expect(state.maximumPage, lessThanOrEqualTo(20));
          expect(
            (await store.db.rawQuery('SELECT total_changes() n')).single['n'],
            before,
          );
          expect(
            (await store.db.rawQuery(
              'SELECT COUNT(*) n FROM v3_client_state',
            )).single['n'],
            count * 3 + 1,
          );
          // ignore: avoid_print
          print(
            'bounded_v3_count=$count seed_ms=${seed.elapsedMilliseconds} idle_ms=${clock.elapsedMilliseconds} maximum_page=${state.maximumPage} unbounded_reads=${state.unboundedReads} http=0 writes=0',
          );
        } finally {
          await CommunityStore.closeForTest(store.path);
          await dir.delete(recursive: true);
        }
      },
      timeout: const Timeout(Duration(minutes: 3)),
    );
  }
  test(
    'legacy quarantine normalization reads only its original transaction',
    () async {
      final dir = await Directory.systemTemp.createTemp('v3-tx-read-');
      final store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope',
        path: '${dir.path}/community.db',
        factory: databaseFactoryFfi,
      );
      final state = _TransactionTrapState(store.db, 'original-scope');
      await state.initialize();
      try {
        await state.write('quarantined:old-event', {
          'source_report_id': 'synthetic',
          'raw_sha256': 'a' * 64,
          'supplement_sha256': 'b' * 64,
          'connection_id': '55555555-5555-4555-8555-555555555555',
          'consent_grant_id': '66666666-6666-4666-8666-666666666666',
          'writer_epoch': 7,
        });
        final api = _NoHttp();
        await V3Upload(
          api: api,
          state: state,
          session: () async => throw StateError('no session for quarantine'),
          sequence: (_) async => 1,
          sign: (_) async => Uint8List(0),
          current: () async => true,
          runId: () async => 'unused',
        ).run(
          inputs: [],
          version: '2.7.6',
          trigger: 'recovery',
          datasetKey: 'a' * 64,
        );
        expect(state.escapedReads, 0);
        expect(api.calls, 0);
        expect(await state.read('quarantined:old-event'), isNotNull);
        expect(await state.entries('qintent:'), isNotEmpty);
      } finally {
        await CommunityStore.closeForTest(store.path);
        await dir.delete(recursive: true);
      }
    },
  );
  test(
    'bounded prefix pages preserve supplementary Unicode keys without a full Map read',
    () async {
      final dir = await Directory.systemTemp.createTemp('v3-unicode-page-');
      final store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope',
        path: '${dir.path}/community.db',
        factory: databaseFactoryFfi,
      );
      final state = SqlV3State(store.db, 'unicode-scope');
      await state.initialize();
      try {
        final keys = [
          'unicode:0',
          'unicode:가',
          'unicode:🙂',
          'unicode:\u{10ffff}',
        ];
        for (var i = 0; i < keys.length; i++) {
          await state.write(keys[i], {'value': i});
        }
        final read = <String>[];
        var after = '';
        while (true) {
          final page = await state.entriesPage(
            'unicode:',
            after: after,
            limit: 2,
          );
          if (page.isEmpty) break;
          read.addAll(page.keys);
          after = page.keys.last;
        }
        expect(read, keys);
        expect((await state.entries('unicode:')).keys, keys);
      } finally {
        await CommunityStore.closeForTest(store.path);
        await dir.delete(recursive: true);
      }
    },
  );
}
