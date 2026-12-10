// ignore_for_file: avoid_print
/// Read-only queue attribution census for the "공유 기록 저장" community.db copy.
///
/// This tool is diagnostics-only and lives outside the app. It opens the copy
/// read-only, runs SELECT statements only, and prints counts. It never prints
/// account ids, tokens, report text, row ids or scope hashes.
///
/// 1. On the phone: 설정 > 데이터 관리 > 공유 기록 저장 → copy `community.db`
///    to a one-time PC folder.
/// 2. On the PC (one line):
///    `SR_CENSUS_DB=/path/to/community.db flutter test tool/diag/queue_attribution_census.dart`
///    (or `... --dart-define=SR_CENSUS_DB=/path/to/community.db`).
/// 3. Delete the copy and the folder right after recording the counts.
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/upload/share_upload_service.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:safetyreport/community/v3/persistence.dart' show v3StateScope;
import 'package:safetyreport/community/v3/source_queue.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite3;

/// Closed tuple classes. `other` and `orphan` are the only failure buckets.
const tupleCurrent = 'current';
const tupleOriginal = 'fence_original';
const tupleMiddleGrantCurrent = 'middle_grant_current';
const tupleMiddleGrantOriginal = 'middle_grant_original';
const tupleMiddleGrantOther = 'middle_grant_other';
const tupleOther = 'other';
const tupleOrphan = 'orphan';

const localCurrent = 'current';
const localRetired = 'retired';
const localUnknown = 'unknown';

const scopeCurrent = 'current';
const scopeOriginal = 'original';
const scopeLineage = 'lineage';
const scopeOther = 'other';

const linkNone = 'none';
const linkValid = 'valid';
const linkBadState = 'bad_state';
const linkBadObligation = 'bad_obligation';
const linkBadItem = 'bad_item';
const linkBadJournal = 'bad_journal';

/// One immutable census input: the current writer and the recorded origin.
final class QueueCensusInput {
  QueueCensusInput({
    required this.current,
    required this.originals,
    required this.namespace,
    required this.owner,
    required this.currentLocal,
    required this.retiredLocals,
  });

  final Map<String, Object?> current;
  final List<Map<String, Object?>> originals;
  final String? namespace;
  final String? owner;
  final String? currentLocal;
  final Set<String> retiredLocals;

  int? get currentEpoch => current['writer_epoch'] as int?;

  String classifyTuple(Object? connection, Object? epoch, Object? grant) {
    if (connection == current['connection_id'] &&
        epoch == current['writer_epoch'] &&
        grant == current['consent_grant_id'] &&
        connection != null) {
      return tupleCurrent;
    }
    for (final original in originals) {
      if (connection == original['connection_id'] &&
          epoch == original['writer_epoch'] &&
          grant == original['consent_grant_id'] &&
          connection != null) {
        return tupleOriginal;
      }
    }
    final middle = _middleEpoch(epoch);
    if (middle && connection is String && connection.isNotEmpty) {
      if (grant == current['consent_grant_id']) return tupleMiddleGrantCurrent;
      if (originals.any((o) => grant == o['consent_grant_id'])) {
        return tupleMiddleGrantOriginal;
      }
      return tupleMiddleGrantOther;
    }
    return tupleOther;
  }

  String classifyLocal(Object? local) {
    if (local == currentLocal) return localCurrent;
    if (local is String && retiredLocals.contains(local)) return localRetired;
    return localUnknown;
  }

  bool _middleEpoch(Object? epoch) {
    if (epoch is! int || currentEpoch is! int) return false;
    for (final original in originals) {
      final base = original['writer_epoch'];
      if (base is int && base < epoch && epoch < currentEpoch!) return true;
    }
    return false;
  }

  /// Scope hashes computed with the app's own [v3NormalQueueScope].
  Map<String, ScopeEntry> queueScopes() {
    final scopes = <String, ScopeEntry>{};
    final owner = this.owner;
    final namespace = this.namespace;
    final currentLocal = this.currentLocal;
    if (owner == null || namespace == null || currentLocal == null) {
      return scopes;
    }
    final locals = <String>{currentLocal, ...retiredLocals};
    final tuples = <(String, Map<String, Object?>)>[
      ('current', current),
      for (final original in originals) ('original', original),
      for (final epoch in _epochs())
        for (final grant in _grants())
          (
            'lineage',
            {
              'connection_id': current['connection_id'],
              'writer_epoch': epoch,
              'consent_grant_id': grant,
            },
          ),
      for (final epoch in _epochs())
        for (final grant in _grants())
          for (final original in originals)
            (
              'lineage',
              {
                'connection_id': original['connection_id'],
                'writer_epoch': epoch,
                'consent_grant_id': grant,
              },
            ),
    ];
    final datasets = <String>{
      for (final dataset in [
        current['dataset_key'],
        for (final original in originals) original['dataset_key'],
      ])
        if (dataset is String) dataset,
    };
    for (final local in locals) {
      final localClass = local == currentLocal ? localCurrent : localRetired;
      for (final (tupleClass, tuple) in tuples) {
        for (final dataset in datasets) {
          final context = {
            'dataset_key': dataset,
            'consent_grant_id': tuple['consent_grant_id'],
            'connection_id': tuple['connection_id'],
            'writer_epoch': tuple['writer_epoch'],
          };
          String scope;
          try {
            scope = v3NormalQueueScope(
              namespace: namespace,
              owner: owner,
              local: local,
              context: context,
            );
          } on ArgumentError {
            // An incomplete tuple cannot name a scope.
            continue;
          }
          final scopeClass = local != currentLocal
              ? scopeLineage
              : tupleClass == 'current'
              ? scopeCurrent
              : tupleClass == 'original'
              ? scopeOriginal
              : scopeLineage;
          final entry = ScopeEntry(scopeClass, localClass);
          final existing = scopes[scope];
          if (existing == null ||
              _rank(scopeClass) > _rank(existing.scopeClass)) {
            scopes[scope] = entry;
          }
        }
      }
    }
    return scopes;
  }

  static int _rank(String scopeClass) => switch (scopeClass) {
    scopeCurrent => 4,
    scopeOriginal => 3,
    scopeLineage => 2,
    _ => 1,
  };

  Iterable<int> _epochs() sync* {
    final epochs = <int>{};
    final top = currentEpoch;
    for (final original in originals) {
      final base = original['writer_epoch'];
      if (base is! int || top == null) continue;
      if (base < top && top - base <= 64) {
        for (var epoch = base + 1; epoch < top; epoch++) {
          epochs.add(epoch);
        }
      }
      epochs.add(base);
    }
    if (top != null) epochs.add(top);
    yield* epochs;
  }

  Iterable<Object?> _grants() sync* {
    final grants = <Object?>{
      current['consent_grant_id'],
      for (final original in originals) original['consent_grant_id'],
    };
    for (final grant in grants) {
      if (grant is String && grant.isNotEmpty) yield grant;
    }
  }
}

/// One computed queue scope and its closed classes.
final class ScopeEntry {
  const ScopeEntry(this.scopeClass, this.localClass);
  final String scopeClass;
  final String localClass;
}

/// Counts grouped by closed labels only.
final class QueueCensusResult {
  QueueCensusResult({
    required this.contextState,
    required this.hasFence,
    required this.hasOwner,
    required this.hasActivation,
    required this.datasetHistoryLength,
    required this.outbox,
    required this.outboxTotal,
    required this.journal,
    required this.journalTotal,
    required this.queue,
    required this.queueTotal,
  });

  final String contextState;
  final bool hasFence;
  final bool hasOwner;
  final bool hasActivation;
  final int datasetHistoryLength;
  final Map<String, int> outbox;
  final int outboxTotal;
  final Map<String, int> journal;
  final int journalTotal;
  final Map<String, int> queue;
  final int queueTotal;

  /// Counts only. Never ids, hashes or row values.
  List<String> render() {
    final lines = <String>[
      'queue attribution census (read-only, counts only)',
      'context: state=$contextState fence=${hasFence ? 'present' : 'absent'} '
          'owner=${hasOwner ? 'present' : 'absent'} '
          'v3_activation=${hasActivation ? 'present' : 'absent'} '
          'dataset_history=$datasetHistoryLength',
      'outbox: total=$outboxTotal',
      for (final key in _sorted(outbox)) '  $key n=${outbox[key]}',
      'journal: total=$journalTotal',
      for (final key in _sorted(journal)) '  $key n=${journal[key]}',
      'v3-pending: total=$queueTotal',
      for (final key in _sorted(queue)) '  $key n=${queue[key]}',
    ];
    return lines;
  }

  static List<String> _sorted(Map<String, int> counts) =>
      counts.keys.toList()..sort();
}

/// Opens [path] read-only and counts queue attribution classes.
QueueCensusResult census(File path) {
  final db = sqlite3.sqlite3.open(path.path, mode: sqlite3.OpenMode.readOnly);
  try {
    return censusFrom(db);
  } finally {
    db.close();
  }
}

/// Counts from an already open read-only [db]. Tests use this directly.
QueueCensusResult censusFrom(sqlite3.Database db) {
  final meta = <String, String>{};
  for (final row in db.select('SELECT key, value FROM meta')) {
    final key = row['key'];
    final value = row['value'];
    if (key is String && value is String) meta[key] = value;
  }
  final current = <String, Object?>{};
  for (final row in db.select('SELECT * FROM context LIMIT 1')) {
    current.addAll(Map<String, Object?>.from(row));
  }
  Map<String, Object?>? remote;
  List<Map<String, Object?>> originals = [];
  final fenceRaw = meta['official_account_change_shared_scope_v1'];
  if (fenceRaw != null) {
    final decoded = _json(fenceRaw);
    if (decoded is Map && decoded['remote_scopes'] is List) {
      final scopes = (decoded['remote_scopes'] as List)
          .whereType<Map>()
          .map((m) => Map<String, Object?>.from(m))
          .toList();
      if (scopes.isNotEmpty) {
        remote = scopes.first;
        originals = scopes
            .map((s) => s['context'])
            .whereType<Map>()
            .map((m) => Map<String, Object?>.from(m))
            .toList();
      }
    }
  }
  final offlineRaw = meta['offline_capture'];
  final capture = offlineRaw == null ? null : _json(offlineRaw);
  if (capture is Map && capture['context'] is Map) {
    originals = [
      ...originals,
      Map<String, Object?>.from(capture['context'] as Map),
    ];
  }
  final retired = <String>{};
  final historyRaw = meta['dataset_history'];
  final history = historyRaw == null ? null : _json(historyRaw);
  if (history is List) {
    for (final entry in history) {
      if (entry is Map) {
        final id = entry['dataset_id'];
        if (id is String && id.isNotEmpty) retired.add(id);
      }
    }
  }
  final currentLocal = current['local_dataset_id'] ?? meta['local_dataset_id'];
  if (currentLocal is String) retired.remove(currentLocal);
  final input = QueueCensusInput(
    current: current,
    originals: originals,
    namespace: remote?['namespace'] as String?,
    owner: remote?['owner'] as String?,
    currentLocal: currentLocal as String?,
    retiredLocals: retired,
  );
  final scopes = input.queueScopes();

  final outbox = <String, int>{};
  var outboxTotal = 0;
  for (final row in db.select('''
SELECT o.state AS state, o.enqueued_trigger AS trigger,
       j.event_id AS journal_event,
       j.local_dataset_id AS local_dataset_id,
       j.connection_id AS connection_id, j.writer_epoch AS writer_epoch,
       j.consent_grant_id AS consent_grant_id,
       j.blocked_reason AS blocked_reason
FROM outbox o LEFT JOIN source_journal j ON j.event_id=o.event_id
WHERE o.state!='dead_letter'
''')) {
    outboxTotal++;
    final tuple = row['journal_event'] == null
        ? tupleOrphan
        : input.classifyTuple(
            row['connection_id'],
            row['writer_epoch'],
            row['consent_grant_id'],
          );
    final key =
        'state=${row['state']} tuple=$tuple '
        'local=${input.classifyLocal(row['local_dataset_id'])} '
        'trigger=${row['trigger']} '
        'blocked=${row['blocked_reason'] == null ? 'no' : 'yes'}';
    outbox[key] = (outbox[key] ?? 0) + 1;
  }

  final journal = <String, int>{};
  var journalTotal = 0;
  for (final row in db.select('''
SELECT j.capture_trigger AS trigger, j.personal_save_state AS save_state,
       j.local_dataset_id AS local_dataset_id,
       j.connection_id AS connection_id, j.writer_epoch AS writer_epoch,
       j.consent_grant_id AS consent_grant_id,
       j.blocked_reason AS blocked_reason
FROM source_journal j
LEFT JOIN outbox o ON o.event_id=j.event_id
WHERE o.event_id IS NULL AND j.ack_status IS NULL
''')) {
    journalTotal++;
    final key =
        'tuple=${input.classifyTuple(row['connection_id'], row['writer_epoch'], row['consent_grant_id'])} '
        'local=${input.classifyLocal(row['local_dataset_id'])} '
        'trigger=${row['trigger']} '
        'blocked=${row['blocked_reason'] == null ? 'no' : 'yes'} '
        'save=${row['save_state']}';
    journal[key] = (journal[key] ?? 0) + 1;
  }

  final queue = <String, int>{};
  var queueTotal = 0;
  final hasQueue = db
      .select(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name='v3_source_queue'",
      )
      .isNotEmpty;
  final hasLinks = db
      .select(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name='v3_client_state'",
      )
      .isNotEmpty;
  final hasHandoff = db
      .select(
        "SELECT 1 FROM sqlite_master WHERE name='legacy_outbox_handoff_items'",
      )
      .isNotEmpty;
  if (hasQueue) {
    for (final row in db.select('''
SELECT q.scope AS scope, q.item_id AS item_id, q.source_id AS source_id
FROM v3_source_queue q WHERE q.delivery='pending'
''')) {
      queueTotal++;
      final scope = row['scope'] as String?;
      final itemId = row['item_id'] as String?;
      final sourceId = row['source_id'] as String?;
      final link = hasLinks && scope != null && itemId != null
          ? _linkClass(
              db,
              current,
              input.namespace,
              input.owner,
              scope,
              itemId,
              sourceId,
              allowedGrants: {
                if (current['consent_grant_id'] is String)
                  current['consent_grant_id'] as String,
                for (final original in input.originals)
                  if (original['consent_grant_id'] is String)
                    original['consent_grant_id'] as String,
              },
            )
          : linkNone;
      final handoff = hasHandoff && _hasHandoff(db, itemId);
      final entry = scope == null ? null : scopes[scope];
      final scopeClass = entry?.scopeClass ?? scopeOther;
      final localClass = entry?.localClass ?? localUnknown;
      final key =
          'scope=$scopeClass link=$link '
          'handoff=${handoff ? 'yes' : 'no'} local=$localClass';
      queue[key] = (queue[key] ?? 0) + 1;
    }
  }

  return QueueCensusResult(
    contextState: '${current['state'] ?? 'absent'}',
    hasFence: remote != null,
    hasOwner: input.owner != null,
    hasActivation: meta.keys.any((k) => k.startsWith('v3_activation:')),
    datasetHistoryLength: history is List ? history.length : 0,
    outbox: outbox,
    outboxTotal: outboxTotal,
    journal: journal,
    journalTotal: journalTotal,
    queue: queue,
    queueTotal: queueTotal,
  );
}

/// Classifies the v3 capture link without printing ids.
/// `valid` needs the state scope, obligation scope, queue item and the linked
/// journal's owner/dataset/grant/local to agree. A bare link is not enough.
String _linkClass(
  sqlite3.Database db,
  Map<String, Object?> current,
  String? namespace,
  String? owner,
  String scope,
  String itemId,
  String? sourceId, {
  required Set<String> allowedGrants,
}) {
  final prefix = 'capture_link:$scope:';
  final rows = db.select(
    'SELECT scope,key,value FROM v3_client_state WHERE key LIKE ?',
    ['$prefix%'],
  );
  if (rows.isEmpty) return linkNone;
  final matching = <sqlite3.Row>[];
  var sawSameSource = false;
  for (final row in rows) {
    final key = row['key'] as String?;
    if (key == null || !key.startsWith(prefix)) return linkBadJournal;
    final value = _json('${row['value']}');
    if (value is! Map) return linkBadObligation;
    if (value['queue_item_id'] == itemId) {
      matching.add(row);
      continue;
    }
    final event = key.substring(prefix.length);
    if (db.select(
      'SELECT 1 FROM source_journal WHERE event_id=? AND source_report_id=?',
      [event, sourceId],
    ).isNotEmpty) {
      sawSameSource = true;
    }
  }
  if (matching.isEmpty) {
    return sawSameSource ? linkBadItem : linkNone;
  }
  var failure = linkNone;
  for (final row in matching) {
    final key = row['key'] as String;
    final value = _json('${row['value']}') as Map;
    final event = key.substring(prefix.length);
    final journal = db.select(
      'SELECT project_namespace,contributor_fingerprint,local_dataset_id,'
      'dataset_key,consent_grant_id,source_report_id FROM source_journal '
      'WHERE event_id=?',
      [event],
    );
    if (journal.isEmpty) {
      failure = linkBadJournal;
      continue;
    }
    final linked = journal.first;
    final journalNamespace = linked['project_namespace'];
    final journalLocal = linked['local_dataset_id'];
    final journalDataset = linked['dataset_key'];
    final journalGrant = linked['consent_grant_id'];
    if (journalNamespace != namespace ||
        linked['contributor_fingerprint'] !=
            current['contributor_fingerprint'] ||
        journalLocal is! String ||
        journalDataset is! String ||
        journalGrant is! String ||
        linked['source_report_id'] != sourceId) {
      failure = linkBadJournal;
      continue;
    }
    if (!allowedGrants.contains(journalGrant)) {
      failure = linkBadJournal;
      continue;
    }
    if (owner == null) {
      failure = linkBadState;
      continue;
    }
    final stateScope = v3StateScope(
      owner: owner,
      dataset: journalDataset,
      local: journalLocal,
    );
    if (row['scope'] != stateScope) {
      failure = linkBadState;
      continue;
    }
    final obligation = normalObligationScope(
      ShareUploadScope(
        projectNamespace: journalNamespace as String,
        ownerId: owner,
        datasetKey: journalDataset,
        localDatasetId: journalLocal,
        consentGrantId: journalGrant,
      ),
    );
    if (value['scope'] != obligation) {
      failure = linkBadObligation;
      continue;
    }
    return linkValid;
  }
  return failure;
}

bool _hasHandoff(sqlite3.Database db, String? itemId) {
  if (itemId == null) return false;
  return db.select(
    'SELECT 1 FROM legacy_outbox_handoff_items WHERE item_id=? LIMIT 1',
    [itemId],
  ).isNotEmpty;
}

Object? _json(String raw) {
  try {
    return jsonDecode(raw);
  } on FormatException {
    return null;
  }
}

void main() {
  final path =
      Platform.environment['SR_CENSUS_DB'] ??
      const String.fromEnvironment('SR_CENSUS_DB');
  test('queue attribution census', () {
    if (path.isEmpty) {
      print('SR_CENSUS_DB=<community.db copy> is required.');
      return;
    }
    final result = census(File(path));
    for (final line in result.render()) {
      print(line);
    }
  });
}
