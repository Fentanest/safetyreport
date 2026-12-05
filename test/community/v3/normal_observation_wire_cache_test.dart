import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/capture/raw_ingest.dart'
    show rawCanonicalHash;
import 'package:safetyreport/community/v3/normal_backlog.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';

import 'normal_source_fixture.dart';
import 'panel_backlog_fixture.dart';

/// The alternate wire hash is a pure function of the exact supplement text and
/// the row's stored supplement digest. The process cache may reuse that result
/// only for the same pair. These tests warm the cache, then change one input
/// and require a fresh validated computation and a conservative status.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late NormalSourceFixture f;
  setUp(() async {
    NormalObservation.debugResetAlternateWireHashCache();
    f = NormalSourceFixture();
    await f.open();
    await f.seed(1);
  });
  tearDown(() async {
    await f.close();
    NormalObservation.debugResetAlternateWireHashCache();
  });

  Future<void> replaceJournal(int index, Map<String, Object?> changes) async {
    final eventId = 'panel-journal-$index';
    final row = (await f.store.db.query(
      'source_journal',
      where: 'event_id=?',
      whereArgs: [eventId],
    )).single;
    final raw = jsonDecode(row['raw_event_json']! as String) as Map;
    await f.store.db.update(
      'source_journal',
      {
        'raw_event_json': jsonEncode({...raw, ...changes}),
      },
      where: 'event_id=?',
      whereArgs: [eventId],
    );
  }

  Future<({int completed, int hashes, int hits, int misses})> read() async {
    final hitsBefore = NormalObservation.debugWireHashCacheHits;
    final missesBefore = NormalObservation.debugWireHashCacheMisses;
    var hashes = 0;
    final previous = NormalObservation.debugOnAlternateWireHash;
    NormalObservation.debugOnAlternateWireHash = () => hashes++;
    try {
      final result = await readNormalUploadBacklog(
        db: f.store.db,
        namespace: f.scope.projectNamespace,
        local: f.scope.localDatasetId,
        context: f.context,
        owner: f.scope.ownerId,
      );
      return (
        completed: result.completed,
        hashes: hashes,
        hits: NormalObservation.debugWireHashCacheHits - hitsBefore,
        misses: NormalObservation.debugWireHashCacheMisses - missesBefore,
      );
    } finally {
      NormalObservation.debugOnAlternateWireHash = previous;
    }
  }

  Future<void> seedUnique(int count) => seedPanelBacklog(
    f,
    count,
    realisticCompletedCount: count,
    uniqueSupplements: true,
  );

  test('a repeated read reuses only identical (text, digest) inputs', () async {
    await seedUnique(4);
    final first = await read();
    expect(first.completed, 4);
    expect(first.hashes, 4);
    expect(first.misses, 4);
    final second = await read();
    expect(second.completed, 4);
    expect(second.hashes, 0);
    expect(second.hits, 4);
    expect(NormalObservation.debugWireHashCacheSize, 4);
  });

  test(
    'changing only the supplement body recomputes and is conservative',
    () async {
      await seedUnique(4);
      await read();
      await replaceJournal(0, {
        'supplement': {'result': 'changed body\nsecond line'},
      });
      final changed = await read();
      expect(changed.completed, 3);
      expect(
        changed.hashes,
        1,
        reason: 'the new body has a new text digest, so the key misses',
      );
      expect(changed.hits, 3);
    },
  );

  test(
    'changing only the stored digest recomputes and is conservative',
    () async {
      await seedUnique(4);
      await read();
      await replaceJournal(0, {
        'supplement_sha256': rawCanonicalHash({'result': 'other'}),
      });
      final changed = await read();
      expect(changed.completed, 3);
      expect(
        changed.hashes,
        1,
        reason: 'the digest is part of the key and the anchor check',
      );
      expect(changed.hits, 3);
    },
  );

  test(
    'a consistent body and digest change still fails the server digest',
    () async {
      await seedUnique(4);
      await read();
      final replacement = {'result': 'consistent replacement\nnew line'};
      await replaceJournal(0, {
        'supplement': replacement,
        'supplement_sha256': rawCanonicalHash(replacement),
      });
      final changed = await read();
      expect(changed.completed, 3);
      expect(changed.hashes, 1);
      expect(changed.hits, 3);
    },
  );

  test(
    'a shared supplement across pages computes once on a cold read',
    () async {
      await seedPanelBacklog(f, 300, realisticCompletedCount: 300);
      final first = await read();
      expect(first.completed, 300);
      expect(
        first.hashes,
        1,
        reason: 'one distinct supplement across two pages',
      );
      final second = await read();
      expect(second.hashes, 0);
      expect(second.completed, 300);
    },
  );

  test(
    'the LRU bound preserves correctness and recomputes when it evicts',
    () async {
      NormalObservation.debugWireHashCacheLimitOverride = 2;
      await seedUnique(3);
      final first = await read();
      expect(first.completed, 3);
      expect(first.hashes, 3);
      expect(NormalObservation.debugWireHashCacheSize, 2);
      final second = await read();
      expect(second.completed, 3);
      expect(
        second.hashes,
        3,
        reason:
            'a 3-entry working set in a 2-entry cache evicts and recomputes',
      );
      expect(NormalObservation.debugWireHashCacheSize, 2);
    },
  );

  test('bypassing the cache restores the old per-read hash count', () async {
    await seedUnique(4);
    NormalObservation.debugDisableWireHashCache = true;
    final first = await read();
    final second = await read();
    expect(first.hashes, 4);
    expect(
      second.hashes,
      4,
      reason: 'without the cache the second read must hash again',
    );
    expect(second.completed, 4);

    NormalObservation.debugDisableWireHashCache = false;
    NormalObservation.debugResetAlternateWireHashCache();
    final cachedFirst = await read();
    final cachedSecond = await read();
    expect(cachedFirst.hashes, 4);
    expect(cachedSecond.hashes, 0);
    expect(cachedSecond.completed, 4);
  });
}
