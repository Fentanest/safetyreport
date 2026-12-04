import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import '../capture/canonical_json.dart';
import '../community_store.dart' show newUuidV4;

/// 다시 불러오기 상태의 개인 DB 저장 계약 (`contracts/community-ingest/rebuild.md` 「개인 상태」, D520·이슈 152).
///
/// 상태(확인·run 머리·항목·증거·누락 제안·면제 표시)는 개인 DB `sync_meta(key PRIMARY KEY, value)` 의
/// **버전 붙은 행**으로 둔다. 스키마 19는 그대로고 새 표는 없다. 공유 `community.db` 가 다시 만들어져도
/// 이 상태는 개인 파일과 함께 움직인다(공유 dataset ID 는 범위에 들어가지 않는다).
///
/// 범위 = (필요 버전, 개인 세대 UUID, 공식 계정 namespace). 개인 세대는 개인 DB 파일의 정체성이고 같은 파일을
/// 그대로 옮기면 유지되며, 파일 복원·되돌리기는 새 세대를 발급해(`LocalDbService`) 파일 안의 옛 활성 run 을
/// 실행시키지 않는다. 옛 세대의 행은 지우지 않고 보존만 한다.
///
/// 키 형식(구성요소는 모두 `Uri.encodeComponent` 로 인코딩해 `:`·`|` 가 구성요소 안에 나오지 않는다):
/// ```
///   rebuild_v2:gen                                   개인 세대 UUID
///   rebuild_v2:active:<범위>                          범위의 최신 run ID(활성이거나 마지막 종료)
///   rebuild_v2:ack:<범위>                             안내 확인 시각
///   rebuild_v2:job:<run>                              run 머리(JSON)
///   rebuild_v2:item:<run>:<신고 ID>                   항목·증거(JSON)
///   rebuild_v2:offered:<run>:<신고 ID>                고정 시점에 제안한 누락 신고
///   rebuild_v2:exempt:<세대>                          복원 파일이 이미 새 기준이라는 면제 근거(JSON)
///   rebuild_v2:publish:<run>                          원 grant 게시 인계 근거(JSON)
///   rebuild_v2:adopted:<인계 식별자>                   구판 공유 DB 에서 가져온 사실(JSON)
/// ```
class PersonalRebuildState {
  PersonalRebuildState._();

  static const String keyVersion = 'rebuild_v2';
  static const String generationKey = '$keyVersion:gen';
  static const String activePrefix = '$keyVersion:active:';
  static const String ackPrefix = '$keyVersion:ack:';
  static const String jobPrefix = '$keyVersion:job:';
  static const String itemPrefix = '$keyVersion:item:';
  static const String offeredPrefix = '$keyVersion:offered:';
  static const String exemptPrefix = '$keyVersion:exempt:';
  static const String publishPrefix = '$keyVersion:publish:';
  static const String adoptedPrefix = '$keyVersion:adopted:';

  static String _e(Object? v) => Uri.encodeComponent('$v');

  /// 범위 키. [generation] 이 비어 있으면(아직 세대가 없음) 어떤 행도 일치하지 않는 범위다.
  static String scopeKey(String requiredVersion, String generation, String ns) =>
      '${_e(requiredVersion)}|${_e(generation)}|${_e(ns)}';

  static String activeKey(String scope) => '$activePrefix$scope';
  static String ackKey(String scope) => '$ackPrefix$scope';
  static String jobKey(String run) => '$jobPrefix${_e(run)}';
  static String itemKey(String run, String source) =>
      '$itemPrefix${_e(run)}:${_e(source)}';
  static String itemRunPrefix(String run) => '$itemPrefix${_e(run)}:';
  static String offeredKey(String run, String source) =>
      '$offeredPrefix${_e(run)}:${_e(source)}';
  static String offeredRunPrefix(String run) => '$offeredPrefix${_e(run)}:';
  static String exemptKey(String generation) =>
      '$exemptPrefix${_e(generation)}';
  static String publishKey(String run) => '$publishPrefix${_e(run)}';

  /// `prefix` 로 시작하는 키의 반열린 구간. prefix 는 항상 ':' 로 끝나므로 마지막 글자만 올린다.
  static (String, String) _range(String prefix) => (
    prefix,
    '${prefix.substring(0, prefix.length - 1)};',
  );

  static Future<String?> _get(DatabaseExecutor x, String key) async {
    final rows = await x.query(
      'sync_meta',
      columns: ['value'],
      where: 'key=?',
      whereArgs: [key],
    );
    return rows.isEmpty ? null : rows.single['value'] as String?;
  }

  static Future<void> _put(DatabaseExecutor x, String key, String value) =>
      x.insert('sync_meta', {
        'key': key,
        'value': value,
      }, conflictAlgorithm: ConflictAlgorithm.replace);

  // ── 개인 세대 ────────────────────────────────────────────────────────────

  static Future<String?> generation(DatabaseExecutor x) async {
    final v = await _get(x, generationKey);
    return v == null || v.isEmpty ? null : v;
  }

  /// 세대가 없으면 만든다. 쓰기라 배타권 아래에서만 부른다.
  static Future<String> ensureGeneration(
    DatabaseExecutor x, {
    String Function()? mint,
  }) async {
    final existing = await generation(x);
    if (existing != null) return existing;
    final id = (mint ?? newUuidV4)();
    await _put(x, generationKey, id);
    return id;
  }

  /// 복원·되돌리기로 만든 준비 사본에서 새 세대를 발급한다(옛 세대 행은 보존, 활성화는 하지 않는다).
  static Future<String> rotateGeneration(DatabaseExecutor x) async {
    final id = newUuidV4();
    await _put(x, generationKey, id);
    return id;
  }

  // ── 안내 확인 ────────────────────────────────────────────────────────────

  static Future<String?> acknowledgedAt(DatabaseExecutor x, String scope) =>
      _get(x, ackKey(scope));

  static Future<void> acknowledge(
    DatabaseExecutor x,
    String scope,
    String isoNow,
  ) async {
    if (await _get(x, ackKey(scope)) == null) {
      await _put(x, ackKey(scope), isoNow);
    }
  }

  // ── run 머리 ─────────────────────────────────────────────────────────────

  static Map<String, Object?>? _decode(String? text) {
    if (text == null) return null;
    final v = jsonDecode(text);
    return v is Map ? Map<String, Object?>.from(v) : null;
  }

  static Future<Map<String, Object?>?> readJob(
    DatabaseExecutor x,
    String run,
  ) async => _decode(await _get(x, jobKey(run)));

  /// 범위의 최신 run(활성이거나 마지막으로 끝난 것). 포인터가 가리키는 머리가 없으면 상태를 읽지 못한 것이다.
  static Future<Map<String, Object?>?> readLatestJob(
    DatabaseExecutor x,
    String scope,
  ) async {
    final run = await _get(x, activeKey(scope));
    if (run == null) return null;
    final job = await readJob(x, run);
    if (job == null) throw StateError('rebuild_job_missing');
    return job;
  }

  /// 개인 세대 안에서 가장 최근에 갱신된 run(범위·버전·계정과 무관). 일반 증분 수집이 직전 run 의 영구 실패 항목을
  /// 알아볼 때 쓴다. 세대가 다른 옛 파일의 run 은 보지 않는다.
  static Future<Map<String, Object?>?> readLatestJobInGeneration(
    DatabaseExecutor x,
    String generation,
  ) async {
    final (lo, hi) = _range(activePrefix);
    final rows = await x.query(
      'sync_meta',
      where: 'key>=? AND key<?',
      whereArgs: [lo, hi],
    );
    Map<String, Object?>? best;
    for (final row in rows) {
      final scope = (row['key']! as String).substring(activePrefix.length);
      final parts = scope.split('|');
      if (parts.length != 3 || Uri.decodeComponent(parts[1]) != generation) {
        continue;
      }
      final job = await readJob(x, row['value']! as String);
      if (job == null) continue;
      if (best == null ||
          '${job['updated_at']}'.compareTo('${best['updated_at']}') > 0) {
        best = job;
      }
    }
    return best;
  }

  /// 지금 개인 세대에 끝나지 않은 run 이 하나라도 있는가(계정 교체 배제용). 옛 세대의 행은 보지 않는다.
  static Future<bool> hasUnfinishedRun(DatabaseExecutor x) async {
    final current = await generation(x);
    if (current == null) return false;
    final (lo, hi) = _range(activePrefix);
    final rows = await x.query(
      'sync_meta',
      where: 'key>=? AND key<?',
      whereArgs: [lo, hi],
    );
    for (final row in rows) {
      final parts = (row['key']! as String).substring(activePrefix.length).split('|');
      if (parts.length != 3 || Uri.decodeComponent(parts[1]) != current) continue;
      final job = await readJob(x, row['value']! as String);
      if (job == null || !RebuildStatesView.inactiveTerminal.contains(job['state'])) {
        return true;
      }
    }
    return false;
  }

  static Future<bool> hasTerminalOk(DatabaseExecutor x, String scope) async {
    final job = await readLatestJob(x, scope);
    return job != null && RebuildStatesView.terminalOk.contains(job['state']);
  }

  /// 새 run 을 시작한다. 같은 범위에 이미 끝나지 않은 run 이 있으면 거절한다(범위당 활성 run 하나).
  static Future<void> insertJob(
    DatabaseExecutor x,
    String scope,
    Map<String, Object?> job,
  ) async {
    final current = await readLatestJob(x, scope);
    if (current != null &&
        !RebuildStatesView.inactiveTerminal.contains(current['state'])) {
      throw StateError('rebuild_active_job_exists');
    }
    await _put(x, jobKey(job['run_id']! as String), jsonEncode(job));
    await _put(x, activeKey(scope), job['run_id']! as String);
  }

  /// 소유한 필드만 고친다(읽고 쓰기를 같은 tx 에서 한다). run 이 없으면 오류다.
  static Future<Map<String, Object?>> updateJob(
    DatabaseExecutor x,
    String run,
    Map<String, Object?> fields,
  ) async {
    final job = await readJob(x, run);
    if (job == null) throw StateError('rebuild_job_missing');
    final next = {...job, ...fields};
    await _put(x, jobKey(run), jsonEncode(next));
    return next;
  }

  // ── 항목·증거 ────────────────────────────────────────────────────────────

  static Future<void> registerItems(
    DatabaseExecutor x,
    String run,
    Iterable<String> ids,
  ) async {
    for (final id in ids) {
      await x.insert('sync_meta', {
        'key': itemKey(run, id),
        'value': jsonEncode({
          'state': 'pending',
          'attempts': 0,
          'last_error': null,
          'last_list_label': null,
          'proof': null,
        }),
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
    }
  }

  static Future<Map<String, Map<String, Object?>>> readItems(
    DatabaseExecutor x,
    String run,
    Iterable<String> ids,
  ) async {
    final list = ids.toList();
    final out = <String, Map<String, Object?>>{};
    for (var i = 0; i < list.length; i += 200) {
      final chunk = list.sublist(i, i + 200 > list.length ? list.length : i + 200);
      final rows = await x.query(
        'sync_meta',
        where: 'key IN (${List.filled(chunk.length, '?').join(',')})',
        whereArgs: [for (final id in chunk) itemKey(run, id)],
      );
      for (final row in rows) {
        final key = row['key']! as String;
        final id = Uri.decodeComponent(
          key.substring(itemRunPrefix(run).length),
        );
        out[id] = _decode(row['value'] as String?)!;
      }
    }
    return out;
  }

  static Future<Map<String, Object?>?> readItem(
    DatabaseExecutor x,
    String run,
    String id,
  ) async => _decode(await _get(x, itemKey(run, id)));

  /// 항목 한 건을 고친다. 항목이 없으면 오류다(등록 없이 결과를 남기지 않는다).
  static Future<Map<String, Object?>> updateItem(
    DatabaseExecutor x,
    String run,
    String id,
    Map<String, Object?> Function(Map<String, Object?> current) change,
  ) async {
    final current = await readItem(x, run, id);
    if (current == null) throw StateError('rebuild_item_checkpoint_missing');
    final next = change(current);
    await _put(x, itemKey(run, id), jsonEncode(next));
    return next;
  }

  static Future<Map<String, int>> itemCounts(
    DatabaseExecutor x,
    String run,
  ) async {
    final (lo, hi) = _range(itemRunPrefix(run));
    final rows = await x.rawQuery(
      "SELECT json_extract(value,'\$.state') AS s, COUNT(*) AS n "
      'FROM sync_meta WHERE key>=? AND key<? GROUP BY s',
      [lo, hi],
    );
    return {for (final r in rows) '${r['s']}': r['n']! as int};
  }

  /// 상태가 [states] 인 항목 ID 를 ID 순서로 한 쪽씩 읽는다.
  static Future<List<String>> itemIdsInStates(
    DatabaseExecutor x,
    String run,
    Set<String> states, {
    String after = '',
    int limit = 200,
  }) async {
    final prefix = itemRunPrefix(run);
    final (_, hi) = _range(prefix);
    final lo = after.isEmpty ? prefix : itemKey(run, after);
    final rows = await x.rawQuery(
      "SELECT key FROM sync_meta WHERE key>? AND key<? "
      "AND json_extract(value,'\$.state') IN (${List.filled(states.length, '?').join(',')}) "
      'ORDER BY key LIMIT ?',
      [lo, hi, ...states, limit],
    );
    return [
      for (final r in rows)
        Uri.decodeComponent((r['key']! as String).substring(prefix.length)),
    ];
  }

  static Future<List<String>> failedPermanentIds(
    DatabaseExecutor x,
    String run,
  ) async {
    final ids = <String>[];
    var after = '';
    while (true) {
      final page = await itemIdsInStates(x, run, {'failed_permanent'}, after: after);
      if (page.isEmpty) return ids;
      ids.addAll(page);
      after = page.last;
    }
  }

  // ── 누락 제안 ────────────────────────────────────────────────────────────

  static Future<void> replaceOfferedGaps(
    DatabaseExecutor x,
    String run,
    Iterable<String> ids,
  ) async {
    final (lo, hi) = _range(offeredRunPrefix(run));
    await x.delete('sync_meta', where: 'key>=? AND key<?', whereArgs: [lo, hi]);
    for (final id in ids) {
      await _put(x, offeredKey(run, id), '1');
    }
  }

  static Future<List<String>> offeredGapIds(
    DatabaseExecutor x,
    String run,
  ) async {
    final prefix = offeredRunPrefix(run);
    final (lo, hi) = _range(prefix);
    final rows = await x.query(
      'sync_meta',
      columns: ['key'],
      where: 'key>=? AND key<?',
      whereArgs: [lo, hi],
      orderBy: 'key',
    );
    return [
      for (final r in rows)
        Uri.decodeComponent((r['key']! as String).substring(prefix.length)),
    ];
  }

  // ── 면제 근거(복원 파일이 이미 새 기준) ─────────────────────────────────

  static Future<Map<String, Object?>?> exemption(
    DatabaseExecutor x,
    String generation,
  ) async => _decode(await _get(x, exemptKey(generation)));

  static Future<void> writeExemption(
    DatabaseExecutor x,
    String generation,
    Map<String, Object?> evidence,
  ) => _put(x, exemptKey(generation), canonicalJson(evidence));
}

/// [PersonalRebuildState] 가 `community_rebuild.dart` 를 import 하지 않도록 두는 상태 문자열 사본(순환 방지).
/// 값은 `RebuildStates` 와 같아야 하고 시험이 대조한다.
abstract class RebuildStatesView {
  static const terminalOk = {'completed', 'completed_with_gaps'};
  static const inactiveTerminal = {'completed', 'completed_with_gaps', 'abandoned'};
}
