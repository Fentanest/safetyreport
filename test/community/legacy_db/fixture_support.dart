import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const origin = 'https://example.invalid';
const at = '2026-10-20T00:00:00.000Z';
const receipt = '11111111-1111-4111-8111-111111111111';
const context = <String, Object?>{
  'contributor_fingerprint': 'synthetic-fp',
  'connection_id': '22222222-2222-4222-8222-222222222222',
  'writer_epoch': 7,
  'dataset_key': 'synthetic-dataset',
  'consent_grant_id': '33333333-3333-4333-8333-333333333333',
  'policy_version': 'synthetic-policy',
  'consent_text_sha256': 'synthetic-consent',
  'source_app': 'safetyreport-mobile',
  'source_mode': 'standalone',
};

final historical =
    (jsonDecode(
              File(
                'test/fixtures/legacy_db/historical_schemas.json',
              ).readAsStringSync(),
            )
            as Map)
        .cast<String, dynamic>();
final sources = (historical['sources'] as Map).cast<String, dynamic>();

Map<String, dynamic> schemaFor(String label) =>
    (historical['schemas'][sources[label]['schema']] as Map)
        .cast<String, dynamic>();

/// DDL is frozen from git, never manufactured by creating the current DB and
/// dropping columns. The rows below are invented, with no user data or network.
Future<void> applyHistorical(Database db, String label) async {
  final schema = schemaFor(label);
  final community = schema['community'] as Map;
  for (final sql in [...community['base'], ...community['backfill']]) {
    await db.execute(sql as String);
  }
  final rows = await db.query(
    'meta',
    where: 'key=?',
    whereArgs: ['schema_version'],
  );
  var version = rows.isEmpty ? 1 : int.parse(rows.single['value'] as String);
  for (var step = version + 1; step <= schema['community_version']; step++) {
    await db.transaction((tx) async {
      for (final sql in community['migrations']['$step'] as List) {
        await tx.execute(sql as String);
      }
      await tx.insert('meta', {
        'key': 'schema_version',
        'value': '$step',
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    });
    version = step;
  }
  await db.insert('meta', {
    'key': 'schema_version',
    'value': '$version',
  }, conflictAlgorithm: ConflictAlgorithm.replace);
}

Future<Database> createCommunity(String path, String label) async {
  final db = await databaseFactoryFfi.openDatabase(path);
  await applyHistorical(db, label);
  for (final entry in {
    'local_dataset_id': 'synthetic-local',
    'next_revision': '100',
    'dataset_history': '[]',
    'ingest_status': jsonEncode({
      'consent': {
        'state': 'active',
        'policy_version': context['policy_version'],
      },
      'ingest': {
        'contracts': [2],
        'raw_policy_version': context['policy_version'],
      },
    }),
  }.entries) {
    await db.insert('meta', {'key': entry.key, 'value': entry.value});
  }
  await db.insert('context', {'id': 1, 'state': 'active', ...context});
  await db.insert('upload_runs', {
    'run_id': 'historical-run',
    'trigger': 'manual',
    'started_at': at,
    'finished_at': at,
    'result': 'success',
    'counts_json': '{"acked":1}',
  });
  return db;
}

const selectedLegacy = {
  'pending',
  'raw',
  'unqueued',
  'bad-receipt',
  'null-dataset',
  'old-local',
};

Future<void> seedJournal(Database db, {String prefix = ''}) async {
  final columns = (await db.rawQuery(
    'PRAGMA table_info(source_journal)',
  )).map((r) => r['name']).toSet();
  final ids = [
    'pending',
    'raw',
    'unqueued',
    'bad-receipt',
    'null-dataset',
    'old-local',
    'null-fingerprint',
    'foreign-owner',
    'durable',
    'future',
    'later',
    'blocked',
  ];
  for (var i = 0; i < ids.length; i++) {
    final id = ids[i];
    final payload = jsonEncode({'fixture': '합성\n"$id"', 'value': null});
    final journal = <String, Object?>{
      'event_id': '$prefix$id',
      'project_namespace': projectNamespace(origin),
      'local_dataset_id': id == 'old-local'
          ? 'previous-local'
          : 'synthetic-local',
      'dataset_key': id == 'null-dataset' ? null : context['dataset_key'],
      'source_report_id': '$prefix${id == 'later' ? 'future' : id}',
      'source_revision': i + 1 + (prefix.isEmpty ? 0 : 20),
      'event_type': 'completed_observation',
      'captured_at': at,
      'capture_trigger': 'manual',
      'schema_version': 1,
      'parser_version': 'synthetic-historical-parser',
      'payload_json': payload,
      'payload_sha256': sha256.convert(utf8.encode(payload)).toString(),
      'eligible': 1,
      'contributor_fingerprint': id == 'null-fingerprint'
          ? null
          : id == 'foreign-owner'
          ? 'other-fp'
          : context['contributor_fingerprint'],
      'connection_id': context['connection_id'],
      'writer_epoch': 7,
      'consent_grant_id': context['consent_grant_id'],
      if (id == 'durable' || id == 'bad-receipt') ...{
        'ack_status': 'accepted',
        'acked_at': at,
        'receipt_id': id == 'durable' ? receipt : 'not-a-durable-receipt',
        'projection_status': 'published',
      },
      if (columns.contains('report_number'))
        'report_number': 'SYNTHETIC-$prefix$id',
      if (columns.contains('raw_event_json'))
        'raw_event_json': id == 'raw'
            ? jsonEncode({
                'raw': {
                  'body': '{"result":{}}',
                  'source': 'app_detail',
                  'fetched_at': at,
                  'size': 13,
                  'sha256': sha256
                      .convert(utf8.encode('{"result":{}}'))
                      .toString(),
                },
                'supplement': {},
                'supplement_sha256': sha256
                    .convert(utf8.encode('{}'))
                    .toString(),
              })
            : null,
    };
    await db.insert('source_journal', journal);
    if (id == 'unqueued' || id == 'bad-receipt') continue;
    await db.insert('outbox', {
      'event_id': '$prefix$id',
      'state': id == 'blocked' ? 'blocked' : 'pending',
      'next_retry_at': id == 'future' ? '2099-01-01T00:00:00.000Z' : at,
      'enqueued_trigger': 'manual',
      'enqueued_at': at,
    });
  }
}

Future<void> createPersonal(String path, String label) async {
  final schema = schemaFor(label);
  final db = await databaseFactoryFfi.openDatabase(path);
  try {
    for (final sql in schema['personal'] as List) {
      await db.execute(sql as String);
    }
    await db.setVersion(schema['personal_version'] as int);
    for (final id in ['ready', 'missing', 'corrupt', 'unsupported']) {
      await db.insert('reports', {
        'ID': id,
        '신고번호': 'SYNTHETIC-$id',
        '신고명': '합성 신고',
        '처리상태': '수용',
        '상태': '수용',
        'category': 'traffic',
        '신고내용': '합성\n"검증"',
        '별점': null,
        'entry_value': '',
      });
      if (id == 'missing') continue;
      final bytes = utf8.encode(
        id == 'unsupported' ? '[]' : '{"result":{"fixture":"합성"}}',
      );
      await db.insert('report_detail_raw', {
        'ID': id,
        'raw_zlib': zlib.encode(bytes),
        'raw_sha256': id == 'corrupt'
            ? '0' * 64
            : sha256.convert(bytes).toString(),
        'raw_size': bytes.length,
        'source': 'app_detail',
        'fetched_at': at,
      });
    }
    await db.insert('report_override', {
      'ID': 'ready',
      'column_name': '별점사유',
      'value': '합성 사용자 수정',
      'updated_at': 1,
    });
    await db.insert('sync_meta', {'key': 'fixture', 'value': 'synthetic'});
  } finally {
    await db.close();
  }
}

Future<List<Map<String, Object?>>> snapshot(
  Database db,
  String table, {
  String? where,
  List<Object?>? args,
}) => db.query(
  table,
  where: where,
  whereArgs: args,
  orderBy: table == 'outbox' ? 'event_id' : null,
);
