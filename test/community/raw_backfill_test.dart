import 'package:flutter_test/flutter_test.dart';
import '../../scripts/check_raw_backfill.dart' as offline;
import 'package:safetyreport/community/raw_backfill.dart';

void main() {
  test(
    'technical upload rejection remains held, never not eligible or done',
    () async {
      final backend = offline.FixtureBackend()
        ..receipts = {'A': 'blocked', 'B': 'stored', 'C': 'stored'};
      final items = MemoryBackfillItems();
      final runner = RawBackfill(
        load: () async => null,
        save: (m, s) async {},
        backend: backend,
        items: items,
      );
      final result = await runner.run();
      expect(result!['state'], 'holds');
      expect(items.items['A']!['state'], 'hold');
      expect(items.items['A']!['eligible'], true);
      expect(items.items['A']!['failure'], containsPair('source', 'local'));
      expect((await items.summary(result['run_id']))['total'], 3);
    },
  );

  test(
    'remote eligible and unresolved local reports enter the target set',
    () async {
      final backend = _RemoteCandidates();
      final items = MemoryBackfillItems();
      final runner = RawBackfill(
        load: () async => null,
        save: (m, s) async {},
        backend: backend,
        items: items,
      );
      await runner.run();
      expect(
        items.items.keys,
        containsAll(['A', 'B', 'C', 'remote', 'unresolved']),
      );
    },
  );

  test(
    'account, official dataset and campaign changes reopen a completed run',
    () async {
      for (final key in [
        'contributor_fingerprint',
        'dataset_key',
        'campaign_generation',
      ]) {
        final backend = offline.FixtureBackend()
          ..receipts = {'A': 'stored', 'B': 'stored', 'C': 'stored'};
        Map<String, dynamic>? saved;
        final runner = RawBackfill(
          load: () async => saved,
          save: (m, s) async {
            saved = m;
          },
          backend: backend,
        );
        final first = await runner.run();
        backend.identity[key] = 'new';
        final next = await runner.run();
        expect(next!['run_id'], isNot(first!['run_id']), reason: key);
      }
    },
  );
  test('shared PC/mobile backfill traces', () async {
    expect(await offline.verifyBackfillCases(), equals(43));
  });
  test('a fresh grant keeps the run; a new dataset resets it', () async {
    // Policy: the run identity is dataset + account + local database. A renewed grant (same lineage),
    // a new writer or a new parser generation never re-sends everything (mobile-review 11).
    final backend = offline.FixtureBackend();
    Map<String, dynamic>? saved;
    final runner = RawBackfill(
      load: () async => saved,
      save: (m, s) async {
        saved = m;
      },
      backend: backend,
    );
    final first = await runner.run(budget: 1);
    expect(first!['cursor'], 1);
    backend.identity['consent_grant_id'] = 'fresh-grant';
    final next = await runner.run(budget: 1);
    expect(next!['consent_grant_id'], 'fresh-grant');
    expect(next['run_id'], first['run_id']);
    expect(next['cursor'], 2);
    backend.identity['local_dataset_id'] = 'restored-database';
    final restarted = await runner.run(budget: 1);
    expect(restarted!['run_id'], isNot(first['run_id']));
    expect(restarted['cursor'], 1);
  });
}

class _RemoteCandidates extends offline.FixtureBackend {
  @override
  Future<List<String>> localIds() async => ['A', 'B', 'remote', 'unresolved'];
  @override
  Future<Map<String, dynamic>> inventory() async => {
    'list_ok': true,
    'ids': ['A', 'B', 'C', 'remote'],
    'eligible_ids': ['remote'],
    'unresolved_ids': ['unresolved'],
  };
}
