part of 'db_optimize.dart';

/// 한 번 훑기 실행 단위. 준비 단계가 만든 고정 입력과 진행 중 상태를 함께 들고,
/// 단건 시도·회차 루프·종료 판정을 나눠 맡는다.
final class _DbOptimizeRunner {
  _DbOptimizeRunner({
    required this.ids,
    required this.order,
    required this.total,
    required this.cursor,
    required this.holds,
    required this.newlyPending,
    required this.stats,
    required this.runStats,
    required this.attempts,
    required this.round,
    required this.holdsOnly,
    required this.startIdentity,
    required this.sweep,
    required this.sharing,
    required this.fetchFn,
    required this.isSyncing,
    required this.rebuildPending,
    required this.gap,
    required this.wait,
    required this.isStopped,
    required this.doneCount,
    required this.lastCursor,
    required this.hasWork,
  });

  final List<String> ids;
  final Map<String, int> order;
  final int total;
  final String cursor;
  final Set<String> holds;
  final Set<String> newlyPending;
  final Map<String, dynamic> stats;
  final Map<String, dynamic> runStats;
  final Map<String, int> attempts;
  final int round;
  final bool holdsOnly;
  final (String, String) startIdentity;
  final List<String> sweep;
  final LocalCaptureJudge sharing;
  final Future<({Map<String, dynamic> result, Map<String, dynamic> envelope})>
  Function(String id)?
  fetchFn;
  final bool Function()? isSyncing;
  final Future<bool> Function()? rebuildPending;
  final Duration gap;
  final Duration? wait;
  final bool Function()? isStopped;

  int doneCount;
  String lastCursor;
  final bool hasWork;
  final List<String> pendingRetry = [];
  int consecutiveTransient = 0;
  final List<String> streak = [];

  static Future<_DbOptimizeRunner> prepare({
    required LocalCaptureJudge sharing,
    Future<({Map<String, dynamic> result, Map<String, dynamic> envelope})>
    Function(String id)?
    fetchFn,
    bool Function()? isSyncing,
    Future<bool> Function()? rebuildPending,
    required Duration gap,
    Duration? wait,
    bool Function()? isStopped,
  }) async {
    final d = await LocalDbService.db;
    final idRows = await d.query('reports', columns: ['ID'], orderBy: 'ID');
    final ids = [for (final r in idRows) '${r['ID']}'];
    final total = ids.length;
    final meta = await DbOptimize.readMeta() ?? {};
    // target 세대(서버·모바일 접두사 무시)가 다르면 커서·통계·보류를 버리고 처음부터.
    final bool targetChanged = !DbOptimize.sameTarget(
      meta['target'],
      mobileParserVersion,
    );
    final String cursor = targetChanged ? '' : '${meta['cursor'] ?? ''}';
    // 보류 목록(다음 회차에 다시 시도할 신고, 같은 키 `holds`).
    // 고치기 전 모바일이 쓰던 `pending` 키도 읽는다. 복원된 DB 에 없는 ID 는 버린다.
    final holds = <String>{};
    if (!targetChanged) {
      for (final raw in [meta['holds'], meta['pending']]) {
        if (raw is List) {
          for (final e in raw) {
            final id = '$e';
            if (ids.contains(id)) holds.add(id);
          }
        }
      }
    }
    final Map<String, dynamic> stats;
    // round 는 0에서 시작해 보류로 한 바퀴를 끝낼 때마다 +1.
    final int round;
    if (targetChanged) {
      stats = {};
      round = 0;
    } else {
      stats = Map<String, dynamic>.from(meta['stats'] as Map? ?? {});
      final rawRound = meta['round'];
      round = rawRound is int ? rawRound : int.tryParse('$rawRound') ?? 0;
    }
    // 시도 횟수는 회차마다 초기화한다. 커서가 남은 채 중단된 같은 회차를
    // 이어서 할 때만 메타의 시도 횟수를 살린다(보류만 남은 partial 다음 회차는 초기화).
    final attempts = <String, int>{};
    // 보류만 남은 채 끝난 회차 다음에는 보류 목록만 다시 시도한다.
    final bool holdsOnly = !targetChanged && cursor.isEmpty && holds.isNotEmpty;
    if (!targetChanged && cursor.isNotEmpty) {
      final rawAttempts = meta['attempts'];
      if (rawAttempts is Map) {
        for (final entry in rawAttempts.entries) {
          final count = int.tryParse('${entry.value}') ?? 0;
          if (count > 0) attempts['${entry.key}'] = count;
        }
      }
    }
    // 이번 회차에 새로 보류로 넘긴 신고(전역 장애 롤백 때만 뺀다).
    final newlyPending = <String>{};
    stats['reused'] ??= 0;
    stats['refetched'] ??= 0;
    stats['changed'] ??= 0;
    stats['events'] ??= 0;
    stats['forwarded'] ??= 0;
    stats['skipped'] ??= <String, dynamic>{};
    final run = <String, dynamic>{
      'reused': 0,
      'refetched': 0,
      'changed': 0,
      'events': 0,
      'forwarded': 0,
      'skipped': <String, dynamic>{},
    };
    // 시작 때 DB 정체(개인 DB 경로·커뮤니티 데이터셋)를 잡는다.
    final startIdentity = await DbOptimize._captureIdentity();

    final order = {for (var i = 0; i < ids.length; i++) ids[i]: i};
    var startIndex = 0;
    if (cursor.isNotEmpty) {
      final at = ids.indexOf(cursor);
      startIndex = at >= 0 ? at + 1 : 0;
    }
    final sweep = buildSweepOrder(
      ids: ids,
      cursor: cursor,
      holds: holds,
      attempts: attempts,
      holdsOnly: holdsOnly,
    );
    final doneCount = holdsOnly ? 0 : startIndex;
    final hasWork = sweep.isNotEmpty;
    final runner = _DbOptimizeRunner(
      ids: ids,
      order: order,
      total: total,
      cursor: cursor,
      holds: holds,
      newlyPending: newlyPending,
      stats: stats,
      runStats: run,
      attempts: attempts,
      round: round,
      holdsOnly: holdsOnly,
      startIdentity: startIdentity,
      sweep: sweep,
      sharing: sharing,
      fetchFn: fetchFn,
      isSyncing: isSyncing,
      rebuildPending: rebuildPending,
      gap: gap,
      wait: wait,
      isStopped: isStopped,
      doneCount: doneCount,
      lastCursor: cursor,
      hasWork: hasWork,
    );
    if (hasWork) {
      await DbOptimize.clearLastError();
      DbOptimizeState.update(
        total: total,
        done: doneCount,
        state: 'running',
        stage: 'running',
        message: '',
        finishedAt: '',
      );
      DbOptimizeState.appendLog(
        'DB 최적화 시작(대상 ${sweep.length}건, 파서 $mobileParserVersion)'
        '${cursor.isNotEmpty ? ', 커서 $cursor부터 이어서' : ''}'
        '${holds.isNotEmpty ? ', 보류 ${holds.length}건부터 다시 시도' : ''}',
      );
    }
    return runner;
  }

  /// 이번 회차에 처리할 ID 목록. 보류만 남은 회차는 보류만, 그 밖에는 커서 꼬리와
  /// 보류·시도 횟수가 남은 ID 의 합집합을 신고 ID 순서로 돌려준다.
  static List<String> buildSweepOrder({
    required List<String> ids,
    required String cursor,
    required Set<String> holds,
    required Map<String, int> attempts,
    required bool holdsOnly,
  }) {
    final order = {for (var i = 0; i < ids.length; i++) ids[i]: i};
    if (holdsOnly) {
      return holds.where(order.containsKey).toList()
        ..sort((a, b) => order[a]!.compareTo(order[b]!));
    }
    var startIndex = 0;
    if (cursor.isNotEmpty) {
      final at = ids.indexOf(cursor);
      startIndex = at >= 0 ? at + 1 : 0;
    }
    final tail = ids.sublist(startIndex);
    final workSet = <String>{...tail};
    for (final id in holds) {
      if (order.containsKey(id)) workSet.add(id);
    }
    // 커서 앞에서 일시 실패해 시도 횟수만 남은 신고도 다시 시도한다 — 강제 종료·교환 뒤
    // 재개 때 빠뜨리고 완료하지 않게.
    for (final id in attempts.keys) {
      if (order.containsKey(id)) workSet.add(id);
    }
    return workSet.toList()..sort((a, b) => order[a]!.compareTo(order[b]!));
  }

  void _tally({
    bool reused = false,
    bool refetched = false,
    bool changed = false,
    bool event = false,
    bool forwarded = false,
    String? skipped,
  }) {
    for (final target in [stats, runStats]) {
      if (reused) target['reused'] = (target['reused'] as int? ?? 0) + 1;
      if (refetched) {
        target['refetched'] = (target['refetched'] as int? ?? 0) + 1;
      }
      if (changed) target['changed'] = (target['changed'] as int? ?? 0) + 1;
      if (event) target['events'] = (target['events'] as int? ?? 0) + 1;
      if (forwarded) {
        target['forwarded'] = (target['forwarded'] as int? ?? 0) + 1;
      }
      if (skipped != null) {
        final missing = Map<String, dynamic>.from(
          target['skipped'] as Map? ?? {},
        );
        missing[skipped] = (missing[skipped] as int? ?? 0) + 1;
        target['skipped'] = missing;
      }
    }
  }

  void _recordTransient(String reportId, String note) {
    final text = _reparseNoteKorean(note);
    final count = (attempts[reportId] ?? 0) + 1;
    attempts[reportId] = count;
    if (count >= DbOptimize.maxRetryAttempts) {
      // 3번째 실패에서 보류 목록에 남기고 이번 회차는 건너뛴다.
      // 이미 보류 목록에 있으면(이전 회차분) 그대로 둔다.
      if (holds.add(reportId)) {
        newlyPending.add(reportId);
        _tally(skipped: DbOptimize.retryExceededReason);
      }
      DbOptimizeState.appendLog(
        '$reportId 보류(일시 실패가 계속돼 다음 회차에 다시 시도해요'
        '${text.isEmpty ? '' : ': $text'})',
      );
    } else {
      DbOptimizeState.appendLog(
        '$reportId 일시 실패($text), 나중에 다시 시도해요'
        '($count/${DbOptimize.maxRetryAttempts})',
      );
    }
  }

  void _recordResolved(String reportId) {
    attempts.remove(reportId);
    holds.remove(reportId);
    newlyPending.remove(reportId);
  }

  /// 다른 엔진이 그사이 저장해 덮지 않고 다음 회차로 넘긴다(시도 횟수 증가 없음).
  /// 처리 완료로 세지 않는다 — 보류에 남겨 다음 회차에 다시 시도한다.
  void _carryNext(String reportId, String note) {
    holds.add(reportId);
    final concurrent = note.startsWith('row_changed');
    DbOptimizeState.appendLog(
      concurrent
          ? '$reportId 다른 곳에서 먼저 저장해 다음 회차에 다시 시도해요.'
          : '$reportId 다음 회차에 다시 시도해요.',
    );
    _emitReparseDiag(concurrent ? 'row_changed' : 'deferred');
  }

  Future<void> _writeProgress(String cursorId) => DbOptimize.writeMeta({
    'target': mobileParserVersion,
    'cursor': cursorId,
    'done': false,
    'total': total,
    'stats': stats,
    'attempts': attempts,
    'holds': holds.toList()..sort(),
    'round': round,
  });

  /// null | 'stop'(중지 요청) | 'restore'(DB 교체 — 옛 커서를 새 DB 에 쓰지 않고 멈춤).
  Future<String?> _stopReason() async {
    if ((isStopped ?? () => DbOptimize._stopRequested)()) return 'stop';
    if (LocalDbService.closeRequested) return 'restore';
    if (await DbOptimize._identityChanged(startIdentity)) return 'restore';
    return null;
  }

  /// 같은 회차 재시도분(시도 1~2회). 보류로 넘어간 신고·다음 회차분은 제외한다.
  bool _retryable(String id) {
    final c = attempts[id] ?? 0;
    return c >= 1 && c < DbOptimize.maxRetryAttempts;
  }

  /// 성공·다음 회차분은 연속 실패를 끊는다(다음 회차분은 다른 엔진의 저장이라 실패가 아니다).
  void _breakStreak() {
    consecutiveTransient = 0;
    streak.clear();
  }

  /// 일시 실패 1건을 센다. 전역 장애(연속 [DbOptimize.outageThreshold] 건)가 되면 true —
  /// 이 연속 실패들의 신고별 시도 횟수는 롤백한다(늘리지 않음).
  /// 롤백된 신고 ID 목록(`streak`)은 그대로 두고 [_abortRest] 가 보류에 넣는다.
  bool _noteDeferredTurn(String reportId) {
    consecutiveTransient++;
    streak.add(reportId);
    if (consecutiveTransient < DbOptimize.outageThreshold) return false;
    for (final id in streak) {
      final c = (attempts[id] ?? 1) - 1;
      if (c <= 0) {
        attempts.remove(id);
      } else {
        attempts[id] = c;
      }
      if (newlyPending.remove(id)) holds.remove(id);
    }
    return true;
  }

  static String _formatRetryText(DateTime retryAt) {
    final local = retryAt.toLocal();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} '
        '${two(local.hour)}:${two(local.minute)}';
  }

  /// 쉼으로 끝낸다. 훑다 만 신고(재시도분·시도분)에 `tail`(아직 손대지 않은
  /// 꼬리 — 호출자가 넘긴다)을 더해 모두 보류에 넣고 다음 회차에 다시 시도한다.
  /// 전역 장애로 롤백된 연속 실패분도 시도 횟수 없이 보류에 넣어 빠뜨리지 않는다.
  /// 메타·표시를 남기고 `rest` 로 돌아간다.
  Future<OptimizeRunResult> _abortRest(
    String rest,
    String stage,
    String message,
    String log, {
    String? currentId,
    Iterable<String> tail = const [],
  }) async {
    DbOptimize._restArmed = true;
    holds.addAll(pendingRetry);
    holds.addAll(attempts.keys);
    if (currentId != null) holds.add(currentId);
    if (rest == 'outage') holds.addAll(streak);
    holds.addAll(tail);
    streak.clear();
    consecutiveTransient = 0;
    final sortedHolds = holds.toList()..sort();
    final newRound = round + 1;
    // 다음 재시도 시각 힌트: partial 은 새 바퀴 번호로, outage·login 은 첫 백오프로.
    final delay = rest == 'partial'
        ? DbOptimize.restBackoff('partial', newRound)
        : DbOptimize.restBackoff(rest, 1);
    final retryAt = DateTime.now().toUtc().add(delay);
    await DbOptimize.writeMeta({
      'target': mobileParserVersion,
      'cursor': '',
      'done': false,
      'total': total,
      'stats': stats,
      'attempts': <String, int>{},
      'holds': sortedHolds,
      'round': newRound,
      'next_retry_at': DbOptimize.formatNextRetryAt(retryAt),
    });
    await DbOptimize.clearProcessingMarker();
    if (rest == 'partial') {
      // 보류만 남음(실행 중 아님) — 표시줄은 보류 건수와 다음 재시도 시각만 조용히 보인다.
      final text = _formatRetryText(retryAt);
      DbOptimizeState.update(
        state: 'partial',
        stage: stage,
        message: '보류 ${sortedHolds.length}건, 다음 재시도 $text',
      );
      DbOptimizeState.appendLog(
        '보류 ${sortedHolds.length}건이 남았어요. 다음 실행이나 동기화가 성공한 뒤 이 건만 다시 시도해요'
        '(다음 재시도 $text)',
      );
    } else {
      DbOptimizeState.update(state: 'paused', stage: stage, message: message);
      DbOptimizeState.appendLog(log);
    }
    await DbOptimize._runDeferredStartersFromExit();
    return OptimizeRunResult(
      total: total,
      done: doneCount,
      finished: false,
      stats: runStats,
      rest: rest,
    );
  }

  /// 한 신고를 한 번 시도한다. 반환: 'resolved'(성공·영구 건너뜀·새 답변 넘김) |
  /// 'deferred'(일시 실패, 시도 횟수 누적) | 'carried'(다른 엔진이 먼저 저장 —
  /// 시도 횟수 없이 다음 회차) | 'auth'(로그인 문제 — 작업 전체를 쉰다).
  /// [CaptureStoreUnavailable]·[_OptimizeStop] 은 그대로 던진다.
  Future<String> _attemptReport(String reportId) async {
    // 기준 행(목록 상태·답변일·처리내용·신고번호) — 새 활동 판정·대기 큐 등록용.
    final base = await LocalDbService.readReparseBase(reportId);
    if (base == null) {
      _tally(skipped: 'no_report');
      DbOptimizeState.appendLog('$reportId 휴대폰에 내용이 없어 건너뛰었어요.');
      _recordResolved(reportId);
      return 'resolved';
    }
    final (envelope, rawState) = await DbOptimize.storedResult(reportId);
    if (rawState == 'ok' && envelope != null) {
      return _attemptStoredEnvelope(reportId, base, envelope);
    }
    return _attemptRefetchedEnvelope(reportId, base);
  }

  Future<String> _attemptStoredEnvelope(
    String reportId,
    Map<String, Object?> base,
    Map<String, dynamic> envelope,
  ) async {
    final result = envelope['result'];
    if (result is! Map<String, dynamic>) {
      _tally(skipped: 'result_not_object');
      DbOptimizeState.appendLog('$reportId 받은 내용이 없어 건너뛰었어요.');
      _recordResolved(reportId);
      return 'resolved';
    }
    final report = DbOptimize.parseStoredResult(
      reportId,
      result,
      envelope: envelope,
    );
    if (report == null) {
      _tally(skipped: 'parse_failed');
      _recordResolved(reportId);
      return 'resolved';
    }
    final entry = entryValueFromDetail(const {}, result);
    final cat = categoryFromDetail(report, entry);
    final rawContent = normalizeRawPayloadText(rawContentOf(result));
    final status = await _saveReparsedAndTally(
      reportId: reportId,
      report: report,
      entry: entry,
      cat: cat,
      rawContent: rawContent,
      preRead: base,
      reused: true,
    );
    if (status != 'saved') return status;
    _recordResolved(reportId);
    await DbOptimize.ensureRawFile(reportId, envelope);
    return 'resolved';
  }

  Future<String> _attemptRefetchedEnvelope(
    String reportId,
    Map<String, Object?> base,
  ) async {
    final fetched = await DbOptimize.fetchEnvelope(
      reportId,
      fetchFn: fetchFn,
      interval: gap,
    );
    // 실패해도 요청 간격은 지킨다.
    if (gap > Duration.zero) {
      await Future<void>.delayed(gap);
    }
    if (fetched.outcome == 'auth') {
      // 로그인 문제면 신고별 시도 횟수를 늘리지 않고 작업 전체를 쉰다.
      // 신고당 긴 대기는 두지 않는다.
      DbOptimize._restArmed = true;
      DbOptimizeState.update(
        state: 'paused',
        stage: 'login_required',
        message: '로그인한 뒤 이어서 해요',
      );
      DbOptimizeState.appendLog(
        '로그인이 필요해서 잠시 쉬어요(다음 회차나 동기화가 성공한 뒤 이어서 해요'
        "${fetched.note.isEmpty ? '' : ': ${_reparseNoteKorean(fetched.note)}'})",
      );
      return 'auth';
    }
    if (isIosApp && fetched.outcome.startsWith('official_item:')) {
      final failures = Map<String, dynamic>.from(
        stats['official_failures'] as Map? ?? {},
      );
      failures[reportId] = {
        'kind': fetched.outcome.substring('official_item:'.length),
        'notice': fetched.note,
      };
      stats['official_failures'] = failures;
      runStats['official_failures'] = failures;
      _tally(skipped: 'official_item_failure');
      DbOptimizeState.appendLog('$reportId: ${fetched.note}');
      _recordResolved(reportId);
      return 'resolved';
    }
    if (fetched.outcome == 'permanent') {
      _tally(skipped: 'not_found');
      DbOptimizeState.appendLog(
        '$reportId 서버에서 찾을 수 없어 건너뛰었어요'
        "${fetched.note.isEmpty ? '' : '(${_reparseNoteKorean(fetched.note)})'}",
      );
      _recordResolved(reportId);
      return 'resolved';
    }
    if (fetched.outcome == 'retryable') {
      final note = fetched.note.isEmpty ? 'fetch_failed' : fetched.note;
      _emitReparseDiag(_reparseNoteCode(note) ?? 'backoff');
      _recordTransient(reportId, note);
      return 'deferred';
    }
    final data = fetched.envelope!;
    final prepared = prepareRawDetail(data);
    final result = data['result'];
    if (result is! Map<String, dynamic>) {
      _tally(skipped: 'result_not_object');
      DbOptimizeState.appendLog('$reportId 받은 내용이 없어 건너뛰었어요.');
      _recordResolved(reportId);
      return 'resolved';
    }
    final report = DbOptimize.parseStoredResult(
      reportId,
      result,
      envelope: data,
    );
    if (report == null) {
      _tally(skipped: 'parse_failed');
      _recordResolved(reportId);
      return 'resolved';
    }
    // 새 답변이 온 신고는 저장하지 않고 일반 크롤 대기 큐(영속)에 넘긴다.
    // 저장된 원본으로 재파싱하는 경로(네트워크 없음)는 해당하지 않는다.
    if (hasReparseNewActivity(
      storedStatus: '${base['상태'] ?? ''}',
      storedAnswerDate: base['답변일'],
      detailCNow: result['C_NOW'],
      parsedAnswerDate: report.responseDate,
    )) {
      final number = '${base['신고번호'] ?? ''}';
      if (number.isEmpty) {
        // 신고번호 없는 행의 새 활동은 저장하지 않고(원본·파서 열·파일)
        // 대기열에도 넣지 않는다. 다음 일반 크롤에서 처리하도록 두고
        // 처리 완료로 센다.
        DbOptimizeState.appendLog(
          '$reportId 새 답변이 있어요. 신고번호가 없어 다음 동기화에서 처리해요.',
        );
        _recordResolved(reportId);
        return 'resolved';
      }
      try {
        await StandalonePendingQueueStore.append([number]);
      } catch (e) {
        _emitReparseDiag('deferred', e);
        _recordTransient(reportId, '대기 목록에 올리지 못했어요');
        return 'deferred';
      }
      await DbOptimize.markDrainDeferred();
      _tally(forwarded: true);
      DbOptimizeState.appendLog('$reportId 새 답변이 있어요. 일반 동기화로 넘겼어요.');
      _recordResolved(reportId);
      return 'resolved';
    }
    final entry = entryValueFromDetail(const {}, result);
    final cat = categoryFromDetail(report, entry);
    final rawContent = normalizeRawPayloadText(rawContentOf(result));
    final upsert = RawDetailUpsert(
      zlib: compressRawDetail(prepared.canonical),
      sha256: prepared.sha256,
      size: prepared.canonical.length,
      fetchedAt: formatRawFetchedAt(DateTime.now()),
      source: DbOptimizeState.backfillSource,
    );
    final status = await _saveReparsedAndTally(
      reportId: reportId,
      report: report,
      entry: entry,
      cat: cat,
      rawContent: rawContent,
      preRead: base,
      rawDetail: upsert,
      reused: false,
    );
    if (status != 'saved') return status;
    _recordResolved(reportId);
    try {
      await writeRawDetailFile(
        reportId,
        prepared.sanitized,
        dir: DbOptimize.rawFileDirForTest,
      );
    } catch (e) {
      debugPrint('원본 파일 쓰기 실패 — DB 저장은 유지합니다: ${e.runtimeType}');
    }
    return 'resolved';
  }

  /// 재파싱 1건 저장과 통계·예외 분기를 한 곳에서 맡는다. 저장 시도가 통과하면
  /// 'saved', 영구 건너뜀은 'resolved', 다른 엔진 저장 충돌은 'carried',
  /// 일시 실패는 'deferred' 를 돌려준다. [CaptureStoreUnavailable]·[_OptimizeStop]
  /// 은 그대로 던진다.
  Future<String> _saveReparsedAndTally({
    required String reportId,
    required Report report,
    required String entry,
    required String cat,
    required String rawContent,
    required Map<String, Object?> preRead,
    RawDetailUpsert? rawDetail,
    required bool reused,
  }) async {
    final changedTallies = <String, int>{};
    final eventTallies = <String, int>{};
    try {
      final changed = await DbOptimize.saveReparsed(
        report,
        entry,
        cat,
        rawDetail: rawDetail,
        rawContent: rawContent,
        tallyChanged: changedTallies,
        tallyEvents: eventTallies,
        preRead: preRead,
        sharing: sharing,
      );
      // 저장 실패·영구 건너뜀·재확인 불일치는 예외로 나가므로 여기 오면 저장 시도 성공이다.
      if (reused) {
        _tally(reused: true);
      } else {
        _tally(refetched: true);
      }
      if (changed) _tally(changed: true);
      if ((eventTallies['events'] ?? 0) > 0) _tally(event: true);
      return 'saved';
    } on ReparseSkipped catch (e) {
      final reason = e.reason.isEmpty ? 'skipped' : e.reason;
      _tally(skipped: reason);
      _recordResolved(reportId);
      return 'resolved';
    } on ReparseConflict catch (e) {
      _carryNext(reportId, e.reason);
      return 'carried';
    } on CaptureStoreUnavailable {
      rethrow;
    } on _OptimizeStop {
      rethrow;
    } on SaveTransient catch (e) {
      _emitReparseDiag(_reparseNoteCode(e.note) ?? 'failed', e.cause ?? e);
      _recordTransient(reportId, e.note);
      return 'deferred';
    }
  }

  Future<OptimizeRunResult> run() async {
    try {
      final primary = await _runPrimarySweep();
      if (primary.restResult != null) return primary.restResult!;
      var stoppedReason = primary.stoppedReason;
      if (stoppedReason == null) {
        final retry = await _runRetrySweep();
        if (retry.restResult != null) return retry.restResult!;
        stoppedReason = retry.stoppedReason;
      }
      return await _finalizeRun(stoppedReason);
    } finally {
      await DbOptimize.clearProcessingMarker();
    }
  }

  Future<({String? stoppedReason, OptimizeRunResult? restResult})>
  _runPrimarySweep() async {
    String? stoppedReason;
    var index = 0;
    while (index < sweep.length) {
      stoppedReason = await _stopReason();
      if (stoppedReason != null) break;
      final turn = await DbOptimize.waitForTurn(
        isSyncing: isSyncing,
        rebuildPending: rebuildPending,
        wait: wait,
        isStopped: isStopped,
      );
      if (!turn) {
        stoppedReason = await _stopReason() ?? 'stop';
        break;
      }
      stoppedReason = await _stopReason();
      if (stoppedReason != null) break;
      if (DbOptimizeState.stage == 'waiting_crawl' ||
          DbOptimizeState.stage == 'waiting_rebuild') {
        DbOptimizeState.update(state: 'running', stage: 'running', message: '');
      }
      final reportId = sweep[index];
      await DbOptimize.touchProcessingMarker(reportId);
      final String outcome;
      try {
        outcome = await _attemptReport(reportId);
      } on CaptureStoreUnavailable {
        rethrow;
      } on _OptimizeStop {
        stoppedReason = 'stop';
        break;
      }
      if (outcome == 'auth') {
        return (
          stoppedReason: null,
          restResult: await _abortRest(
            'login_required',
            'login_required',
            '로그인한 뒤 이어서 해요',
            '로그인이 필요해서 잠시 쉬어요(다음 회차나 동기화가 성공한 뒤 이어서 해요)',
            currentId: reportId,
            tail: sweep.sublist(index + 1),
          ),
        );
      }
      if (outcome == 'deferred') {
        if (_noteDeferredTurn(reportId)) {
          return (
            stoppedReason: null,
            restResult: await _abortRest(
              'outage',
              'outage',
              '일시 장애 — 잠시 뒤 다시 시도해요',
              '일시 장애가 계속돼 잠시 쉬어요(다음 회차나 동기화가 성공한 뒤 다시 시도해요)',
              tail: sweep.sublist(index),
            ),
          );
        }
        if (_retryable(reportId) && !pendingRetry.contains(reportId)) {
          pendingRetry.add(reportId);
        }
      } else {
        _breakStreak();
      }
      // 매 신고 처리 때 DB 정체 확인 — 복원이 끼면 옛 커서를 복원 DB 에 쓰지 않고 멈춘다.
      stoppedReason = await _stopReason();
      if (stoppedReason != null) break;

      index += 1;
      doneCount += 1;
      // 커서는 뒤로 가지 않는다 — 커서 앞 보류·재시도분을 처리해도 이미 훑은 꼬리를 다시 훑지 않게.
      if ((order[reportId] ?? -1) > (order[lastCursor] ?? -1)) {
        lastCursor = reportId;
      }
      DbOptimizeState.update(done: doneCount);
      if (await _stopReason() == null) {
        await _writeProgress(lastCursor);
      }
    }
    return (stoppedReason: stoppedReason, restResult: null);
  }

  Future<({String? stoppedReason, OptimizeRunResult? restResult})>
  _runRetrySweep() async {
    String? stoppedReason;
    // 이번 회차 끝 재시도: 일시 실패분 중 아직 3회 미만인 것만 같은 회차에서 다시 시도한다.
    while (stoppedReason == null && pendingRetry.isNotEmpty) {
      final current = [
        for (final id in pendingRetry)
          if (_retryable(id)) id,
      ];
      if (current.isEmpty) break;
      pendingRetry.clear();
      for (var i = 0; i < current.length; i++) {
        final reportId = current[i];
        stoppedReason = await _stopReason();
        if (stoppedReason != null) {
          pendingRetry.addAll(current.sublist(i).where(_retryable));
          break;
        }
        final turn = await DbOptimize.waitForTurn(
          isSyncing: isSyncing,
          rebuildPending: rebuildPending,
          wait: wait,
          isStopped: isStopped,
        );
        if (!turn) {
          stoppedReason = await _stopReason() ?? 'stop';
          pendingRetry.addAll(current.sublist(i));
          break;
        }
        await DbOptimize.touchProcessingMarker(reportId);
        final String outcome;
        try {
          outcome = await _attemptReport(reportId);
        } on CaptureStoreUnavailable {
          rethrow;
        } on _OptimizeStop {
          stoppedReason = 'stop';
          pendingRetry.addAll(current.sublist(i).where(_retryable));
          break;
        }
        if (outcome == 'auth') {
          pendingRetry.addAll(current.sublist(i + 1).where(_retryable));
          return (
            stoppedReason: null,
            restResult: await _abortRest(
              'login_required',
              'login_required',
              '로그인한 뒤 이어서 해요',
              '로그인이 필요해서 잠시 쉬어요(다음 회차나 동기화가 성공한 뒤 이어서 해요)',
              currentId: reportId,
              tail: current.sublist(i + 1),
            ),
          );
        }
        if (outcome == 'deferred') {
          if (_noteDeferredTurn(reportId)) {
            pendingRetry.addAll(current.sublist(i + 1).where(_retryable));
            return (
              stoppedReason: null,
              restResult: await _abortRest(
                'outage',
                'outage',
                '일시 장애 — 잠시 뒤 다시 시도해요',
                '일시 장애가 계속돼 잠시 쉬어요(다음 회차나 동기화가 성공한 뒤 다시 시도해요)',
                tail: current.sublist(i + 1),
              ),
            );
          }
          if (_retryable(reportId) && !pendingRetry.contains(reportId)) {
            pendingRetry.add(reportId);
          }
        } else {
          _breakStreak();
        }
        stoppedReason = await _stopReason();
        if (stoppedReason != null) {
          pendingRetry.addAll(current.sublist(i + 1).where(_retryable));
          break;
        }
        if (await _stopReason() == null) {
          await _writeProgress(lastCursor);
        }
      }
    }
    return (stoppedReason: stoppedReason, restResult: null);
  }

  Future<OptimizeRunResult> _finalizeRun(String? stoppedReason) async {
    if (stoppedReason == 'restore') {
      // 복원된 DB 에 옛 ID 목록·커서·done 을 쓰지 않는다 — 메타를 그대로 둔다.
      DbOptimizeState.appendLog('DB를 복원해서 멈췄어요. 복원한 DB에서 처음부터 다시 살펴봐요.');
      DbOptimizeState.update(
        state: 'idle',
        stage: '',
        message: 'DB를 복원해서 멈췄어요. 다음에 앱을 켜면 다시 살펴봐요.',
      );
      return OptimizeRunResult(
        total: total,
        done: doneCount,
        finished: false,
        stats: runStats,
      );
    }
    if (stoppedReason == 'stop') {
      // closeDb 로 멈춰도 상태를 정리한다 — blocksSync 이 남으면 동기화가 무한 보류된다.
      // 훑다 만 신고는 보류에 넣어(쓸 수 있으면) 다음에 이어서 한다.
      holds.addAll(pendingRetry);
      holds.addAll(attempts.keys);
      try {
        await _writeProgress(lastCursor);
      } catch (_) {}
      DbOptimizeState.appendLog('중단됐어요. 다음 실행 때 이어서 해요.');
      DbOptimizeState.update(state: 'idle', stage: '', message: '중단됐어요');
      return OptimizeRunResult(
        total: total,
        done: doneCount,
        finished: false,
        stats: runStats,
      );
    }
    // 보류뿐 아니라 시도 횟수만 남은 일시 실패도 없어야 완료다.
    if (holds.isEmpty && attempts.isEmpty) {
      await DbOptimize.writeMeta({
        'target': mobileParserVersion,
        'cursor': ids.isEmpty ? '' : ids.last,
        'done': true,
        'total': total,
        'stats': stats,
        'attempts': <String, int>{},
        'holds': <String>[],
        // 한 바퀴를 끝낼 때마다 round +1.
        'round': round + 1,
      });
      await DbOptimize.clearLastError();
      DbOptimize._restArmed = false;
      final changed = stats['changed'] as int? ?? 0;
      final events = stats['events'] as int? ?? 0;
      final forwarded = stats['forwarded'] as int? ?? 0;
      final skippedTotal = (stats['skipped'] as Map? ?? {}).values.fold<int>(
        0,
        (a, e) => a + ((e as num?)?.toInt() ?? 0),
      );
      if (hasWork) {
        DbOptimizeState.appendLog(
          '완료(재파싱 변경 $changed건, 공유 재전송 $events건'
          '${forwarded > 0 ? ', 일반 동기화로 넘김 $forwarded건' : ''}'
          '${skippedTotal > 0 ? ', 건너뜀 $skippedTotal건' : ''})',
        );
        DbOptimizeState.update(
          state: 'completed',
          stage: 'done',
          done: total,
          finishedAt: DateTime.now().toUtc().toIso8601String(),
          message: '재파싱 변경 $changed건${events > 0 ? ', 공유 재전송 $events건' : ''}',
        );
      } else {
        // 새 설치·빈 DB·커서 끝: 진행/완료 알림이나 로그를 만들지 않는다.
        DbOptimizeState.clearDisplay();
      }
      if (changed > 0) {
        try {
          await DuplicateProjectionService.refreshDuplicateGroups(
            await LocalDbService.db,
          );
        } catch (_) {}
      }
      // 처리 중 영속 표시를 먼저 지운다 — 넘김 큐 배출이 자기 표시에 막히지 않게.
      await DbOptimize.clearProcessingMarker();
      await DbOptimize._afterFinish();
      return OptimizeRunResult(
        total: total,
        done: doneCount,
        finished: true,
        stats: runStats,
      );
    }
    // 보류 목록만 남으면 partial(실행 중 아님) — 다음 기동·동기화 성공 뒤 보류만 다시 시도한다.
    return await _abortRest('partial', 'partial', '', '');
  }
}

@visibleForTesting
List<String> buildSweepOrderForTest({
  required List<String> ids,
  required String cursor,
  required Set<String> holds,
  required Map<String, int> attempts,
  required bool holdsOnly,
}) => _DbOptimizeRunner.buildSweepOrder(
  ids: ids,
  cursor: cursor,
  holds: holds,
  attempts: attempts,
  holdsOnly: holdsOnly,
);
