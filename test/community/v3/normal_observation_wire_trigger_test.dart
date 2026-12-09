import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/capture/raw_ingest.dart'
    show rawCanonicalHash;
import 'package:safetyreport/community/v3/normal_backlog.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:safetyreport/community/v3/wire.dart';

import 'normal_source_fixture.dart';

/// B-0: the status body query must fetch/hash the supplement only when the
/// supplement itself may need the alternate wire form. A raw body escape alone
/// must not trigger the per-row supplement hash.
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

  Future<void> seedRow(
    int index, {
    required Map<String, Object?> supplement,
    required bool rawBodyEscape,
  }) async {
    final db = f.store.db.batch();
    final rawSha = List.filled(64, 'a').join();
    final literalSha = rawCanonicalHash(supplement);
    final wireSha = v3Hash(supplement);
    final source = 'trigger-${index.toString().padLeft(3, '0')}';
    final origin = 'trigger-journal-$index';
    final eventId = 'trigger-event-$index';
    final revision = 30000 + index;
    final receiptId = 'trigger-receipt-$index';
    db.insert(
      'source_journal',
      {
        'event_id': origin,
        'project_namespace': f.scope.projectNamespace,
        'local_dataset_id': f.scope.localDatasetId,
        ...f.context,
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
          'compact': false,
          'raw': {
            'sha256': rawSha,
            'fetched_at': '2026-11-20T12:00:00.000Z',
            'source': 'crawl',
            if (rawBodyEscape) 'body': 'line1\nline2',
          },
          'supplement_sha256': literalSha,
          'supplement': supplement,
        }),
        'eligible': 1,
        'personal_save_state': 'saved',
        'blocked_reason': null,
      }..remove('policy_version'),
    );

    void state(String key, Map<String, Object?> value) {
      db.insert('v3_client_state', {
        'scope': f.state.scope,
        'key': key,
        'value': jsonEncode(value),
      });
    }

    state('${f.bridge.linkPrefix}$origin', {'source_id': source});
    final event = <String, Object?>{
      'event_id': eventId,
      'source_report_id': source,
      'source_revision': 1,
      'raw': {'sha256': rawSha},
      'supplement_sha256': wireSha,
    };
    final content = {
      'source_report_key': v3SourceKey(source),
      'raw_sha256': rawSha,
      'supplement_sha256': wireSha,
      'content_revision': 1,
    };
    state('head:$source', {'revision': 1, 'event': event});
    state('rev:$source', {'max': 1});
    state('observation:$eventId', {
      'journal_event_id': origin,
      'journal_revision': revision,
      'raw_sha256': rawSha,
      'supplement_sha256': literalSha,
      'source_revision': 1,
    });
    state('tracking:$eventId', {
      'event_id': eventId,
      'event': event,
      'account_id': f.scope.ownerId,
      'dataset_key': f.scope.datasetKey,
      'binding': {
        for (final key in ['connection_id', 'consent_grant_id', 'writer_epoch'])
          key: f.context[key],
      },
      'purpose': 'upload',
      'head_namespace': '',
      'request_id': eventId,
      'request_digest': rawSha,
      'finalized_at_ms': 1795176000000 + index,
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
    state('receipt:$eventId', {
      '_validated': true,
      'attested': true,
      'state': 'published',
      'event_id': eventId,
      'receipt_id': receiptId,
      'content': content,
    });
    await db.commit(noResult: true);
  }

  Future<({int completed, int hashes})> read() async {
    NormalObservation.debugResetAlternateWireHashCache();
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
      return (completed: result.completed, hashes: hashes);
    } finally {
      NormalObservation.debugOnAlternateWireHash = previous;
    }
  }

  Future<int> mayNeedWireHash(String eventId) async {
    final row = (await f.store.db.rawQuery(
      'SELECT ($normalJournalMayNeedWireHash) AS need '
      'FROM source_journal j WHERE j.event_id=?',
      [eventId],
    )).single;
    return row['need']! as int;
  }

  test(
    'a raw body escape alone does not fetch or hash a plain supplement',
    () async {
      for (var i = 0; i < 3; i++) {
        await seedRow(
          i,
          supplement: {'result': 'plain supplement $i'},
          rawBodyEscape: true,
        );
      }
      final result = await read();
      expect(result.completed, 3);
      expect(
        result.hashes,
        0,
        reason: 'the supplement has no control character; the raw body does',
      );
    },
  );

  test('every supplement control class still hashes', () async {
    final values = <String>[
      'before\nafter',
      'before\tafter',
      'before\rafter',
      'before\r\nafter',
      'before\u0001after',
    ];
    for (var i = 0; i < values.length; i++) {
      await seedRow(i, supplement: {'result': values[i]}, rawBodyEscape: false);
    }
    final result = await read();
    expect(result.completed, values.length);
    expect(
      result.hashes,
      values.length,
      reason: 'a supplement control character must never be skipped',
    );
  });

  test(
    'a supplement control character still hashes next to a body escape',
    () async {
      for (var i = 0; i < 2; i++) {
        await seedRow(
          i,
          supplement: {'result': 'line1\nline2 $i'},
          rawBodyEscape: true,
        );
      }
      final result = await read();
      expect(result.completed, 2);
      expect(result.hashes, 2);
    },
  );

  test(
    'every contract supplement whose server hash differs still needs the wire hash',
    () async {
      final vectors =
          jsonDecode(
                File(
                  'contracts/community-ingest-v2/vectors/wire.json',
                ).readAsStringSync(),
              )
              as Map;
      final cases = (vectors['supplement_hash_cases'] as List).cast<Map>();
      var differing = 0;
      for (var index = 0; index < cases.length; index++) {
        final vector = cases[index];
        final name = vector['name'] as String;
        final supplement = (vector['supplement'] as Map)
            .cast<String, Object?>();
        final serverSha = (vector['server'] as Map)['sha256'] as String;
        final literalShaVector = (vector['literal'] as Map)['sha256'] as String;
        // The stored journal digest is the literal canonical form; the server
        // form is the alternate wire hash.
        final literalSha = rawCanonicalHash(supplement);
        final wireSha = v3Hash(supplement);
        expect(literalSha, literalShaVector, reason: '$name literal canonical');
        expect(wireSha, serverSha, reason: '$name server canonical');
        final differs = wireSha != literalSha;
        if (differs) differing++;
        final eventId = 'vector-supplement-$name';
        await f.store.db.insert(
          'source_journal',
          {
            'event_id': eventId,
            'project_namespace': f.scope.projectNamespace,
            'local_dataset_id': f.scope.localDatasetId,
            ...f.context,
            'source_report_id': 'vector-source-$name',
            'source_revision': 40000 + index,
            'event_type': 'upsert',
            'captured_at': '2026-11-20T12:00:00.000Z',
            'capture_trigger': 'realtime',
            'schema_version': 3,
            'parser_version': 'test',
            'payload_json': '{}',
            'payload_sha256': List.filled(64, 'a').join(),
            'raw_event_json': jsonEncode({
              'compact': false,
              'raw': {
                'sha256': List.filled(64, 'a').join(),
                'fetched_at': '2026-11-20T12:00:00.000Z',
                'source': 'crawl',
              },
              'supplement_sha256': literalSha,
              'supplement': supplement,
            }),
            'eligible': 1,
            'personal_save_state': 'saved',
            'blocked_reason': null,
          }..remove('policy_version'),
        );
        final need = await mayNeedWireHash(eventId);
        if (differs) {
          expect(
            need,
            1,
            reason:
                '$name: the stored literal digest differs from the server '
                'hash, so the journal row must fetch/hash the supplement',
          );
        } else {
          expect(need, 0, reason: '$name: identical hashes need no wire form');
        }
      }
      // The four contract cases are newline, tab, crlf and U+0001: each one
      // stores a literal control character, so each server hash differs.
      expect(differing, 4, reason: 'the vector set still exercises four forms');

      // Control: a genuinely plain supplement must evaluate to 0, so the
      // assertion above cannot pass merely because the expression is always 1.
      await f.store.db.insert(
        'source_journal',
        {
          'event_id': 'vector-supplement-plain',
          'project_namespace': f.scope.projectNamespace,
          'local_dataset_id': f.scope.localDatasetId,
          ...f.context,
          'source_report_id': 'vector-source-plain',
          'source_revision': 40099,
          'event_type': 'upsert',
          'captured_at': '2026-11-20T12:00:00.000Z',
          'capture_trigger': 'realtime',
          'schema_version': 3,
          'parser_version': 'test',
          'payload_json': '{}',
          'payload_sha256': List.filled(64, 'a').join(),
          'raw_event_json': jsonEncode({
            'compact': false,
            'raw': {
              'sha256': List.filled(64, 'a').join(),
              'fetched_at': '2026-11-20T12:00:00.000Z',
              'source': 'crawl',
            },
            'supplement_sha256': rawCanonicalHash({
              'result': 'plain supplement',
            }),
            'supplement': {'result': 'plain supplement'},
          }),
          'eligible': 1,
          'personal_save_state': 'saved',
          'blocked_reason': null,
        }..remove('policy_version'),
      );
      expect(await mayNeedWireHash('vector-supplement-plain'), 0);
    },
  );

  test('a literal backslash remains a harmless false positive', () async {
    await seedRow(
      0,
      supplement: {'result': r'before\nafter'},
      rawBodyEscape: false,
    );
    final result = await read();
    expect(result.completed, 1);
    expect(
      result.hashes,
      1,
      reason: 'the escaped-looking text is still checked; the result is null',
    );
  });
}
