import '../../services/sync_operation_admission.dart';
// 중앙 manifest → server_completed 교체 + 삭제 처리 (S-04).
import 'dart:convert';
import 'package:sqflite/sqflite.dart';

import '../community_store.dart';

/// manifest 한 페이지. 키는 completed fact key 앞 24hex.
class ManifestPage {
  const ManifestPage({
    required this.keys,
    required this.manifestToken,
    this.after,
    this.total,
    this.datasetKey,
    this.writerEpoch,
  });

  /// 검증된 응답 JSON(`validManifestPage`)에서 만든다.
  factory ManifestPage.fromJson(Map<String, Object?> j) => ManifestPage(
    keys: (j['key_prefixes'] as List).cast<String>(),
    manifestToken: j['manifest_token'] as String,
    after: j['next_after'] as String?,
    total: j['total'] as int,
    datasetKey: j['dataset_key'] as String,
    writerEpoch: j['writer_epoch'] as int,
  );

  final List<String> keys;
  final String manifestToken;

  /// 다음 페이지 요청용 커서. null = 마지막 페이지.
  final String? after;

  /// 서버가 센 전체 개수(모든 페이지 같아야 함). null 이면 검사하지 않는다(단위 테스트용 페이지).
  final int? total;
  final String? datasetKey;
  final int? writerEpoch;
}

/// manifest 전 페이지를 받아 server_completed 를 교체한다 (S-04, PC `refresh_server_completed` 와 같은 규칙).
///
/// 모든 페이지의 manifest_token·total 이 같고, 받은 개수 = total, 중복 없음, 페이지의 dataset_key·writer_epoch 가
/// 현재 연결과 같을 때만 한 트랜잭션으로 교체한다. 토큰이 바뀌면 처음부터 다시(최대 3회). 실패하면 false 를 반환하고
/// 이전 목록을 그대로 둔다 — 수집·초기화를 시작하지 않는다(fail-closed, manifest_unavailable).
///
/// [fetchPage] = (after, limit) → page. limit ≤ 5000.
Future<bool> refreshServerCompleted({
  required String datasetKey,
  required int writerEpoch,
  required Future<ManifestPage?> Function(String? after, int limit) fetchPage,
  CommunityStore? store,
  DateTime? now,
  Future<bool> Function(Transaction tx)? commitAllowed,
}) async {
  const limit = 5000;
  final s = store ?? await CommunityStore.open();
  final suffix = newUuidV4().replaceAll('-', '');
  final stage = 'sr_manifest_$suffix';
  final cursors = '${stage}_cursors';
  final release = await s.retainConnection();
  var stageCreated = false;
  try {
    await s.db.execute(
      'CREATE TEMP TABLE $stage (key_prefix TEXT PRIMARY KEY NOT NULL)',
    );
    stageCreated = true;
    await s.db.execute(
      'CREATE TEMP TABLE $cursors (cursor TEXT PRIMARY KEY NOT NULL)',
    );
    for (var attempt = 0; attempt < 3; attempt++) {
      await s.db.delete(stage);
      await s.db.delete(cursors);
      String? token;
      int? total;
      String? after;
      var count = 0;
      var retry = false;
      while (true) {
        final page = await fetchPage(after, limit);
        if (page == null ||
            page.keys.length > limit ||
            page.keys.any((k) => k.isEmpty)) {
          return false;
        }
        if ((page.datasetKey != null && page.datasetKey != datasetKey) ||
            (page.writerEpoch != null && page.writerEpoch != writerEpoch)) {
          return false;
        }
        if (token == null) {
          token = page.manifestToken;
          total = page.total;
          if (token.isEmpty || (total != null && total < 0)) return false;
        } else if (page.manifestToken != token || page.total != total) {
          retry = true;
          break;
        }
        try {
          await s.transaction((tx) async {
            final batch = tx.batch();
            for (final key in page.keys) {
              batch.insert(stage, {
                'key_prefix': key,
              }, conflictAlgorithm: ConflictAlgorithm.abort);
            }
            if (page.after != null) {
              batch.insert(cursors, {
                'cursor': page.after,
              }, conflictAlgorithm: ConflictAlgorithm.abort);
            }
            await batch.commit(noResult: true);
          });
        } on DatabaseException {
          return false;
        }
        count += page.keys.length;
        if (total != null && count > total) return false;
        if (page.after == null) break;
        if (page.keys.isEmpty || (total != null && count >= total)) {
          return false;
        }
        after = page.after;
      }
      if (retry) continue;
      if (total != null && count != total) return false;
      final at = isoUtc(now ?? DateTime.now());
      return await s.transaction((tx) async {
        if (commitAllowed != null && !await commitAllowed(tx)) return false;
        await tx.rawDelete('DELETE FROM server_completed WHERE dataset_key=?', [
          datasetKey,
        ]);
        await tx.rawInsert(
          'INSERT INTO server_completed(dataset_key,key_prefix,fetched_at) SELECT ?,key_prefix,? FROM $stage',
          [datasetKey, at],
        );
        await s.setMeta('manifest_scope', '$datasetKey:$writerEpoch', tx);
        return true;
      });
    }
    return false;
  } finally {
    try {
      if (stageCreated) {
        await s.db.execute('DROP TABLE IF EXISTS temp.$cursors');
        await s.db.execute('DROP TABLE IF EXISTS temp.$stage');
      }
    } finally {
      release();
    }
  }
}

/// 삭제 대기 표시: journal 과 같은 community.db 의 meta 행(삭제별). 값 {"state":"prepared"|"confirmed"} — PC 와 같은 규칙.
const String deletionKeyPrefix = 'deletion_pending:';

const _deletionScopeColumns = [
  'contributor_fingerprint',
  'dataset_key',
  'consent_grant_id',
  'connection_id',
];

String? _stateOf(Object? raw) {
  try {
    final v = jsonDecode('$raw');
    return v is Map ? v['state'] as String? : null;
  } catch (_) {
    return null; // 손상된 값은 prepared 처럼 다룬다(막기만 하고 지우지 않음)
  }
}

Future<T> _deletionWrite<T>(
  CommunityStore store,
  Future<T> Function(Transaction tx) body,
) {
  final guard = AccountChangeGuard.current;
  if (guard == null) return store.transaction(body);
  if (!identical(store, guard.store)) {
    throw const AccountChangeFailure('deletion_store');
  }
  return guard.write('deletion', body);
}

/// 중앙 삭제를 요청하기 **전에** prepared 표시를 남긴다. 못 쓰면 예외 → 중앙 삭제를 요청하지 않는다.
Future<String> beginDeletion({CommunityStore? store}) async {
  final s = store ?? await CommunityStore.open();
  final id = newUuidV4();
  await _deletionWrite(s, (tx) async {
    final context = await tx.query(
      'context',
      columns: _deletionScopeColumns,
      where: 'id=1',
    );
    final current = context.isEmpty
        ? const <String, Object?>{}
        : context.single;
    final scope = {
      for (final column in _deletionScopeColumns)
        if (current[column] case final String value when value.isNotEmpty)
          column: value,
    };
    await s.setMeta(
      '$deletionKeyPrefix$id',
      jsonEncode({
        'state': 'prepared',
        'at': isoUtc(DateTime.now()),
        if (scope.isNotEmpty) ...{
          'scope': scope,
          'request_rowid': await _journalBoundary(tx),
        },
      }),
      tx,
    );
  });
  return id;
}

/// 중앙이 **확실히 거절**했을 때만(4xx) 그 prepared 표시 하나를 지운다. 응답 불명이면 부르지 않는다.
Future<void> cancelDeletion(String id, {CommunityStore? store}) async {
  final s = store ?? await CommunityStore.open();
  await _deletionWrite(s, (tx) async {
    final rows = await tx.rawQuery('SELECT value FROM meta WHERE key=?', [
      '$deletionKeyPrefix$id',
    ]);
    if (rows.isNotEmpty && _stateOf(rows.first['value']) == 'prepared') {
      await tx.rawDelete('DELETE FROM meta WHERE key=?', [
        '$deletionKeyPrefix$id',
      ]);
    }
  });
}

/// 중앙 삭제 성공 뒤: 모든 표시를 confirmed 로 바꾸고(그 시점까지 전부가 지워졌다) 곧바로 적용한다.
/// 적용이 실패해도 confirmed 표시가 남아 업로드·reshare 를 막는다.
Future<void> confirmDeletion({CommunityStore? store}) async {
  final s = store ?? await CommunityStore.open();
  await _deletionWrite(s, (tx) async {
    final rows = await tx.rawQuery(
      'SELECT key, value FROM meta WHERE key LIKE ?',
      ['$deletionKeyPrefix%'],
    );
    final boundary = await _journalBoundary(tx);
    for (final row in rows) {
      // A repeated confirmation must not extend a previous deletion.
      if (_stateOf(row['value']) == 'confirmed') continue;
      final marker = jsonDecode(row['value'] as String) as Map;
      await s.setMeta(
        row['key'] as String,
        jsonEncode({
          ...marker,
          'state': 'confirmed',
          'at': isoUtc(DateTime.now()),
          'through_rowid': boundary,
        }),
        tx,
      );
    }
  });
  await applyPendingDeletion(store: s);
}

Future<int> _journalBoundary(Transaction tx) async {
  final rows = await tx.rawQuery('SELECT max(rowid) AS m FROM source_journal');
  return (rows.single['m'] as int?) ?? 0;
}

int? _storedRowid(Map marker, String key) {
  if (!marker.containsKey(key)) return null;
  final value = marker[key];
  if (value is! int || value < 0) {
    throw const FormatException('invalid deletion boundary');
  }
  return value;
}

/// Apply confirmed deletion before any new capture in the same transaction.
/// The confirmation fences the last affected row even if applying it fails.
Future<bool> applyPendingDeletionIn(Transaction tx) async {
  final rows = await tx.rawQuery(
    'SELECT key, value FROM meta WHERE key LIKE ?',
    ['$deletionKeyPrefix%'],
  );
  final confirmed = rows
      .where((row) => _stateOf(row['value']) == 'confirmed')
      .toList();
  if (confirmed.isEmpty) return rows.isEmpty;
  for (final row in confirmed) {
    final marker = jsonDecode(row['value'] as String) as Map;
    final through =
        _storedRowid(marker, 'through_rowid') ?? await _journalBoundary(tx);
    var where = 'rowid <= ?';
    final args = <Object?>[through];
    if (marker.containsKey('scope')) {
      final scope = marker['scope'];
      final request = _storedRowid(marker, 'request_rowid');
      if (scope is! Map ||
          scope.isEmpty ||
          request == null ||
          request > through ||
          scope.entries.any(
            (entry) =>
                !_deletionScopeColumns.contains(entry.key) ||
                entry.value is! String ||
                (entry.value as String).isEmpty,
          )) {
        throw const FormatException('invalid deletion scope');
      }
      // Existing observations were already eligible for deletion. During the
      // request, only a known change of binding starts a different scope.
      final sameScope = [
        for (final column in _deletionScopeColumns)
          if (scope.containsKey(column)) '($column IS NULL OR $column = ?)',
      ];
      where += ' AND (rowid <= ? OR (${sameScope.join(' AND ')}))';
      args.add(request);
      args.addAll([
        for (final column in _deletionScopeColumns)
          if (scope.containsKey(column)) scope[column],
      ]);
    }
    await _blockDeletedJournal(tx, where, args);
    await tx.rawDelete('DELETE FROM meta WHERE key=?', [row['key']]);
  }
  await tx.rawDelete('DELETE FROM server_completed');
  return rows.length == confirmed.length;
}

Future<void> _blockDeletedJournal(
  Transaction tx, String where, List<Object?> args,
) async {
  await tx.rawUpdate(
    "UPDATE source_journal SET blocked_reason='deleted_by_user' WHERE $where "
    "AND (blocked_reason IS NULL OR blocked_reason != 'deleted_by_user')",
    args,
  );
  await tx.rawUpdate(
    "UPDATE outbox SET state='blocked', last_error_code='deleted_by_user' "
    "WHERE state != 'dead_letter' AND event_id IN (SELECT event_id FROM source_journal WHERE $where)",
    args,
  );
}

/// Applied only after the caller matched a conditional account-change
/// receipt against the complete old journal under its existing file hold.
Future<void> applyPreviousOfficialAccountDeletionIn(
  Transaction tx, {
  required String project,
  required String ownerFingerprint,
  required String localDataset,
  required Set<String> previousDatasets,
}) async {
  for (final dataset in previousDatasets) {
    await _blockDeletedJournal(
      tx, 'project_namespace=? AND contributor_fingerprint=? AND local_dataset_id=? AND dataset_key=?',
      [project, ownerFingerprint, localDataset, dataset],
    );
    await tx.delete('server_completed', where: 'dataset_key=?', whereArgs: [dataset]);
  }
}

/// Confirmed work is applied; prepared work stays pending.
Future<bool> applyPendingDeletion({CommunityStore? store}) async {
  final s = store ?? await CommunityStore.open();
  return _deletionWrite(s, applyPendingDeletionIn);
}

/// 화면용: null / 'unconfirmed'(중앙 결과 불명 — 다시 요청 필요) / 'cleanup_pending'.
Future<String?> deletionState({CommunityStore? store}) async {
  try {
    final s = store ?? await CommunityStore.open();
    final rows = await s.db.rawQuery(
      'SELECT value FROM meta WHERE key LIKE ?',
      ['$deletionKeyPrefix%'],
    );
    if (rows.isEmpty) return null;
    return rows.any((r) => _stateOf(r['value']) != 'confirmed')
        ? 'unconfirmed'
        : 'cleanup_pending';
  } catch (_) {
    return 'cleanup_pending';
  }
}

/// 중앙 삭제 성공 뒤(구 호출 호환): 표시가 없으면 만들고 확정·적용한다.
Future<void> onContributionsDeleted({
  required DateTime deletedAt,
  CommunityStore? store,
  String? deletionId,
}) async {
  final s = store ?? await CommunityStore.open();
  if (deletionId == null) await beginDeletion(store: s);
  await confirmDeletion(store: s);
}

/// 표시가 남아 있으면 true(업로드·reshare 금지). confirmed 는 적용을 시도하고 prepared 는 그대로 둔다.
Future<bool> deletionCleanupPending({CommunityStore? store}) async {
  try {
    return !(await applyPendingDeletion(store: store));
  } catch (_) {
    return true;
  }
}
