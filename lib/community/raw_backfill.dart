import '../services/app_platform_capabilities.dart' show isIosApp;
import '../services/official_ios_failure.dart';
import 'dart:convert';
import 'dart:collection';
import 'dart:math';

import 'backfill_errors.dart';
import 'backfill_failure.dart';

class BackfillPaused implements Exception {
  BackfillPaused(
    this.reason, {
    this.retrySeconds = 300,
    this.notice,
    this.officialFailureKind,
  });
  final String reason;
  final int retrySeconds;

  /// 아이폰의 공식 연결 실패가 정해 준 안내. 이 기기의 진행 상태(marker)에만 남고 서버 보고에는
  /// 싣지 않는다(서버가 아는 `reason` 코드는 그대로).
  final String? notice;
  final String? officialFailureKind;
}

class BackfillCancelled implements Exception {}

class BackfillBlocked implements Exception {
  BackfillBlocked(this.reason);
  final String reason;
}

abstract class RawBackfillBackend {
  Future<Map<String, dynamic>?> scope();
  Future<bool> current(Map<String, dynamic> scope);
  Future<bool> optimizationReady();
  Future<Map<String, dynamic>> inventory();
  Future<List<String>> localIds();
  Future<List<String>> eligibleIds();
  Future<Map<String, dynamic>> prepare(String id);
  Future<String?> enqueue(String id, String run);
  Future<String> receipt(String id, String event);
  Future<void> wakeUpload();
}

/// 업로드 단계의 영수증 조회를 한 번에 묶을 수 있는 backend(선택). 없으면 항목마다 [RawBackfillBackend.receipt].
abstract class BatchedReceipts {
  Future<void> prefetchReceipts(Iterable<String> events);
}

abstract class BackfillFailureDetails {
  Future<BackfillFailure?> receiptFailure(String event);
}

abstract class BackfillItems {
  Future<void> reset(String run, Map<String, Map<String, dynamic>> items);
  Future<void> loadLegacy(String run, Map<String, dynamic> items);

  /// '다시 시도' 버튼: 시각과 관계없이 모든 보류를 pending·attempts 0·hold_count 0·stale false 로.
  Future<void> retry(String run);

  /// 자동 재시도: `next_attempt_at <= now` 인 보류를 pending·attempts 2 로(한 번 더 실패하면 다시 보류).
  /// 아직 때가 아닌 보류는 30일 표시(stale)만 갱신한다. 되돌린 수를 돌려준다.
  Future<int> releaseDueHolds(String run, int now);
  Future<List<(int, String, Map<String, dynamic>)>> page(
    String run,
    int cursor,
    int limit,
  );
  Future<List<(String, Map<String, dynamic>)>> queued(String run, int limit);
  Future<void> put(String run, String id, Map<String, dynamic> item);

  /// 한 슬라이스의 변경분을 한 트랜잭션에 쓴다. 대용량 DB 백필에서 항목마다
  /// `put`을 순차 호출하면 FFI·저널 비용이 건수에 비례해 커지므로(20k건 ≈ 60초),
  /// 슬라이스 경계에서 이 bulk 쓰기를 쓴다. 빈 map이면 아무 일도 하지 않는다.
  Future<void> putAll(String run, Map<String, Map<String, dynamic>> items);
  Future<int> size(String run);
  Future<Map<String, int>> summary(String run);
  Future<Map<String, int>> failureCounts(String run);
}

/// hold 를 대기(자동 재시도 가능)와 실제 실패로 가르는 단일 표(D616·D611·D613).
///
/// `wait_state` 는 보지 않는다 — 서버가 거절한 항목도 `wait_state: local_repair` 를 달기
/// 때문이다(`raw_backfill.dart` 의 `result == 'blocked'` 분기). 실패 신호를 먼저 배제하고
/// (fail-closed), 대기 코드일 때만 대기로 본다.
bool isWaitingBackfillHold(Map<String, dynamic> item) {
  final failure = item['failure'];
  if (failure is Map) {
    if (failure['source'] == 'server') return false;
    if (failure['stage'] == 'upload') return false;
  }
  // 아이폰 항목 실패는 대기 코드(raw_unavailable)를 달아도 실제 실패다.
  if (item['official_failure_kind'] != null) return false;
  final code = failure is Map ? failure['code'] : item['error'];
  return isWaitingBackfillHoldCode(code is String ? code : null);
}

/// 대기로 볼 수 있는 코드만. 모르는 코드·null·고정 예외는 실패로 본다(fail-closed).
bool isWaitingBackfillHoldCode(String? code) {
  if (code == null) return false;
  if (const {
    'no_prior_observation',
    'grant_changed',
    'origin_unavailable',
    'raw_unavailable',
    'upload_retry',
  }.contains(code)) {
    return true;
  }
  return (code != 'raw_required' && code.startsWith('raw_')) ||
      code.startsWith('transient_');
}

Map<String, dynamic> _copy(Map value) =>
    (jsonDecode(jsonEncode(value)) as Map).cast<String, dynamic>();

class MemoryBackfillItems implements BackfillItems {
  Map<String, Map<String, dynamic>> items = {};
  @override
  Future<void> reset(
    String run,
    Map<String, Map<String, dynamic>> items,
  ) async {
    this.items = items;
  }

  @override
  Future<void> loadLegacy(String run, Map<String, dynamic> items) async {
    this.items = {for (final e in items.entries) e.key: _copy(e.value as Map)};
  }

  @override
  Future<void> retry(String run) async {
    for (final item in items.values) {
      if (item['state'] == 'hold') resetHold(item);
    }
  }

  @override
  Future<int> releaseDueHolds(String run, int now) async {
    var released = 0;
    for (final item in items.values) {
      if (item['state'] != 'hold') continue;
      if (releaseHold(item, now)) released++;
    }
    return released;
  }

  @override
  Future<List<(int, String, Map<String, dynamic>)>> page(
    String run,
    int cursor,
    int limit,
  ) async {
    final rows = items.entries.toList();
    return [
      for (var p = cursor; p < rows.length && p < cursor + limit; p++)
        (p, rows[p].key, _copy(rows[p].value)),
    ];
  }

  @override
  Future<List<(String, Map<String, dynamic>)>> queued(
    String run,
    int limit,
  ) async => items.entries
      .where((e) => e.value['state'] == 'queued')
      .take(limit)
      .map((e) => (e.key, _copy(e.value)))
      .toList();
  @override
  Future<void> put(String run, String id, Map<String, dynamic> item) async {
    items[id] = _copy(item);
  }

  @override
  Future<void> putAll(
    String run,
    Map<String, Map<String, dynamic>> items,
  ) async {
    for (final e in items.entries) {
      this.items[e.key] = _copy(e.value);
    }
  }

  @override
  Future<int> size(String run) async => items.length;
  @override
  Future<Map<String, int>> summary(String run) async =>
      summarizeBackfill(items.values);
  @override
  Future<Map<String, int>> failureCounts(String run) async =>
      countBackfillFailures(items.values);

  Future<int?> nextWaitingHoldAt(String run) async {
    int? earliest;
    for (final item in items.values) {
      if (item['state'] != 'hold') continue;
      if (!isWaitingBackfillHold(item)) continue;
      final at = (item['next_attempt_at'] as num?)?.toInt();
      if (at == null || at <= 0) continue;
      if (earliest == null || at < earliest) earliest = at;
    }
    return earliest;
  }

  Map<String, dynamic> get holds => {
    for (final e in items.entries)
      if (e.value['state'] == 'hold')
        e.key: {
          'reason': e.value['error'] ?? 'upload_rejected',
          'attempts': e.value['attempts'],
        },
  };
}

Map<String, int> countBackfillFailures(Iterable<Map<String, dynamic>> items) {
  final counts = <String, int>{};
  for (final item in items) {
    if (item['state'] == 'stored' || item['state'] == 'not_eligible') continue;
    final failure = item['failure'];
    final code = failure is Map ? failure['code'] : item['error'];
    if (code is String && RegExp(r'^[A-Za-z0-9_.:-]{1,80}$').hasMatch(code)) {
      counts.update(code, (n) => n + 1, ifAbsent: () => 1);
    }
  }
  return counts;
}

/// 화면 분류용 집계 키. 서버 진행 보고·저장 marker 의 `stats` 키 집합 계약을
/// 지키기 위해 iteration(`entries`·`keys`)에서는 숨기고, `summary['waiting_holds']`
/// 처럼 직접 읽을 때만 값을 돌려준다.
const backfillScreenOnlyStats = {'waiting_holds', 'failed_holds'};

class BackfillSummary extends MapBase<String, int> {
  BackfillSummary(this._values);
  final Map<String, int> _values;

  @override
  int? operator [](Object? key) => _values[key];

  @override
  void operator []=(String key, int value) => _values[key] = value;

  @override
  void clear() => _values.clear();

  @override
  Iterable<String> get keys =>
      _values.keys.where((k) => !backfillScreenOnlyStats.contains(k));

  @override
  int? remove(Object? key) => _values.remove(key);
}

Map<String, int> summarizeBackfill(Iterable<Map<String, dynamic>> items) {
  final s = <String, int>{
    for (final k in [
      'total',
      'raw_unavailable',
      'available',
      'sent',
      'filled',
      'unfilled',
      'missing_reports',
      'holds',
      'waiting_holds',
      'failed_holds',
      'unfinished',
      'pending',
      'queued',
    ])
      k: 0,
  };
  for (final i in items) {
    final eligible = i['eligible'] == true && i['state'] != 'not_eligible';
    if (eligible) {
      s['total'] = s['total']! + 1;
    }
    if (eligible &&
        (i['state'] == 'raw_unavailable' || i['raw_unavailable'] == true)) {
      s['raw_unavailable'] = s['raw_unavailable']! + 1;
    }
    if (eligible && i['state'] == 'stored') {
      s['sent'] = s['sent']! + 1;
    }
    for (final key in ['filled', 'unfilled']) {
      s[key] = s[key]! + (i[key] as num? ?? 0).toInt();
    }
    if (i['was_missing'] == true) {
      s['missing_reports'] = s['missing_reports']! + 1;
    }
    if (i['state'] == 'hold') {
      s['holds'] = s['holds']! + 1;
      if (isWaitingBackfillHold(i)) {
        s['waiting_holds'] = s['waiting_holds']! + 1;
      } else {
        s['failed_holds'] = s['failed_holds']! + 1;
      }
    }
    if (i['state'] == 'pending') s['pending'] = s['pending']! + 1;
    if (i['state'] == 'queued') s['queued'] = s['queued']! + 1;
    if (!['stored', 'not_eligible'].contains(i['state'])) {
      s['unfinished'] = s['unfinished']! + 1;
    }
  }
  s['available'] = s['total']! - s['raw_unavailable']!;
  return BackfillSummary(s);
}

/// 고정적 오류 3회(또는 업로드 확인 3회 retry) → 보류. 보류 횟수에 따라 다음 자동 재시도 시각을 둔다(CLIENT-RULES 1절).
void holdItem(Map<String, dynamic> item, int now) {
  final count = ((item['hold_count'] as num?)?.toInt() ?? 0) + 1;
  final first = (item['first_held_at'] as num?)?.toInt() ?? now;
  item.addAll({
    'state': 'hold',
    'hold_count': count,
    'next_attempt_at': now + holdBackoffSeconds(count),
    'first_held_at': first,
    'stale': now - first > holdStaleSeconds,
  });
}

/// '다시 시도' 버튼과 2-3 초기화의 되돌림: 처음부터 다시(보류 이력도 지운다).
void resetHold(Map<String, dynamic> item) {
  item.addAll({
    'state': 'pending',
    'attempts': 0,
    'event_id': null,
    'hold_count': 0,
    'stale': false,
  });
  item.remove('next_attempt_at');
  item.remove('first_held_at');
  item.remove(transientAttemptsKey);
}

/// 신고 하나의 연속 일시적 오류 횟수(D1). 성공·보류 때 0(키를 지운다).
const transientAttemptsKey = 'transient_attempts';

/// 같은 신고가 연속 이만큼 일시적 오류를 내면 그 신고만 보류하고 커서를 넘긴다(D1).
const transientHoldThreshold = 5;

/// 신고 탓이 아닌 일시적 사유 — 신고별 횟수에 넣지 않는다(D1).
const notReportTransientReasons = {
  'sync_busy',
  'db_locked',
  'maintenance',
  'official_login_required',
  'official_login_retry',
};

/// 그 신고가 서버에 저장됐다(stored): 보류 이력(hold_count·first_held_at 등)을 이때만 지운다(D2).
void clearHoldHistory(Map<String, dynamic> item) {
  for (final k in [
    'hold_count',
    'first_held_at',
    'next_attempt_at',
    'stale',
    transientAttemptsKey,
  ]) {
    item.remove(k);
  }
}

/// 때가 된 보류를 pending·attempts 2 로. 때가 아니면 30일 표시만 갱신한다. 되돌렸으면 true.
/// `next_attempt_at` 이 없는 예전 보류는 바로 되돌린다.
bool releaseHold(Map<String, dynamic> item, int now) {
  final first = (item['first_held_at'] as num?)?.toInt();
  if (first != null) item['stale'] = now - first > holdStaleSeconds;
  final due = (item['next_attempt_at'] as num?)?.toInt() ?? 0;
  if (due > now) return false;
  item.addAll({'state': 'pending', 'attempts': 2, 'event_id': null});
  return true;
}

/// The same bounded phases, completion and retry rules as PC RawBackfill.
///
/// Error rules (CLIENT-RULES 1, 2026-10-22): a transient error (network, timeout, official 5xx/429, no
/// `result`, another job's lock, a locked local DB, community maintenance) pauses the run with a growing
/// interval (60 → 300 → 900 → 3600 s) and never counts against the report. A fixed error counts; three of
/// them hold the report, and a hold retries by itself (15 min → 1 h → 6 h → 24 h).
class RawBackfill {
  RawBackfill({
    required this.load,
    required this.save,
    required this.backend,
    this.items,
    this.shouldYield,
    this.maintenance,
    DateTime Function()? now,
  }) : now = now ?? DateTime.now;
  final Future<Map<String, dynamic>?> Function() load;
  final Future<void> Function(Map<String, dynamic>, Map<String, dynamic>) save;
  final RawBackfillBackend backend;
  final BackfillItems? items;
  final bool Function()? shouldYield;

  /// Upload pause (server maintenance, CLIENT-RULES 5). null = not paused; otherwise `{'wake_at': epoch
  /// seconds or null}` — the run waits as `paused`/`maintenance` and does no work at all.
  final Future<Map<String, Object?>?> Function()? maintenance;
  final DateTime Function() now;
  double get seconds => now().millisecondsSinceEpoch / 1000;
  int get _whole => seconds.floor();
  Future<Map<String, dynamic>?> run({
    int budget = 1000,
    bool retryHolds = false,
  }) async {
    final b = backend, scope = await backend.scope();
    if (scope == null || !await b.current(scope)) {
      return null;
    }
    var m = await load();
    final repo = items ?? MemoryBackfillItems();
    if (m == null ||
        const [
          'local_dataset_id',
          'contributor_fingerprint',
          'dataset_key',
          'campaign_generation',
        ].any((k) => m![k] != scope[k])) {
      m = <String, dynamic>{
        'contract': 'v2',
        ...scope,
        'run_id':
            '${now().microsecondsSinceEpoch}-${Random.secure().nextInt(0x100000000)}',
        'run_started_at': _whole,
        'state': 'waiting_optimize',
        'phase': 'listing',
        'listing_complete': false,
        'cursor': 0,
        'stats': <String, dynamic>{},
        'holds': <String, dynamic>{},
        'failures': 0,
        'transient_failures': 0,
        'next_attempt_at': 0,
      };
      await repo.reset(m['run_id'] as String, {});
    } else if (m['items'] is Map) {
      await repo.loadLegacy(
        m['run_id'] as String,
        (m['items'] as Map).cast<String, dynamic>(),
      );
      m['listing_complete'] = m['listing_complete'] ?? m['phase'] != 'listing';
    }
    final marker = m, run = marker['run_id'] as String;
    marker.addAll(scope);
    if (retryHolds) {
      await repo.retry(run);
      marker.addAll({
        'failures': 0,
        'transient_failures': 0,
        'next_attempt_at': 0,
      });
      if (marker['phase'] != 'listing' && marker['listing_complete'] == true) {
        marker.addAll({'phase': 'filling', 'cursor': 0});
      }
    }
    Future<void> publish() async {
      if (!await b.current(scope)) {
        throw BackfillCancelled();
      }
      final stats = await repo.summary(run);
      marker['failure_counts'] = await repo.failureCounts(run);
      marker['stats'] = {
        for (final e in stats.entries)
          if (e.key != 'unfinished') e.key: e.value,
      };
      if (repo is MemoryBackfillItems) {
        marker['holds'] = repo.holds;
        marker['items'] = _copy(repo.items);
      } else {
        marker['holds'] = stats['holds'];
        marker.remove('items');
      }
      marker['updated_at'] = _whole;
      await save(_copy(marker), scope);
    }

    if (marker['state'] == 'done' && !retryHolds) {
      return marker;
    }
    var uploadWorkChanged = false;
    try {
      final pause = await maintenance?.call();
      if (pause != null) {
        final wake = (pause['wake_at'] as num?)?.toInt() ?? 0;
        if (marker['state'] != 'paused' ||
            marker['reason'] != 'maintenance' ||
            marker['next_attempt_at'] != wake) {
          marker.addAll({
            'state': 'paused',
            'reason': 'maintenance',
            // No resume time: no timer — the next status that says "resumed" wakes the run.
            'next_attempt_at': wake,
          });
          await publish();
        }
        return marker;
      }
      if (marker['reason'] == 'maintenance') {
        // Resumed (possibly earlier than announced): the maintenance time no longer applies.
        marker['next_attempt_at'] = 0;
      }
      if (seconds < (marker['next_attempt_at'] as num? ?? 0)) {
        return marker;
      }
      marker.remove('reason');
      marker['next_attempt_at'] = 0;
      if (!await b.optimizationReady()) {
        marker['state'] = 'waiting_optimize';
        await publish();
        return marker;
      }
      if (marker['phase'] == 'listing' || marker['listing_complete'] != true) {
        marker.addAll({'phase': 'listing', 'state': 'listing'});
        await publish();
        final inventory = await b.inventory();
        if (inventory['list_ok'] != true) {
          throw BackfillPaused('list_incomplete');
        }
        final existing = (await b.localIds()).toSet(),
            eligible = (await b.eligibleIds()).toSet();
        final missing = (inventory['ids'] as List)
            .cast<String>()
            .toSet()
            .difference(existing);
        final remoteEligible = (inventory['eligible_ids'] as List? ?? [])
            .cast<String>()
            .toSet();
        final unresolved = (inventory['unresolved_ids'] as List? ?? [])
            .cast<String>()
            .toSet();
        final ids =
            eligible
                .union(remoteEligible)
                .union(missing)
                .union(unresolved)
                .toList()
              ..sort();
        await repo.reset(run, {
          for (final id in ids)
            id: <String, dynamic>{
              'state': 'pending',
              'attempts': 0,
              'eligible': eligible.contains(id) || remoteEligible.contains(id),
              'was_missing': missing.contains(id),
            },
        });
        marker.addAll({
          'phase': 'filling',
          'state': 'filling',
          'cursor': 0,
          'listing_complete': true,
        });
        await publish();
      } else if (await repo.releaseDueHolds(run, _whole) > 0) {
        // Holds whose time has come go back to work at the start of this slice.
        marker.addAll({'phase': 'filling', 'cursor': 0});
      }
      if (marker['phase'] == 'filling') {
        marker['state'] = 'filling';
        // 슬라이스의 변경분은 모아 한 트랜잭션에 쓴다(개별 put 순차 실행은 대용량 DB에서
        // 건수 비례로 느려진다). publish가 커밋점이므로 실패 시 슬라이스를 다시 돌린다(멱등).
        // break·throw·예기치 않은 탈출에서도 finally가 flush를 보장한다.
        final dirty = <String, Map<String, dynamic>>{};
        Future<void> flushFilling() async {
          if (dirty.isEmpty) return;
          await repo.putAll(run, Map.of(dirty));
          dirty.clear();
        }

        try {
          for (final (index, id, item) in await repo.page(
            run,
            (marker['cursor'] as num).toInt(),
            budget,
          )) {
            if (shouldYield?.call() == true) {
              break;
            }
            if ([
              'stored',
              'raw_unavailable',
              'not_eligible',
              'hold',
              'queued',
            ].contains(item['state'])) {
              marker['cursor'] = index + 1;
              continue;
            }
            if (!await b.current(scope)) {
              throw BackfillCancelled();
            }
            try {
              item.addAll(await b.prepare(id));
              if (!await b.current(scope)) {
                throw BackfillCancelled();
              }
              if (item['raw_unavailable'] == true) {
                item.addAll({
                  'raw_state': item['raw_state'] ?? 'unavailable',
                  'wait_state': 'local_repair',
                  'error': 'raw_unavailable',
                  'failure': const BackfillFailure(
                    stage: BackfillFailureStage.raw,
                    code: 'raw_unavailable',
                    source: BackfillFailureSource.official,
                    retryable: true,
                  ).toJson(),
                });
                holdItem(item, _whole);
              } else {
                // D528: 지도 공개 적격 여부는 백필 차단 사유가 아니다. 원문이 준비된
                // 전 상태 신고를 원문 전송 큐에 넣는다(전송 적격은 서버가 판정).
                item['eligible'] = true;
                item['raw_state'] = 'ready';
                item['event_id'] = await b.enqueue(id, run);
                if (item['event_id'] == null) {
                  throw StateError('raw_event_not_created');
                }
                item['state'] = 'queued';
                uploadWorkChanged = true;
              }
              // 진행했다: run 의 연속 횟수와 이 신고의 연속 일시적 횟수를 0 으로(보류 이력은 stored 때만 지운다, D2).
              item.remove(transientAttemptsKey);
              marker['failures'] = 0;
              marker['transient_failures'] = 0;
              marker['cursor'] = index + 1;
            } on BackfillBlocked catch (e) {
              if (const [
                'deleted',
                'deleted_by_user',
                'not_eligible',
              ].contains(e.reason)) {
                item.addAll({
                  'state': 'not_eligible',
                  'eligible': false,
                  'error': e.reason,
                  'exclusion_state': e.reason == 'not_eligible'
                      ? 'policy'
                      : 'user_deleted',
                });
              } else {
                item.addAll({'error': e.reason, 'wait_state': 'local_repair'});
                holdItem(item, _whole);
              }
              marker['cursor'] = index + 1;
            } on BackfillPaused {
              marker['cursor'] = index;
              rethrow;
            } on BackfillCancelled {
              rethrow;
            } catch (e) {
              if (isOfficialIosItemFailure(e)) {
                // 이 기기의 진행 카드가 원인을 표시한다. 서버 report whitelist는 그대로다.
                marker['notice'] = officialFailureMessage(e, fallback: '');
                marker['official_failure_kind'] = officialIosFailureKind(e);
                item.addAll({
                  'error': 'raw_unavailable',
                  'official_failure_kind': officialIosFailureKind(e),
                  'notice': officialFailureMessage(e, fallback: ''),
                });
                holdItem(item, _whole);
                marker['cursor'] = index + 1;
                dirty[id] = item;
                continue;
              }
              if (stopsOfficialIosRun(e)) {
                // 아이폰의 공식 연결 실패: 이 신고의 시도 횟수·보류에 넣지 않고 그 자리에서 쉰다(커서 그대로).
                marker['cursor'] = index;
                throw BackfillPaused(
                  'network',
                  notice: officialFailureMessage(e, fallback: ''),
                  officialFailureKind: officialIosFailureKind(e),
                );
              }
              final transient = transientBackfillReason(e);
              if (transient != null) {
                if (notReportTransientReasons.contains(transient)) {
                  // 신고 탓이 아님(다른 작업의 잠금·DB 잠김·점검·로그인): 신고별 횟수에 넣지 않는다.
                  marker['cursor'] = index;
                  throw BackfillPaused(transient);
                }
                // D1: 같은 신고가 연속 5번 일시적 오류면 그 신고만 고정적 오류처럼 보류하고 커서를 넘긴다
                // (한 신고가 run 전체를 막지 않게). 그 전에는 attempts 를 올리지 않고 커서도 그대로, run 은 쉰다.
                final count =
                    ((item[transientAttemptsKey] as num?)?.toInt() ?? 0) + 1;
                if (count >= transientHoldThreshold) {
                  item.remove(transientAttemptsKey);
                  item['error'] = 'transient_$transient';
                  holdItem(item, _whole);
                  marker['cursor'] = index + 1;
                  dirty[id] = item;
                  continue;
                }
                item[transientAttemptsKey] = count;
                dirty[id] = item;
                marker['cursor'] = index;
                throw BackfillPaused(transient);
              }
              item['attempts'] = (item['attempts'] as int) + 1;
              marker['failures'] = (marker['failures'] as int) + 1;
              item['error'] = e.runtimeType.toString();
              if (item['attempts'] >= 3) {
                item.remove(transientAttemptsKey);
                holdItem(item, _whole);
                marker['cursor'] = index + 1;
              } else {
                marker['cursor'] = index;
              }
              dirty[id] = item;
              if (marker['failures'] >= 5) {
                throw BackfillPaused('consecutive_failures');
              }
              if (item['attempts'] < 3) {
                break;
              }
            }
            dirty[id] = item;
          }
        } finally {
          await flushFilling();
        }
        if (marker['cursor'] >= await repo.size(run)) {
          marker.addAll({'phase': 'uploading', 'state': 'uploading'});
        }
      }
      if (marker['phase'] == 'uploading') {
        final queued = await repo.queued(run, budget);
        if (b is BatchedReceipts) {
          await (b as BatchedReceipts).prefetchReceipts([
            for (final (_, item) in queued)
              if (item['event_id'] is String) item['event_id'] as String,
          ]);
        }
        final dirtyUploading = <String, Map<String, dynamic>>{};
        Future<void> flushUploading() async {
          if (dirtyUploading.isEmpty) return;
          await repo.putAll(run, Map.of(dirtyUploading));
          dirtyUploading.clear();
        }

        try {
          for (final (id, item) in queued) {
            if (shouldYield?.call() == true) {
              break;
            }
            final result = await b.receipt(id, item['event_id'] as String);
            if (result == 'stored') {
              item['state'] = 'stored';
              item['server_state'] = 'received';
              item['wait_state'] = null;
              item.remove('failure');
              item.remove('error');
              clearHoldHistory(item);
            } else if (result == 'blocked') {
              final failure = b is BackfillFailureDetails
                  ? await (b as BackfillFailureDetails).receiptFailure(
                      item['event_id'] as String,
                    )
                  : null;
              item.addAll({
                'error': failure?.code ?? 'upload_rejected',
                'wait_state': 'local_repair',
                'failure':
                    (failure ??
                            const BackfillFailure(
                              stage: BackfillFailureStage.upload,
                              code: 'upload_rejected',
                              source: BackfillFailureSource.local,
                              retryable: true,
                            ))
                        .toJson(),
              });
              holdItem(item, _whole);
            } else if (result == 'rebind') {
              item.addAll({'state': 'pending', 'attempts': 0});
              marker.addAll({'phase': 'filling', 'cursor': 0});
              uploadWorkChanged = true;
            } else if (result == 'retry') {
              item['attempts'] = (item['attempts'] as int) + 1;
              if (item['attempts'] >= 3) {
                // Three upload retries are a hold (automatic retry), not a permanent exclusion.
                item['error'] = 'upload_retry';
                holdItem(item, _whole);
              } else {
                item['state'] = 'pending';
                marker.addAll({'phase': 'filling', 'cursor': 0});
                uploadWorkChanged = true;
              }
            } else {
              // 영수증이 그대로(pending 등)면 바뀐 게 없어 쓸 것도 없다.
              continue;
            }
            dirtyUploading[id] = item;
          }
        } finally {
          await flushUploading();
        }
        final stats = await repo.summary(run),
            complete =
                marker['listing_complete'] == true && stats['unfinished'] == 0;
        if (!complete &&
            marker['listing_complete'] == true &&
            (stats['pending'] ?? 0) > 0) {
          // Pending reports (rebind, retry, a hold released, the one-time unstick) are only picked up by
          // the filling phase — never leave them behind an "uploading" run.
          marker.addAll({'phase': 'filling', 'cursor': 0});
        }
        marker['state'] = complete
            ? 'done'
            : marker['phase'] == 'filling'
            ? 'filling'
            : stats['holds']! > 0
            ? 'holds'
            : marker['phase'];
      }
      await publish();
      // Pending receipts are checked by the existing scheduled runs.
      if (uploadWorkChanged) await b.wakeUpload();
      return marker;
    } on BackfillPaused catch (e) {
      int retry;
      if (officialLoginReasons.contains(e.reason)) {
        retry = e.retrySeconds;
      } else {
        final count =
            ((marker['transient_failures'] as num?)?.toInt() ?? 0) + 1;
        marker['transient_failures'] = count;
        retry = transientBackoffSeconds(count);
      }
      marker.addAll({
        'state': 'paused',
        'reason': e.reason,
        'next_attempt_at': seconds + retry,
      });
      if (e.notice != null) {
        marker['notice'] = e.notice;
        if (isIosApp) {
          marker['official_failure_kind'] = e.officialFailureKind;
        }
      } else {
        marker.remove('notice');
        if (isIosApp) {
          marker.remove('official_failure_kind');
        }
      }
      await publish();
      if (uploadWorkChanged) await b.wakeUpload();
      return marker;
    } on BackfillCancelled {
      return null;
    }
  }
}
