import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/capture/community_capture.dart';
import 'capture_test.dart' as fixtures;

void main() {
  for (final key in [
    'contributor_fingerprint',
    'consent_grant_id',
    'dataset_key',
    'writer_epoch',
  ]) {
    test('capture rejects changed $key before writing any event', () async {
      final store = await fixtures.openTestStore();
      try {
        final scope = await UploadScope.read(
          projectNamespace: 'ns1',
          store: store,
        );
        await expectLater(
          capture(
            fixtures.adapter(),
            scope: scope,
            sourceReportId: 'R',
            trigger: 'raw_backfill',
            store: store,
            beforeWrite: (tx) async {
              await tx.update('context', {
                key: key == 'writer_epoch' ? 99 : 'other',
              }, where: 'id=1');
            },
          ),
          throwsA(isA<UploadScopeChanged>()),
        );
        expect(await store.db.query('source_journal'), isEmpty);
        expect(await store.db.query('outbox'), isEmpty);
      } finally {
        await fixtures.closeTestStore(store);
      }
    });
  }
  test(
    'capability loss during raw preparation never emits a v1 event',
    () async {
      final store = await fixtures.openTestStore();
      try {
        final scope = await UploadScope.read(
          projectNamespace: 'ns1',
          store: store,
        );
        await store.setMeta(
          'ingest_status',
          jsonEncode({
            'ingest': {'contracts': []},
          }),
        );
        await expectLater(
          capture(
            fixtures.adapter(),
            scope: scope,
            sourceReportId: 'R',
            trigger: 'raw_backfill',
            store: store,
          ),
          throwsA(isA<UploadScopeChanged>()),
        );
        expect(await store.db.query('source_journal'), isEmpty);
      } finally {
        await fixtures.closeTestStore(store);
      }
    },
  );
  test('unconfigured namespace is rejected before issuing an event', () async {
    final store = await fixtures.openTestStore();
    try {
      await expectLater(
        UploadScope.read(projectNamespace: 'unconfigured', store: store),
        throwsArgumentError,
      );
      expect(await store.db.query('source_journal'), isEmpty);
    } finally {
      await fixtures.closeTestStore(store);
    }
  });
}
