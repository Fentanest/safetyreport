import 'dart:convert';
import 'package:sqflite/sqflite.dart';
import '../community_store.dart' show newUuidV4, isoUtc, leaseRowText;
import '../v3/normal_observation.dart';
import '../v3/persistence.dart' show V3WriteExecutor;
import 'share_upload_service.dart';

String shareFullSyncKey(ShareUploadScope scope) =>
    'share_full_sync:v1:${normalObligationScope(scope)}';

/// Only a handle to this persisted attempt, never an auth/SQL capability.
class ShareCollectionAttempt {
  const ShareCollectionAttempt(this.scope, this.token, this.generation);
  final ShareUploadScope scope;
  final String token;
  final int generation;
  String get key => shareFullSyncKey(scope);
}

class ShareJobStale implements Exception {
  const ShareJobStale();
  @override
  String toString() => 'share_collection_attempt_stale';
}

/// Small job metadata in the existing meta/leases tables. Every mutation uses
/// the caller's ORIGINAL common writer; this class grants no authority, enters
/// no native unit, calls no HTTP, and opens no fallback transaction.
class ShareFullSyncJobs {
  ShareFullSyncJobs({
    required this.db,
    required this.write,
    this.verifyRecoveredStart,
    DateTime Function()? now,
  }) : now = now ?? DateTime.now;
  final DatabaseExecutor db;
  final V3WriteExecutor write;
  final Future<bool> Function(ShareUploadScope, DatabaseExecutor)?
      verifyRecoveredStart;
  final DateTime Function() now;
  static const leaseDuration = Duration(minutes: 5);
  static const retryDelay = Duration(seconds: 5);

  Future<Map<String, Object?>?> read(
    ShareUploadScope scope, [
    DatabaseExecutor? executor,
  ]) async {
    final rows = await (executor ?? db).query(
      'meta',
      columns: ['value'],
      where: 'key=?',
      whereArgs: [shareFullSyncKey(scope)],
    );
    if (rows.isEmpty) return null;
    final value = jsonDecode(rows.single['value'] as String);
    if (value is! Map ||
        value['scope'] != normalObligationScope(scope) ||
        value['generation'] is! int ||
        value['collection_complete'] is! bool ||
        value['paused'] is! bool ||
        value['updated_at'] is! String) {
      throw const FormatException('share_job_corrupt');
    }
    return value.cast<String, Object?>();
  }

  Future<void> _put(
    DatabaseExecutor tx,
    ShareUploadScope scope,
    Map<String, Object?> job,
  ) => tx
      .insert('meta', {
        'key': shareFullSyncKey(scope),
        'value': jsonEncode(job),
      }, conflictAlgorithm: ConflictAlgorithm.replace)
      .then((_) {});

  Future<Map<String, Object?>?> request(
    ShareUploadScope scope,
    ShareUploadStartReason reason,
  ) async {
    // Read-first join. A start for the same scope can already have created this
    // job while a sync owns the personal admission (the writer move wakes the
    // recovery path right before this start). Joining it writes nothing, so it
    // must not need a second admission — that admission belongs to the very
    // D206 run this job feeds.
    final existing = await read(scope);
    if (existing != null) {
      if (reason == ShareUploadStartReason.recoverConfirmedStart &&
          await verifyRecoveredStart?.call(scope, db) != true) {
        return null;
      }
      if (existing['collection_complete'] == true ||
          reason != ShareUploadStartReason.resume) {
        return existing;
      }
    }
    return write((tx) async {
      if (reason == ShareUploadStartReason.recoverConfirmedStart &&
          await verifyRecoveredStart?.call(scope, tx) != true) {
        return null;
      }
      final current = await read(scope, tx);
      if (current == null) {
        if (!{
          ShareUploadStartReason.consentGranted,
          ShareUploadStartReason.existingConsentRecoveryConfirmed,
          ShareUploadStartReason.recoverConfirmedStart,
          ShareUploadStartReason.existingConsentAfterUpdate,
        }.contains(reason)) {
          return null;
        }
        final job = <String, Object?>{
          'scope': normalObligationScope(scope),
          'generation': 0,
          'paused': false,
          'collection_complete': false,
          'created_reason': reason.name,
          'phase': 'queued',
          'updated_at': isoUtc(now()),
          'next_retry_ms': now().millisecondsSinceEpoch,
        };
        await _put(tx, scope, job);
        return job;
      }
      if (current['collection_complete'] == true ||
          reason != ShareUploadStartReason.resume) {
        return current;
      }
      final resumed = {
        ...current,
        'paused': false,
        'phase': 'queued',
        'next_retry_ms': now().millisecondsSinceEpoch,
        'updated_at': isoUtc(now()),
      };
      await _put(tx, scope, resumed);
      return resumed;
    });
  }

  Future<ShareCollectionAttempt?> claim(ShareUploadScope scope) =>
      write((tx) async {
        final job = await read(scope, tx);
        final at = now();
        if (job == null ||
            job['paused'] == true ||
            job['collection_complete'] == true ||
            (job['next_retry_ms'] as int? ?? 0) > at.millisecondsSinceEpoch) {
          return null;
        }
        final lease = await tx.query(
          'leases',
          where: 'name=?',
          whereArgs: [shareFullSyncKey(scope)],
        );
        if (lease.isNotEmpty &&
            leaseRowText(lease.single).until.compareTo(isoUtc(at)) > 0) {
          return null;
        }
        final token = newUuidV4(), generation = (job['generation'] as int) + 1;
        final attempt = ShareCollectionAttempt(scope, token, generation);
        await tx.insert('leases', {
          'name': attempt.key,
          'owner': token,
          'until': isoUtc(at.add(leaseDuration)),
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        await _put(tx, scope, {
          ...job,
          'generation': generation,
          'token': token,
          'phase': 'collecting',
          'updated_at': isoUtc(at),
        });
        return attempt;
      });

  Future<Map<String, Object?>> requireInTx(
    DatabaseExecutor tx,
    ShareCollectionAttempt attempt,
  ) async {
    final job = await read(attempt.scope, tx);
    final lease = await tx.query(
      'leases',
      where: 'name=? AND owner=? AND until>?',
      whereArgs: [attempt.key, attempt.token, isoUtc(now())],
    );
    if (job == null ||
        job['token'] != attempt.token ||
        job['generation'] != attempt.generation ||
        job['paused'] == true ||
        lease.isEmpty) {
      throw const ShareJobStale();
    }
    return job;
  }

  Future<bool> isCurrent(ShareCollectionAttempt attempt) async {
    try {
      await requireInTx(db, attempt);
      return true;
    } on ShareJobStale {
      return false;
    }
  }

  Future<void> heartbeat(ShareCollectionAttempt attempt) =>
      write((tx) => heartbeatIn(tx, attempt));

  /// Local progress only, in the collector's original admitted transaction.
  /// It grants no queue/HTTP permission and never enters a new writer.
  Future<void> heartbeatIn(
    Transaction tx,
    ShareCollectionAttempt attempt,
  ) async {
    await requireInTx(tx, attempt);
    final changed = await tx.rawUpdate(
      'UPDATE leases SET until=? WHERE name=? AND owner=? AND until>?',
      [
        isoUtc(now().add(leaseDuration)),
        attempt.key,
        attempt.token,
        isoUtc(now()),
      ],
    );
    if (changed != 1) throw const ShareJobStale();
  }

  /// Called only AFTER actual personal save and exact journal verification.
  /// Can join the collector's supplied common tx; it never starts another tx.
  Future<void> checkedIn(
    Transaction tx,
    ShareCollectionAttempt attempt,
    String sourceId,
  ) async {
    final job = await requireInTx(tx, attempt);
    await heartbeatIn(tx, attempt);
    final rows = await tx.rawQuery(
      'SELECT j.event_id,j.source_revision,j.eligible,j.personal_save_state,j.blocked_reason,$normalObservationColumns FROM source_journal j WHERE $normalJournalScope AND j.source_report_id=? ORDER BY j.source_revision DESC LIMIT 1',
      [...normalJournalArgs(attempt.scope), sourceId],
    );
    if (rows.isEmpty ||
        rows.single['personal_save_state'] != 'saved' ||
        (rows.single['blocked_reason'] != 'raw_required' &&
            (rows.single['raw_sha256'] == null ||
                rows.single['supplement_sha256'] == null))) {
      throw const FormatException('share_checked_observation_missing');
    }
    final row = rows.single;
    await tx.insert('meta', {
      'key': '${attempt.key}:collected:$sourceId',
      'value': jsonEncode({
        'source_id': sourceId,
        'journal_event_id': row['event_id'],
        'journal_revision': row['source_revision'],
        'eligible': row['eligible'] == 1,
        'raw_ready':
            row['raw_sha256'] != null && row['supplement_sha256'] != null,
        'raw_sha256': row['raw_sha256'],
        'supplement_sha256': row['supplement_sha256'],
        'saved_at': isoUtc(now()),
      }),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    await _put(tx, attempt.scope, {...job, 'updated_at': isoUtc(now())});
  }

  /// A busy/retry outcome remains owed, with a durable wake; timeout/lease loss
  /// never implies collection completion. Completion is an explicit outcome.
  Future<void> finish(
    ShareCollectionAttempt attempt, {
    required bool collectionComplete,
    ShareUploadWaitReason? waitReason,
    Duration retryAfter = retryDelay,
  }) => write((tx) async {
    final job = await requireInTx(tx, attempt);
    await _put(tx, attempt.scope, {
      ...job,
      'collection_complete': collectionComplete,
      'phase': collectionComplete ? 'confirming' : 'waiting',
      'wait_reason': waitReason?.name,
      'next_retry_ms': collectionComplete
          ? null
          : now().add(retryAfter).millisecondsSinceEpoch,
      'updated_at': isoUtc(now()),
      'token': null,
    });
    await tx.delete(
      'leases',
      where: 'name=? AND owner=?',
      whereArgs: [attempt.key, attempt.token],
    );
  });
  /// 허용 검사가 남기는 사유. 저장된 작업 행의 키 집합은 복구 읽기(OWNER
  /// intake)가 닫힌 목록으로 검사하므로 출처 표시 키를 더하지 않고, 사유 값으로
  /// 가린다. [ShareUploadWaitReason.causeUnknown]은 수집도 남기므로 아래
  /// [clearGateBlock]이 다음 시도가 이미 올 때만 지운다.
  static const gateReasons = {
    ShareUploadWaitReason.sharingNotSelected,
    ShareUploadWaitReason.connectionRequired,
    ShareUploadWaitReason.authenticationRequired,
    ShareUploadWaitReason.consentRequired,
    ShareUploadWaitReason.scopeChanged,
    ShareUploadWaitReason.causeUnknown,
  };

  /// 공유 허용 검사(동의·연결·선택·범위)가 거절한 이유를 이 작업 행에 남긴다.
  /// 행이 없으면(작업이 아직 만들어지지 않음) 아무것도 만들지 않고 쓰지도 않는다.
  /// 직접 멈춘 작업과 수집이 끝난 작업, 수집 중인 시도는 건드리지 않는다(수집
  /// 중인 시도는 끝에서 [finish]가 남긴다). 다음 시도 시각은 그대로 둔다.
  Future<void> recordGateBlock(
    ShareUploadScope scope,
    ShareUploadWaitReason reason,
  ) async {
    bool needsWrite(Map<String, Object?>? job) =>
        job != null &&
        job['paused'] != true &&
        job['collection_complete'] != true &&
        !(job['wait_reason'] == reason.name && job['phase'] == 'waiting');
    if (!needsWrite(await read(scope))) return;
    await write((tx) async {
      final job = await read(scope, tx);
      if (!needsWrite(job)) return;
      final lease = await tx.query(
        'leases',
        where: 'name=? AND until>?',
        whereArgs: [shareFullSyncKey(scope), isoUtc(now())],
      );
      if (lease.isNotEmpty) return;
      await _put(tx, scope, {
        ...job!,
        'phase': 'waiting',
        'wait_reason': reason.name,
        'updated_at': isoUtc(now()),
      });
    });
  }

  /// 다시 허용되면 허용 검사가 남긴 사유를 지운다. 대기 중인 작업만 대상이고,
  /// 원인 미확정은 다음 시도 시각이 이미 지났을 때만 지운다(그 시도가 곧 다시
  /// 사유를 정한다).
  Future<void> clearGateBlock(ShareUploadScope scope) async {
    bool needsWrite(Map<String, Object?>? job) {
      if (job == null || job['phase'] != 'waiting') return false;
      final reason = job['wait_reason'];
      if (reason is! String) return false;
      if (!gateReasons.any((r) => r.name == reason)) return false;
      if (reason != ShareUploadWaitReason.causeUnknown.name) return true;
      final due = job['next_retry_ms'];
      return due is int && due <= now().millisecondsSinceEpoch;
    }

    if (!needsWrite(await read(scope))) return;
    await write((tx) async {
      final job = await read(scope, tx);
      if (!needsWrite(job)) return;
      await _put(tx, scope, {
        ...job!,
        'phase': 'queued',
        'wait_reason': null,
        'updated_at': isoUtc(now()),
      });
    });
  }

  Future<void> pause(ShareUploadScope scope) => write((tx) async {
    final job = await read(scope, tx);
    if (job == null || job['collection_complete'] == true) return;
    await _put(tx, scope, {
      ...job,
      'paused': true,
      'phase': 'paused',
      'generation': (job['generation'] as int) + 1,
      'token': null,
      'next_retry_ms': null,
      'updated_at': isoUtc(now()),
    });
    await tx.delete(
      'leases',
      where: 'name=?',
      whereArgs: [shareFullSyncKey(scope)],
    );
  });
  Future<DateTime?> nextDue(ShareUploadScope scope) async {
    final job = await read(scope);
    if (job == null ||
        job['paused'] == true ||
        job['collection_complete'] == true) {
      return null;
    }
    final lease = await db.query(
      'leases',
      where: 'name=?',
      whereArgs: [shareFullSyncKey(scope)],
    );
    final due = job['next_retry_ms'] as int?;
    if (lease.isNotEmpty) {
      final until = DateTime.parse(leaseRowText(lease.single).until);
      if (until.isAfter(now())) return until;
    }
    return due == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(due, isUtc: true);
  }
}
