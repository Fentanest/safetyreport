import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:safetyreport/community/capture/server_completed.dart';
import '../uploader_test.dart' as fixture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'previous-account cleanup blocks only its journal and keeps dead letters',
    () async {
      final store = await fixture.openStore();
      addTearDown(() => fixture.closeStore(store));
      final originalScope = await UploadScope.read(
        projectNamespace: fixture.kNs,
        store: store,
      );
      await capture(
        fixture.adapter('수용'),
        scope: originalScope,
        sourceReportId: 'old-report',
        trigger: 'realtime',
        store: store,
      );
      final original = (await store.db.query('source_journal')).single;
      final local = original['local_dataset_id'] as String;
      final old = original['dataset_key'] as String;
      Future<void> add(
        String id,
        int revision, {
        Object? dataset,
        String? fingerprint,
        String state = 'pending',
      }) async {
        await store.db.insert('source_journal', {
          ...original,
          'event_id': id,
          'source_report_id': id,
          'source_revision': revision,
          'dataset_key': dataset ?? old,
          'contributor_fingerprint':
              fingerprint ?? original['contributor_fingerprint'],
        });
        await store.db.insert('outbox', {
          'event_id': id,
          'state': state,
          'enqueued_trigger': 'recovery',
          'enqueued_at': '2026-11-28T00:00:00.000Z',
        });
      }

      await store.db.delete('outbox');
      await add('old-queued', 10);
      await add('old-dead-letter', 11, state: 'dead_letter');
      await add('new-account', 12, dataset: 'next');
      await add('separate-owner', 13, fingerprint: 'another');
      await store.db.insert('server_completed', {
        'dataset_key': old,
        'key_prefix': 'old',
        'fetched_at': '2026-11-28T00:00:00.000Z',
      });
      await store.db.insert('server_completed', {
        'dataset_key': 'next',
        'key_prefix': 'new',
        'fetched_at': '2026-11-28T00:00:00.000Z',
      });

      Future<Map<String, Map<String, Object?>>> rows(String table) async => {
        for (final row in await store.db.query(table))
          row['event_id'] as String: row,
      };
      final journal = await rows('source_journal');
      final outbox = await rows('outbox');
      await store.transaction(
        (tx) => applyPreviousOfficialAccountDeletionIn(
          tx,
          project: fixture.kNs,
          ownerFingerprint: original['contributor_fingerprint'] as String,
          localDataset: local,
          previousDatasets: {old},
        ),
      );

      final finalJournal = await rows('source_journal');
      final finalOutbox = await rows('outbox');
      expect(finalJournal['old-queued']?['blocked_reason'], 'deleted_by_user');
      expect(finalOutbox['old-queued']?['state'], 'blocked');
      expect(finalOutbox['old-dead-letter'], outbox['old-dead-letter']);
      for (final id in ['new-account', 'separate-owner']) {
        expect(finalJournal[id], journal[id]);
        expect(finalOutbox[id], outbox[id]);
      }
      expect(
        (await store.db.query('server_completed')).single['dataset_key'],
        'next',
      );
    },
  );
}
