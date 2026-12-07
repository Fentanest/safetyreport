// 중립 community.db 판정 시험이 함께 쓰는 공유 흔적 변이 모음.
// 각 변이는 중립 DB(CommunityStore.open 이 만든 상태)에 하나의 공유 흔적만 더한다.
import 'dart:convert';

import 'package:sqflite_common_ffi/sqflite_ffi.dart';

typedef CommunityHistoryMutation = Future<void> Function(String communityPath);

Future<void> editCommunityDb(
  String communityPath,
  Future<void> Function(Database db) body,
) async {
  final db = await databaseFactory.openDatabase(communityPath);
  try {
    await body(db);
  } finally {
    await db.close();
  }
}

Future<Map<String, String>> readCommunityMeta(String communityPath) async {
  final db = await databaseFactory.openDatabase(
    communityPath,
    options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
  );
  try {
    final rows = await db.query('meta');
    return {
      for (final row in rows) row['key']! as String: row['value']! as String,
    };
  } finally {
    await db.close();
  }
}

Future<void> _setMeta(String path, String key, String value) => editCommunityDb(
  path,
  (db) =>
      db.update('meta', {'value': value}, where: 'key = ?', whereArgs: [key]),
);

Future<void> _deleteMeta(String path, String key) => editCommunityDb(
  path,
  (db) => db.delete('meta', where: 'key = ?', whereArgs: [key]),
);

Future<void> _insertJournalRow(String path) => editCommunityDb(
  path,
  (db) => db.insert('source_journal', {
    'event_id': 'e1',
    'project_namespace': 'ns',
    'local_dataset_id': 'd1',
    'dataset_key': 'dk',
    'source_report_id': 's1',
    'source_revision': 1,
    'event_type': 'created',
    'captured_at': '2026-12-07T00:00:00.000Z',
    'capture_trigger': 'manual',
    'schema_version': 1,
    'parser_version': 'v1',
    'payload_json': '{}',
    'payload_sha256': 'a' * 64,
    'eligible': 1,
  }),
);

Future<void> _setReceipt(
  String path,
  void Function(Map<String, Object?> receipt) mutate,
) async {
  final raw = (await readCommunityMeta(path))['creation_receipt']!;
  final receipt = jsonDecode(raw) as Map<String, Object?>;
  mutate(receipt);
  await _setMeta(path, 'creation_receipt', jsonEncode(receipt));
}

final Map<String, CommunityHistoryMutation> communitySharedHistoryVariants = {
  'context row': (path) => editCommunityDb(
    path,
    (db) => db.insert('context', {'id': 1, 'state': 'inactive'}),
  ),
  'active context row': (path) => editCommunityDb(
    path,
    (db) => db.insert('context', {'id': 1, 'state': 'active'}),
  ),
  'missing context table': (path) =>
      editCommunityDb(path, (db) => db.execute('DROP TABLE context')),
  'missing schema_version': (path) => _deleteMeta(path, 'schema_version'),
  'missing local_dataset_id': (path) => _deleteMeta(path, 'local_dataset_id'),
  'source_journal row': _insertJournalRow,
  'outbox row': (path) async {
    await _insertJournalRow(path);
    await editCommunityDb(
      path,
      (db) => db.insert('outbox', {
        'event_id': 'e1',
        'state': 'pending',
        'enqueued_trigger': 'manual',
        'enqueued_at': '2026-12-07T00:00:00.000Z',
      }),
    );
  },
  'v3_source_queue row': (path) async {
    await editCommunityDb(
      path,
      (db) => db.execute('CREATE TABLE v3_source_queue (x TEXT)'),
    );
    await editCommunityDb(
      path,
      (db) => db.insert('v3_source_queue', {'x': 'row'}),
    );
  },
  'auth_authority row': (path) async {
    await editCommunityDb(
      path,
      (db) => db.execute('CREATE TABLE auth_authority (x TEXT)'),
    );
    await editCommunityDb(
      path,
      (db) => db.insert('auth_authority', {'x': 'row'}),
    );
  },
  'rebuild_jobs row': (path) => editCommunityDb(
    path,
    (db) => db.insert('rebuild_jobs', {
      'run_id': 'r1',
      'required_version': 'v',
      'local_dataset_id': 'd1',
      'source_account_namespace': 'n1',
      'state': 'pending',
      'updated_at': '2026-12-07T00:00:00.000Z',
    }),
  ),
  'shared lease': (path) => editCommunityDb(
    path,
    (db) => db.insert('leases', {
      'name': 'upload',
      'owner': 'o',
      'until': '2026-12-07T00:00:00.000Z',
    }),
  ),
  'auth_refresh lease': (path) => editCommunityDb(
    path,
    (db) => db.insert('leases', {
      'name': 'auth_refresh',
      'owner': 'o',
      'until': '2026-12-07T00:00:00.000Z',
    }),
  ),
  'non-empty dataset_history': (path) =>
      _setMeta(path, 'dataset_history', '["a"]'),
  'broken dataset_history': (path) =>
      _setMeta(path, 'dataset_history', '{not-json'),
  'advanced next_revision': (path) => _setMeta(path, 'next_revision', '2'),
  'meta.access key': (path) => editCommunityDb(
    path,
    (db) => db.insert('meta', {'key': 'revoke_pending', 'value': '1'}),
  ),
  'work_generation meta.access key': (path) => editCommunityDb(
    path,
    (db) => db.insert('meta', {'key': 'work_generation', 'value': '1'}),
  ),
  'ACTIVATED receipt': (path) =>
      _setReceipt(path, (receipt) => receipt['phase'] = 'ACTIVATED'),
  'ACTIVATING receipt': (path) =>
      _setReceipt(path, (receipt) => receipt['phase'] = 'ACTIVATING'),
  'receipt with activation': (path) =>
      _setReceipt(path, (receipt) => receipt['activation'] = 'a'),
  'v1 receipt': (path) => _setMeta(
    path,
    'creation_receipt',
    jsonEncode({
      'v': 1,
      'creator': 'c',
      'operation': 'o',
      'created_at': '2026-12-07T00:00:00.000Z',
    }),
  ),
  'db_incarnation alone': (path) async {
    await _setMeta(
      path,
      'db_incarnation',
      '0000a000-0000-4000-8000-00000000a001',
    );
    await editCommunityDb(
      path,
      (db) =>
          db.delete('meta', where: 'key = ?', whereArgs: ['creation_receipt']),
    );
  },
  'db_incarnation mismatch': (path) =>
      _setMeta(path, 'db_incarnation', '0000a000-0000-4000-8000-00000000a999'),
  'unknown meta key': (path) => editCommunityDb(
    path,
    (db) => db.insert('meta', {'key': 'unknown_key', 'value': '1'}),
  ),
  'known non-neutral meta key (ingest_status)': (path) => editCommunityDb(
    path,
    (db) => db.insert('meta', {'key': 'ingest_status', 'value': '{}'}),
  ),
  'unknown table': (path) => editCommunityDb(
    path,
    (db) => db.execute('CREATE TABLE rogue_table (x TEXT)'),
  ),
  'legacy migration staging table': (path) => editCommunityDb(
    path,
    (db) => db.execute('CREATE TABLE upload_runs_v2 (x TEXT)'),
  ),
};
