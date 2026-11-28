import 'package:sqflite/sqflite.dart';
import '../upload/share_upload_service.dart';
import 'normal_observation.dart';
import 'ownership_pending.dart' show v3OwnershipUnconfirmed;
import 'persistence.dart';
import 'wire.dart' show v3SourceKey;

class NormalUploadBacklogCancelled implements Exception {
  const NormalUploadBacklogCancelled();
}

// The second read has up to 11 keys per source plus two bindings.
const _chunkSize = 40;

class _BacklogState implements V3State {
  _BacklogState(this._live);

  final SqlV3State _live;
  final _loaded = <String, Map<String, Object?>?>{};

  Future<void> load(Set<String> keys) async {
    if (keys.isEmpty) return;
    final slots = List.filled(keys.length, '?').join(',');
    final rows = await _live.db.rawQuery(
      'SELECT key,rowid row_id,CASE WHEN length(CAST(value AS BLOB))<=? THEN value END value,'
      'length(CAST(value AS BLOB)) bytes FROM v3_client_state WHERE scope=? AND key IN ($slots)',
      [3 * 1024 * 1024, _live.scope, ...keys],
    );
    // A queried key without a physical row must not trigger a point lookup.
    for (final key in keys) {
      _loaded[key] = null;
    }
    for (final row in rows) {
      _loaded[row['key'] as String] = decodeV3StateValueReadOnly(
        row['value'],
        bytes: row['bytes'] as int,
        rowId: row['row_id'] as int,
      );
    }
  }

  @override
  Future<Map<String, Object?>?> read(String key) async =>
      _loaded.containsKey(key) ? _loaded[key] : _live.read(key);

  @override
  Future<Map<String, Map<String, Object?>>> entries(String prefix) =>
      _live.entries(prefix);

  @override
  Future<void> write(String key, Map<String, Object?> value) =>
      _live.write(key, value);

  @override
  Future<void> remove(String key) => _live.remove(key);
}

class NormalUploadBacklog {
  const NormalUploadBacklog({
    required this.owed,
    required this.completed,
    required this.published,
    required this.blocked,
    required this.awaitingPersonalSave,
    this.oldest,
    this.unconfirmed = 0,
  });
  final int owed, completed, published, blocked, awaitingPersonalSave;
  final int unconfirmed;
  final String? oldest;
  int get pending => owed - completed - blocked - unconfirmed;
}

/// Durable source obligations. Journal pages project hashes and IDs, and state
/// evidence is loaded per chunk without a read transaction. Read errors propagate.
/// Without a current authenticated owner, completion cannot be inferred.
Future<NormalUploadBacklog> readNormalUploadBacklog({
  required DatabaseExecutor db,
  required String namespace,
  required String local,
  required Map<String, Object?> context,
  String? owner,
  String? collectedJobKey,
  bool Function()? isCancelled,
}) async {
  void checkCancelled() {
    if (isCancelled?.call() == true) {
      throw const NormalUploadBacklogCancelled();
    }
  }

  checkCancelled();
  final stateScope = owner == null
      ? null
      : v3StateScope(
          owner: owner,
          dataset: context['dataset_key'],
          local: local,
        );
  final hasState =
      stateScope != null &&
      (await db.rawQuery(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name='v3_client_state'",
      )).isNotEmpty;
  final liveState = hasState ? SqlV3State.readOnly(db, stateScope) : null;
  final scope = owner == null
      ? null
      : ShareUploadScope(
          projectNamespace: namespace,
          ownerId: owner,
          datasetKey: context['dataset_key'] as String,
          localDatasetId: local,
          consentGrantId: context['consent_grant_id'] as String,
        );
  var after = '',
      owed = 0,
      completed = 0,
      published = 0,
      blocked = 0,
      awaiting = 0,
      unconfirmed = 0;
  String? oldest;
  final obligationScope = scope == null ? null : normalObligationScope(scope);
  String completionKey(String source) =>
      'completion_ref:$obligationScope:${v3SourceKey(source)}';

  while (true) {
    checkCancelled();
    final rows = await db.rawQuery(
      '''SELECT $normalObservationColumns,j.personal_save_state,j.blocked_reason
      FROM source_journal j WHERE j.project_namespace=? AND j.local_dataset_id=?
      AND j.dataset_key=? AND j.contributor_fingerprint=? AND j.consent_grant_id=?
      AND (? IS NULL OR EXISTS(SELECT 1 FROM meta cp JOIN source_journal witness
        ON json_valid(cp.value) AND witness.event_id=json_extract(CASE WHEN json_valid(cp.value) THEN cp.value ELSE '{}' END,'\$.journal_event_id')
        AND witness.source_revision=json_extract(CASE WHEN json_valid(cp.value) THEN cp.value ELSE '{}' END,'\$.journal_revision')
        AND witness.personal_save_state='saved' AND witness.source_report_id=j.source_report_id
        AND witness.project_namespace=j.project_namespace AND witness.local_dataset_id=j.local_dataset_id
        AND witness.dataset_key=j.dataset_key AND witness.contributor_fingerprint=j.contributor_fingerprint
        AND witness.consent_grant_id=j.consent_grant_id WHERE cp.key=?||j.source_report_id))
      AND j.source_report_id>? AND NOT EXISTS(SELECT 1 FROM source_journal newer
        WHERE newer.project_namespace=j.project_namespace AND newer.local_dataset_id=j.local_dataset_id
        AND newer.dataset_key=j.dataset_key AND newer.contributor_fingerprint=j.contributor_fingerprint
        AND newer.consent_grant_id=j.consent_grant_id AND newer.source_report_id=j.source_report_id
        AND newer.source_revision>j.source_revision)
      ORDER BY j.source_report_id COLLATE BINARY LIMIT 200''',
      [
        namespace,
        local,
        context['dataset_key'],
        context['contributor_fingerprint'],
        context['consent_grant_id'],
        collectedJobKey,
        collectedJobKey == null ? null : '$collectedJobKey:collected:',
        after,
      ],
    );
    checkCancelled();
    if (rows.isEmpty) break;
    after = rows.last['source_report_id'] as String;
    for (var offset = 0; offset < rows.length; offset += _chunkSize) {
      checkCancelled();
      final chunk = rows.skip(offset).take(_chunkSize);
      final sources = [
        for (final row in chunk)
          if (row['personal_save_state'] == 'saved' &&
              row['blocked_reason'] == null)
            row['source_report_id'] as String,
      ];
      _BacklogState? state;
      NormalBacklogLineage? lineage;
      if (scope != null && liveState != null && sources.isNotEmpty) {
        state = _BacklogState(liveState);
        await state.load({
          for (final source in sources) ...{
            'head:$source',
            'rev:$source',
            completionKey(source),
          },
        });
        checkCancelled();
        final eventIds = <String>{};
        for (final source in sources) {
          final event = (await state.read('head:$source'))?['event'];
          final id = event is Map ? event['event_id'] : null;
          if (id is String) eventIds.add(id);
        }
        await state.load({
          for (final id in eventIds) ...{
            'quarantined:$id',
            'superseded:$id',
            'repair:$id',
            'blocked:$id',
            'observation:$id',
            'tracking:$id',
            'receipt:$id',
            'binding_recovery:$id',
            'batch:$id',
            '$v3OwnershipUnconfirmed$id',
            'renewal:$id',
          },
        });
        checkCancelled();
        lineage = await NormalBacklogLineage.read(db, scope, sources);
        checkCancelled();
      }
      for (final row in chunk) {
        owed++;
        if (row['personal_save_state'] != 'saved') {
          awaiting++;
          continue;
        }
        if (row['blocked_reason'] != null) {
          blocked++;
          continue;
        }
        final captured = row['captured_at'] as String;
        var complete = false;
        final observation = NormalObservation.tryRead(row);
        if (state != null && lineage != null && observation != null) {
          final reference = await lineage.completionReference(
            state,
            observation,
          );
          complete = reference != null;
          if (reference != null) {
            final key = reference['receipt_key'] as String;
            final stored = await state.read(key);
            final receipt = key.startsWith('binding_recovery:')
                ? (stored?['receipt'])
                : stored;
            if (receipt is Map && receipt['state'] == 'published') published++;
          }
        }
        if (!complete && state != null && scope != null) {
          final pointer = await state.read(
            completionKey(row['source_report_id'] as String),
          );
          if ((pointer != null &&
                  pointer['journal_event_id'] == row['event_id'] &&
                  pointer['journal_revision'] == row['source_revision'] &&
                  pointer['raw_sha256'] == row['raw_sha256'] &&
                  pointer['supplement_sha256'] == row['supplement_sha256']) ||
              (observation != null &&
                  (await normalSupersededEventForObservation(
                            state,
                            scope,
                            observation,
                          ) !=
                          null ||
                      await normalOwnershipHoldForObservation(
                            state,
                            scope,
                            observation,
                          ) !=
                          null))) {
            // The exact current observation once referenced evidence which can
            // no longer be validated. Keep K and expose confirmation required;
            // an obsolete pointer for a newer observation is just ordinary K.
            unconfirmed++;
          }
        }
        if (complete) {
          completed++;
        } else if (oldest == null || captured.compareTo(oldest) < 0) {
          oldest = captured;
        }
      }
    }
  }
  return NormalUploadBacklog(
    owed: owed,
    completed: completed,
    published: published,
    blocked: blocked,
    awaitingPersonalSave: awaiting,
    unconfirmed: unconfirmed,
    oldest: oldest,
  );
}
