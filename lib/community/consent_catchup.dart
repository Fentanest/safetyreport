import 'dart:async';
import 'dart:convert';
import 'capture/raw_ingest.dart';
import 'capture/raw_capture_source.dart';
import 'package:sqflite/sqflite.dart';
import 'community_store.dart';
import 'raw_backfill_runtime.dart' show RawBackfillRuntime;
import 'capture/community_capture.dart' show sourceReportKeyPrefix;
import 'catchup/campaign_board_builder.dart';
import 'catchup/catchup_model.dart';
import 'catchup/catchup_v3.dart';
import 'catchup/auth_fence_port.dart';
import 'auth/auth_commit_fence.dart' as core;
import 'auth/product_auth_fence.dart';

export 'catchup/catchup_model.dart'
    show CatchupProtocol, CatchupOutcome, CatchupResult, CatchupDirective;

/// One durable full-collection job per confirmed account/grant/dataset. Retries
/// use the same key and dataset: cancellation/crash never marks it completed.
class ConsentCatchup {
  ConsentCatchup(
    this.store, {
    AuthFencePort? authority,
    AuthSessionReader? reader,
  }) : _authority = authority,
       _reader = reader;
  final CommunityStore store;
  final AuthFencePort? _authority;
  final AuthSessionReader? _reader;

  /// M1b/M1f가 채우는 주입점. 기본값은 **기존 동작 보존**이다: protocol은 v2
  /// (Legacy, 동결된 [run]), directive는 없음. M2는 이 값을 정하지 않는다.
  static Future<CatchupProtocol> Function(CommunityStore store)?
  protocolResolver;
  static Future<CatchupDirective?> Function(CommunityStore store)?
  directiveProvider;

  /// 공통 인증 세대 fence(sol-m3a `feat/2.7.0-authfence`)와 세션 reader 주입점.
  /// 미주입이면 v3 branch는 쓰기 전에 `auth_fence_unavailable`로 대기한다.
  static AuthFenceFactory? authFenceFactory;
  static Future<T> Function<T>(
    CommunityStore store,
    Future<T> Function(core.AuthExecutionContext) body,
  )?
  standaloneAuthEntry;
  static AuthSessionReader? authSessionReader;
  static CatchupTuning tuning = const CatchupTuning();

  CatchupEngine engine({DateTime Function()? clock}) => CatchupEngine(
    store: store,
    fence: _authority ?? LazyProductAuthFence(store, () => authFenceFactory),
    sessionReader:
        _reader ?? authSessionReader ?? const UnavailableAuthSessionReader(),
    tuning: tuning,
    clock: clock,
  );

  /// lane 호출 직전 board 공급자 (M1f가 사용). 동결된 attempt는 동결 판을 돌려준다.
  CampaignBoardBuilder boardBuilder() => engine().board;

  /// 호출처 진입점. protocol이 v3면 campaign branch만 실행하고(v2 호출 0),
  /// v2(기본)면 동결된 기존 [run]으로 간다. 반환값은 [run]과 같은 의미(완료 여부).
  Future<bool> dispatch({
    required Future<bool> Function() verify,
    required Future<bool> Function() manifest,
    required Future<bool> Function() collectAll,
  }) async {
    final protocol = protocolResolver == null
        ? CatchupProtocol.v2
        : await protocolResolver!(store);
    if (protocol == CatchupProtocol.v2) {
      return run(verify: verify, manifest: manifest, collectAll: collectAll);
    }
    final result = await runCampaign(protocol: protocol, verify: verify);
    return result.outcome == CatchupOutcome.done;
  }

  /// v3 campaign branch. v2 handoff·collectAll·reshare·outbox를 호출하지 않는다.
  Future<CatchupResult> runCampaign({
    required CatchupProtocol protocol,
    required Future<bool> Function() verify,
    CatchupDirective? directive,
  }) async {
    final d =
        directive ??
        (directiveProvider == null ? null : await directiveProvider!(store));
    if (protocol == CatchupProtocol.v2) {
      return CatchupResult(CatchupOutcome.wait, 'legacy_not_here', const []);
    }
    final entry = standaloneAuthEntry;
    if (entry == null || core.AuthExecutionContext.current != null) {
      return CatchupResult(
        CatchupOutcome.wait,
        'auth_fence_unavailable',
        const [],
      );
    }
    final selected = engine();
    final CatchupResult result;
    try {
      result = await entry<CatchupResult>(
        store,
        (execution) => selected.run(
          protocol: protocol,
          directive: d,
          verify: verify,
          execution: execution,
          expectedDbUuid: execution.identity.dbUuid,
          write: <T>(ticket, action) => UnitAuthSession.run(
            authority: selected.fence,
            ticket: ticket,
            execution: execution,
            children: <Future<Object?>>[],
            body: (session) => session.write<T>(action),
          ),
        ),
      );
    } on AuthUnavailable catch (e) {
      return CatchupResult(CatchupOutcome.wait, e.reason, const []);
    } on core.AuthStorageWait {
      return CatchupResult(CatchupOutcome.wait, 'storage', const []);
    } on core.AuthFenceWait catch (e) {
      if (e.code.startsWith('native_')) {
        return CatchupResult(
          CatchupOutcome.wait,
          'write_denied',
          const [],
          detail: e.code,
        );
      }
      rethrow;
    }
    if (result.outcome == CatchupOutcome.legacy) {
      // protocol==v2는 dispatch가 이미 처리한다. 여기 오면 호출자 오류.
      return CatchupResult(
        CatchupOutcome.wait,
        'legacy_not_here',
        result.trace,
      );
    }
    return result;
  }

  static String jobKey(Map<String, Object?> ctx) =>
      'consent_catchup:${ctx['contributor_fingerprint']}:${ctx['consent_grant_id']}:${ctx['dataset_key']}';

  Future<void> schedule(
    Map<String, Object?> ctx, {
    bool lineageChanged = false,
  }) async {
    if (ctx['consent_grant_id'] == null ||
        ctx['dataset_key'] == null ||
        ctx['contributor_fingerprint'] == null) {
      return;
    }
    await store.transaction((tx) async {
      final key = jobKey(ctx);
      if (await store.meta(key, tx) == null) {
        await store.setMeta(
          key,
          jsonEncode({
            'phase': 'pending',
            'scheduled_at': isoUtc(DateTime.now()),
            if (lineageChanged) 'lineage_changed': true,
          }),
          tx,
        );
      }
    });
  }

  /// Refresh manifest once per attempt, never one request per report. New grant
  /// explicitly authorizes retrospective SAME-account observations. Other
  /// accounts and explicit contribution deletions are never silently copied.
  Future<bool> run({
    required Future<bool> Function() verify,
    required Future<bool> Function() manifest,
    required Future<bool> Function() collectAll,
  }) async {
    final ctx = await store.activeContext();
    if (ctx == null) return false;
    final key = jobKey(ctx);
    final raw = await store.meta(key);
    if (raw == null || (jsonDecode(raw) as Map)['phase'] == 'completed') {
      return false;
    }
    final status = await store.meta('ingest_status');
    if (status != null &&
        rawV2Ready((jsonDecode(status) as Map).cast<String, Object?>())) {
      // v2: the dedicated raw_backfill resends every answered report, so this v1 job is handed over
      // (completed) instead of staying scheduled forever.
      // 계보가 바뀐 재동의(철회를 보지 못한 채 새 계보로 동의)는 서버 원본이 이미 지워졌으므로 옛 완료 표시를 지워
      // 새 run 으로 전체를 다시 보낸다(PC 와 같음). 같은 계보의 동의문 갱신은 표시를 유지한다.
      if ((jsonDecode(raw) as Map)['lineage_changed'] == true) {
        await store.db.delete(
          'meta',
          where: "key IN ('raw_backfill','raw_backfill_retry')",
        );
        RawBackfillRuntime.changed.value++;
      }
      await store.setMeta(
        key,
        jsonEncode({
          'phase': 'completed',
          'completed_at': isoUtc(DateTime.now()),
          'handoff': 'raw_backfill',
        }),
      );
      return false;
    }
    final owner = newUuidV4();
    if (!await store.acquireLease(
      'consent-catchup',
      owner,
      const Duration(minutes: 2),
    )) {
      return false;
    }
    final timer = Timer.periodic(const Duration(seconds: 30), (_) {
      unawaited(
        store.renewLease('consent-catchup', owner, const Duration(minutes: 2)),
      );
    });
    try {
      if (!await verify() || !await _same(ctx) || !await manifest()) {
        return false;
      }
      await reshareMissing(ctx);
      if (!await _same(ctx) || !await collectAll() || !await _same(ctx)) {
        return false;
      }
      await store.setMeta(
        key,
        jsonEncode({
          'phase': 'completed',
          'completed_at': isoUtc(DateTime.now()),
        }),
      );
      return true;
    } finally {
      timer.cancel();
      await store.releaseLease('consent-catchup', owner);
    }
  }

  Future<bool> _same(Map<String, Object?> ctx) async {
    final current = await store.activeContext();
    return current != null &&
        [
          'contributor_fingerprint',
          'consent_grant_id',
          'dataset_key',
          'connection_id',
          'writer_epoch',
        ].every((k) => current[k] == ctx[k]);
  }

  Future<int> reshareMissing(Map<String, Object?> ctx) async {
    var made = 0;
    String after = '';
    while (true) {
      if (!await _same(ctx)) return made;
      // Bounded local batches, grouped across restored dataset copies.
      final rows = await store.db.rawQuery(
        '''
SELECT j.* FROM source_journal j JOIN (
 SELECT source_report_id, MAX(rowid) AS last_row FROM source_journal
 WHERE contributor_fingerprint=? AND dataset_key=? AND eligible=1
 AND personal_save_state='saved' AND source_report_id>? GROUP BY source_report_id
 ORDER BY source_report_id LIMIT 200
) r ON j.rowid=r.last_row ORDER BY j.source_report_id
''',
        [ctx['contributor_fingerprint'], ctx['dataset_key'], after],
      );
      if (rows.isEmpty) break;
      for (final row in rows) {
        after = row['source_report_id'] as String;
        if (!const [
          null,
          '',
          'consent_unknown',
          'consent_denied',
          'no_active_context',
        ].contains(row['blocked_reason'])) {
          continue;
        }
        final present = await store.db.rawQuery(
          'SELECT 1 FROM server_completed WHERE dataset_key=? AND key_prefix=? LIMIT 1',
          [ctx['dataset_key'], sourceReportKeyPrefix(after)],
        );
        final sameGrant =
            row['consent_grant_id'] == ctx['consent_grant_id'] &&
            row['connection_id'] == ctx['connection_id'];
        if (sameGrant &&
            row['blocked_reason'] == null &&
            (row['ack_status'] == null || present.isNotEmpty)) {
          continue;
        }
        if (sameGrant && row['ack_status'] != null && present.isEmpty) {
          // Manifest lists public facts, not all durable receipts. Absence is not authorization to bypass server
          // deletion fences with a new event id. Keep evidence for recovery UI.
          await store.setMeta(
            '${jobKey(ctx)}:reconciliation:$after',
            'receipt_not_in_public_manifest',
          );
          continue;
        }
        final status = await store.meta('ingest_status');
        final rawMode =
            status != null &&
            rawV2Ready((jsonDecode(status) as Map).cast<String, Object?>());
        final rawSnapshot = rawMode ? await storedRawSnapshot(after) : null;
        final rawJson = rawSnapshot == null
            ? null
            : jsonEncode(
                rawWithObservation(
                  rawSnapshot,
                  (jsonDecode(row['payload_json'] as String) as Map)
                      .cast<String, Object?>(),
                ),
              );
        final marker = '${jobKey(ctx)}:reshare:$after:${row['payload_sha256']}';
        await store.transaction((tx) async {
          final current = await tx.query(
            'context',
            where: "id=1 AND state='active'",
          );
          if (current.isEmpty ||
              ![
                'contributor_fingerprint',
                'consent_grant_id',
                'dataset_key',
                'connection_id',
                'writer_epoch',
              ].every((k) => current.first[k] == ctx[k])) {
            return;
          }
          if (await store.meta(marker, tx) != null) return;
          final id = newUuidV4();
          final cloned = Map<String, Object?>.from(row)
            ..addAll({
              'event_id': id,
              'event_type': 'reshare',
              'capture_trigger': 'consent_catchup',
              'local_dataset_id': await store.meta('local_dataset_id', tx),
              'source_revision': await store.nextRevision(tx),
              'rebuild_run_id': null,
              for (final k in [
                'connection_id',
                'writer_epoch',
                'consent_grant_id',
              ])
                k: ctx[k],
              for (final k in [
                'ack_status',
                'receipt_id',
                'acked_at',
                'projection_status',
                'blocked_reason',
              ])
                k: null,
            });
          cloned['raw_event_json'] = rawJson;
          if (rawMode && rawJson == null) {
            cloned['blocked_reason'] = 'raw_required';
          }
          await tx.insert('source_journal', cloned);
          await tx.insert('outbox', {
            'event_id': id,
            'state': rawMode && rawJson == null ? 'blocked' : 'pending',
            'last_error_code': rawMode && rawJson == null
                ? 'raw_required'
                : null,
            'attempt_count': 0,
            'enqueued_trigger': 'consent_catchup',
            'enqueued_at': isoUtc(DateTime.now()),
          });
          await tx.insert('report_latest', {
            'local_dataset_id': cloned['local_dataset_id'],
            'source_report_id': after,
            'event_id': id,
            'payload_sha256': cloned['payload_sha256'],
            'eligible': 1,
            'source_generation':
                int.tryParse(
                  await store.meta('source_generation', tx) ?? '0',
                ) ??
                0,
          }, conflictAlgorithm: ConflictAlgorithm.replace);
          await store.setMeta(marker, id, tx);
          made++;
        });
      }
    }
    return made;
  }
}
