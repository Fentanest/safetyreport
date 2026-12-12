// 이슈 176 0b단계: queue_attribution_census 도구가 읽기 전용으로 분류별 건수만
// 세는지 합성 DB 하나로 단언한다.
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/upload/share_upload_service.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:safetyreport/community/v3/persistence.dart' show v3StateScope;
import 'package:safetyreport/community/v3/source_queue.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite3;

import '../../tool/diag/queue_attribution_census.dart';

const _owner = '550e8400-e29b-41d4-a716-446655440000';
const _namespace = 'fixture-namespace';
const _local = '8f0cb022-70e1-43c5-8425-121609431017';
const _retired = '11111111-1111-4111-8111-111111111111';
const _unknown = '22222222-2222-4222-8222-222222222222';
const _dataset = 'fixture-dataset';
const _connection = '33333333-3333-4333-8333-333333333333';
const _oldConnection = '55555555-5555-4555-8555-555555555555';
const _grant = '44444444-4444-4444-8444-444444444444';
const _oldGrant = '66666666-6666-4666-8666-666666666666';
final _fingerprint = 'a' * 64;

final _currentContext = <String, Object?>{
  'contributor_fingerprint': _fingerprint,
  'connection_id': _connection,
  'writer_epoch': 7,
  'dataset_key': _dataset,
  'consent_grant_id': _grant,
};
final _originalContext = <String, Object?>{
  'contributor_fingerprint': _fingerprint,
  'connection_id': _oldConnection,
  'writer_epoch': 5,
  'dataset_key': _dataset,
  'consent_grant_id': _oldGrant,
};

String _scope({
  String local = _local,
  Map<String, Object?> context = const {},
}) => v3NormalQueueScope(
  namespace: _namespace,
  owner: _owner,
  local: local,
  context: {..._currentContext, ...context},
);

sqlite3.Database _fixture() {
  final db = sqlite3.sqlite3.openInMemory();
  db.execute('CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)');
  db.execute('''
CREATE TABLE context (id INTEGER PRIMARY KEY, state TEXT,
  contributor_fingerprint TEXT, connection_id TEXT, writer_epoch INTEGER,
  dataset_key TEXT, consent_grant_id TEXT, inactive_reason TEXT)
''');
  db.execute('''
CREATE TABLE source_journal (event_id TEXT PRIMARY KEY,
  project_namespace TEXT, local_dataset_id TEXT, dataset_key TEXT,
  source_report_id TEXT, source_revision INTEGER, event_type TEXT,
  captured_at TEXT, capture_trigger TEXT, schema_version INTEGER,
  parser_version TEXT, payload_json TEXT, payload_sha256 TEXT, eligible INTEGER,
  contributor_fingerprint TEXT, connection_id TEXT, writer_epoch INTEGER,
  consent_grant_id TEXT, personal_save_state TEXT, ack_status TEXT,
  blocked_reason TEXT)
''');
  db.execute('''
CREATE TABLE outbox (event_id TEXT PRIMARY KEY, state TEXT,
  enqueued_trigger TEXT, enqueued_at TEXT)
''');
  db.execute('''
CREATE TABLE v3_source_queue (scope TEXT, item_id TEXT, source_id TEXT, delivery TEXT)
''');
  db.execute('CREATE TABLE v3_client_state (scope TEXT, key TEXT, value TEXT)');
  db.execute('''
CREATE TABLE legacy_outbox_handoff_items (origin TEXT, item_id TEXT,
  storage_scope TEXT, stage TEXT)
''');
  return db;
}

void _meta(sqlite3.Database db, String key, String value) =>
    db.execute('INSERT INTO meta(key,value) VALUES(?,?)', [key, value]);

void _journal(
  sqlite3.Database db,
  String eventId, {
  String local = _local,
  String connection = _connection,
  int epoch = 7,
  String grant = _grant,
  String? blocked,
  String? ackStatus,
}) => db.execute(
  'INSERT INTO source_journal(event_id,project_namespace,local_dataset_id,'
  'dataset_key,source_report_id,source_revision,event_type,captured_at,'
  'capture_trigger,schema_version,parser_version,payload_json,payload_sha256,'
  'eligible,contributor_fingerprint,connection_id,writer_epoch,'
  'consent_grant_id,personal_save_state,ack_status,blocked_reason) '
  'VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
  [
    eventId,
    _namespace,
    local,
    _dataset,
    'report-$eventId',
    1,
    'completed_observation',
    '2026-11-27T11:43:00.000Z',
    'supplement_recapture',
    1,
    '1',
    '{}',
    'b' * 64,
    1,
    _fingerprint,
    connection,
    epoch,
    grant,
    'saved',
    ackStatus,
    blocked,
  ],
);

void _outbox(
  sqlite3.Database db,
  String eventId, {
  String state = 'pending',
  String trigger = 'supplement_recapture',
}) => db.execute(
  'INSERT INTO outbox(event_id,state,enqueued_trigger,enqueued_at) '
  'VALUES(?,?,?,?)',
  [eventId, state, trigger, '2026-11-27T11:43:00.000Z'],
);

void main() {
  test('counts each closed class and never prints ids or hashes', () {
    final db = _fixture();
    addTearDown(db.close);
    _meta(db, 'local_dataset_id', _local);
    _meta(db, 'dataset_history', '[{"dataset_id":"$_retired"}]');
    _meta(
      db,
      'official_account_change_shared_scope_v1',
      '{"remote_scopes":[{"owner":"$_owner","namespace":"$_namespace",'
          '"context":{"contributor_fingerprint":"$_fingerprint",'
          '"connection_id":"$_oldConnection","writer_epoch":5,'
          '"dataset_key":"$_dataset","consent_grant_id":"$_oldGrant"}}]}',
    );
    _meta(db, 'v3_activation:one', '{}');
    db.execute(
      'INSERT INTO context(id,state,contributor_fingerprint,connection_id,'
      'writer_epoch,dataset_key,consent_grant_id) VALUES(1,?,?,?,?,?,?)',
      ['inactive', _fingerprint, _connection, 7, _dataset, _grant],
    );

    // Outbox classes
    _journal(db, 'current');
    _outbox(db, 'current');
    _journal(db, 'middleBlocked', epoch: 6);
    _outbox(db, 'middleBlocked', state: 'blocked');
    _journal(db, 'retired', local: _retired);
    _outbox(db, 'retired');
    _journal(db, 'unknown', local: _unknown);
    _outbox(db, 'unknown');
    _outbox(db, 'orphan', state: 'auth_required');
    _journal(db, 'dead');
    _outbox(db, 'dead', state: 'dead_letter');

    // Journal without outbox and without ACK
    _journal(db, 'unacked', epoch: 6);
    _journal(db, 'acked', ackStatus: 'accepted');

    // v3 pending classes
    final currentScope = _scope();
    final originalScope = _scope(context: _originalContext);
    final retiredScope = _scope(local: _retired);
    final otherScope = 'v2:elsewhere';
    for (final (scope, item) in [
      (currentScope, 'item-current'),
      (currentScope, 'item-bad-state'),
      (currentScope, 'item-bad-obligation'),
      (currentScope, 'item-bad-item'),
      (currentScope, 'item-bad-journal'),
      (currentScope, 'item-no-link'),
      (originalScope, 'item-original'),
      (retiredScope, 'item-retired'),
      (otherScope, 'item-other'),
    ]) {
      db.execute(
        'INSERT INTO v3_source_queue(scope,item_id,source_id,delivery) '
        'VALUES(?,?,?,?)',
        [
          scope,
          item,
          item == 'item-no-link' ? 'report-no-link' : 'report-current',
          'pending',
        ],
      );
    }
    final stateScope = v3StateScope(
      owner: _owner,
      dataset: _dataset,
      local: _local,
    );
    final obligation = normalObligationScope(
      ShareUploadScope(
        projectNamespace: _namespace,
        ownerId: _owner,
        datasetKey: _dataset,
        localDatasetId: _local,
        consentGrantId: _grant,
      ),
    );
    void link(
      String item,
      String event, {
      String? state,
      String? scope,
      String? id,
    }) {
      db.execute('INSERT INTO v3_client_state(scope,key,value) VALUES(?,?,?)', [
        state ?? stateScope,
        'capture_link:$currentScope:$event',
        '{"queue_item_id":"${id ?? item}","scope":"${scope ?? obligation}"}',
      ]);
    }

    link('item-current', 'current');
    link('item-bad-state', 'current', state: 'wrong-state');
    link('item-bad-obligation', 'current', scope: 'wrong-obligation');
    link('item-bad-item', 'current', id: 'other-item');
    link('item-bad-journal', 'missing-event');
    db.execute(
      'INSERT INTO legacy_outbox_handoff_items(origin,item_id,storage_scope,stage) '
      'VALUES(?,?,?,?)',
      ['origin-1', 'item-original', currentScope, 'pending'],
    );

    final result = censusFrom(db);
    expect(result.contextState, 'inactive');
    expect(result.hasFence, isTrue);
    expect(result.hasOwner, isTrue);
    expect(result.hasActivation, isTrue);
    expect(result.datasetHistoryLength, 1);

    expect(result.outboxTotal, 5); // dead_letter excluded
    expect(
      result.outbox['state=pending tuple=current local=current '
          'trigger=supplement_recapture blocked=no'],
      1,
    );
    expect(
      result.outbox['state=blocked tuple=middle_grant_current '
          'local=current trigger=supplement_recapture blocked=no'],
      1,
    );
    expect(
      result.outbox['state=pending tuple=current local=retired '
          'trigger=supplement_recapture blocked=no'],
      1,
    );
    expect(
      result.outbox['state=pending tuple=current local=unknown '
          'trigger=supplement_recapture blocked=no'],
      1,
    );
    expect(
      result.outbox['state=auth_required tuple=orphan local=unknown '
          'trigger=supplement_recapture blocked=no'],
      1,
    );

    expect(result.journalTotal, 1); // acked is excluded
    expect(result.journal.keys.single, contains('tuple=middle_grant_current'));
    expect(result.journal.keys.single, contains('local=current'));
    expect(result.journal.keys.single, contains('blocked=no'));
    expect(result.journal.keys.single, contains('save=saved'));

    expect(result.queueTotal, 9);
    expect(
      result.queue['scope=current link=valid handoff=no local=current'],
      1,
    );
    expect(
      result.queue['scope=current link=bad_state handoff=no local=current'],
      1,
    );
    expect(
      result
          .queue['scope=current link=bad_obligation handoff=no local=current'],
      1,
    );
    expect(
      result.queue['scope=current link=bad_item handoff=no local=current'],
      1,
    );
    expect(
      result.queue['scope=current link=bad_journal handoff=no local=current'],
      1,
    );
    expect(result.queue['scope=current link=none handoff=no local=current'], 1);
    expect(
      result.queue['scope=original link=none handoff=yes local=current'],
      1,
    );
    expect(result.queue['scope=lineage link=none handoff=no local=retired'], 1);
    expect(result.queue['scope=other link=none handoff=no local=unknown'], 1);

    final text = result.render().join('\n');
    for (final secret in [
      _owner,
      _local,
      _retired,
      _unknown,
      _connection,
      _oldConnection,
      _grant,
      _oldGrant,
      _fingerprint,
      currentScope,
      originalScope,
      retiredScope,
      'event-current',
      'report-current',
    ]) {
      expect(text.contains(secret), isFalse, reason: secret);
    }
  });

  test(
    'opens the community.db copy read-only and leaves it unchanged',
    () async {
      final dir = await Directory.systemTemp.createTemp('queue_census_');
      addTearDown(() => dir.delete(recursive: true));
      final path = '${dir.path}/community.db';
      final db = sqlite3.sqlite3.open(path);
      db.execute(
        'CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
      );
      db.execute('CREATE TABLE context (id INTEGER PRIMARY KEY, state TEXT)');
      db.execute('''
CREATE TABLE source_journal (event_id TEXT, project_namespace TEXT,
  local_dataset_id TEXT, dataset_key TEXT, source_report_id TEXT,
  source_revision INTEGER, event_type TEXT, captured_at TEXT,
  capture_trigger TEXT, schema_version INTEGER, parser_version TEXT,
  payload_json TEXT, payload_sha256 TEXT, eligible INTEGER,
  contributor_fingerprint TEXT, connection_id TEXT, writer_epoch INTEGER,
  consent_grant_id TEXT, personal_save_state TEXT, ack_status TEXT,
  blocked_reason TEXT)
''');
      db.execute('''
CREATE TABLE outbox (event_id TEXT, state TEXT, enqueued_trigger TEXT,
  enqueued_at TEXT)
''');
      _outbox(db, 'orphan');
      db.close();
      final before = sha256.convert(await File(path).readAsBytes()).toString();

      final result = census(File(path));

      expect(result.outboxTotal, 1);
      expect(result.outbox.values.single, 1);
      expect(sha256.convert(await File(path).readAsBytes()).toString(), before);
    },
  );
}
