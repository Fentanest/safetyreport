import 'dart:convert';

import 'package:safetyreport/community/capture/raw_ingest.dart' show rawCanonicalHash;
import 'package:safetyreport/community/v3/wire.dart';

import 'normal_source_fixture.dart';

/// Dense mixed journal with one current obligation per report. Its compact
/// receipts and tracking are the persisted forms consumed by the panel.
Future<void> seedPanelBacklog(
  NormalSourceFixture fixture,
  int count, {
  int offset = 0,
  bool includeAwaiting = true,
  int? realisticCompletedCount,
  bool uniqueSupplements = false,
}) async {
  final db = fixture.store.db.batch();
  const raw = 'a', supplement = 'b';
  final rawSha = raw * 64;
  final realistic = realisticCompletedCount != null;
  assert(!uniqueSupplements || realistic);
  final text = List.filled(90, '공유 패널용 합성 답변입니다.\n후속 처리 내용입니다.').join();
  final sharedDetail = {'result': text};
  final sharedJournalSha =
      realistic ? rawCanonicalHash(sharedDetail) : supplement * 64;
  final sharedWireSha = realistic ? v3Hash(sharedDetail) : sharedJournalSha;
  for (var i = offset; i < offset + count; i++) {
    final detail = uniqueSupplements ? {'result': '$text $i'} : sharedDetail;
    final journalSupplementSha =
        uniqueSupplements ? rawCanonicalHash(detail) : sharedJournalSha;
    final supplementSha = uniqueSupplements ? v3Hash(detail) : sharedWireSha;
    final type = realistic ? (i - offset < realisticCompletedCount ? 0 : 3) : i % 6;
    final source = 'panel-${i.toString().padLeft(5, '0')}';
    final origin = 'panel-journal-$i', eventId = 'panel-event-$i';
    final revision = 10000 + i, receiptId = 'panel-receipt-$i';
    db.insert(
      'source_journal',
      {
        'event_id': origin,
        'project_namespace': fixture.scope.projectNamespace,
        'local_dataset_id': fixture.scope.localDatasetId,
        ...fixture.context,
        'source_report_id': source,
        'source_revision': revision,
        'event_type': 'upsert',
        'captured_at': '2026-11-20T12:00:00.000Z',
        'capture_trigger': 'realtime',
        'schema_version': 3,
        'parser_version': 'test',
        'payload_json': '{}',
        'payload_sha256': rawSha,
        'raw_event_json': jsonEncode({
          'compact': !realistic,
          'raw': {
            'sha256': rawSha,
            if (realistic) ...{'fetched_at': '2026-11-20T12:00:00.000Z', 'source': 'crawl'},
          },
          'supplement_sha256': journalSupplementSha,
          if (realistic) 'supplement': detail,
        }),
        'eligible': 1,
        'personal_save_state': type == 5 && includeAwaiting
            ? 'pending'
            : 'saved',
        'blocked_reason': type == 4 || (type == 5 && !includeAwaiting)
            ? 'fixture_blocked'
            : null,
      }..remove('policy_version'),
    );
    void state(String key, Map<String, Object?> value) {
      db.insert('v3_client_state', {
        'scope': fixture.state.scope,
        'key': key,
        'value': jsonEncode(value),
      });
    }

    // The fixture's report identities exist only in the status journal.
    // Keep the uploader focused on its separately captured real report.
    state('${fixture.bridge.linkPrefix}$origin', {'source_id': source});
    if (type > 2) continue;
    final event = <String, Object?>{
      'event_id': eventId,
      'source_report_id': source,
      'source_revision': 1,
      'raw': {'sha256': rawSha},
      'supplement_sha256': supplementSha,
    };
    final content = {
      'source_report_key': v3SourceKey(source),
      'raw_sha256': rawSha,
      'supplement_sha256': supplementSha,
      'content_revision': 1,
    };
    state('head:$source', {'revision': 1, 'event': event});
    state('rev:$source', {'max': 1});
    state('observation:$eventId', {
      'journal_event_id': origin,
      'journal_revision': revision,
      'raw_sha256': rawSha,
      'supplement_sha256': journalSupplementSha,
      'source_revision': 1,
    });
    state('tracking:$eventId', {
      'event_id': eventId,
      'event': event,
      'account_id': fixture.scope.ownerId,
      'dataset_key': fixture.scope.datasetKey,
      'binding': {
        for (final key in ['connection_id', 'consent_grant_id', 'writer_epoch'])
          key: fixture.context[key],
      },
      'purpose': 'upload',
      'head_namespace': '',
      'request_id': eventId,
      'request_digest': rawSha,
      if (realistic) 'finalized_at_ms': 1795176000000 + i,
      if (type == 2)
        'disposition': 'serverSuperseded'
      else
        'ack': {
          'protocol': 3,
          'request_id': eventId,
          'request_digest': rawSha,
          'results': [
            {
              'event_id': eventId,
              'status': 'stored',
              'attested': true,
              'durable': true,
              'receipt_id': receiptId,
              'content': content,
            },
          ],
        },
    });
    if (type < 2) {
      state('receipt:$eventId', {
        '_validated': true,
        'attested': true,
        'state': type == 0 ? 'published' : 'not_public',
        'event_id': eventId,
        'receipt_id': receiptId,
        'content': content,
      });
      if (type == 1) {
        state('receipt_due:$eventId', {
          'ms': DateTime.utc(2100).millisecondsSinceEpoch,
        });
      }
    }
  }
  await db.commit(noResult: true);
}
