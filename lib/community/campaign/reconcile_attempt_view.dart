// M1c-A attempt 계약의 읽기 전용 어댑터 (구현 계획 G-I6).
//
// M1d는 M1c-A의 표/API 모양에 이 파일 하나로만 의존한다. 모든 읽기는 호출자가
// 준 [DatabaseExecutor] 하나 위에서 하므로, 한 tx 안에서 run 행·open attempt·
// checkpoint를 서로 다른 시점에 읽는 일이 없다 (addendum AD4).
library;

import 'package:sqflite/sqflite.dart';

import 'campaign_store.dart';
import 'manifest.dart';
import 'run_key.dart';

/// 한 읽기 시점의 run/attempt 스냅샷.
class AttemptSnapshot {
  AttemptSnapshot({
    required this.run,
    required this.openAttempt,
    required this.committed,
    required this.fix,
  });

  final CampaignRunRecord run;
  final CampaignAttemptRecord? openAttempt;

  /// 현재 open attempt의 checkpoint에 `commit_acked == true`.
  final bool committed;

  /// 현재 checkpoint가 고정한 manifest fix (없으면 null).
  final CampaignManifestFix? fix;

  int get attemptSeq => run.attemptSeq;
  bool get terminal =>
      run.state == CampaignStates.complete ||
      run.state == CampaignStates.superseded;
  bool get nonTerminal => !terminal;

  /// 열린 attempt가 정확히 하나이고 run의 현재 attempt와 같다.
  bool get openMatchesRun =>
      openAttempt != null && openAttempt!.seq == run.attemptSeq;
}

CampaignManifestFix? fixFromCheckpoint(Map<String, Object?> cp) {
  final version = cp['manifest_version'];
  final sha = cp['manifest_sha256'];
  final pages = cp['total_pages'];
  final items = cp['total_items'];
  if (version is! String ||
      sha is! String ||
      pages is! num ||
      items is! num) {
    return null;
  }
  final shas = cp['page_shas'];
  return CampaignManifestFix(
    manifestVersion: version,
    totalPages: pages.toInt(),
    totalItems: items.toInt(),
    manifestSha256: sha,
    pageShas: shas is List ? [for (final e in shas) '$e'] : const [],
  );
}

/// 한 읽기 tx로 스냅샷을 만든다. run이 없으면 null.
Future<AttemptSnapshot?> readAttemptSnapshot(
  CampaignStore store,
  CampaignRunKey key,
  DatabaseExecutor ex,
) async {
  final run = await store.loadRun(key, ex);
  if (run == null) return null;
  final open = await store.openAttempt(key, ex);
  final committed = run.checkpoint['commit_acked'] == true;
  return AttemptSnapshot(
    run: run,
    openAttempt: open,
    committed: committed,
    fix: fixFromCheckpoint(run.checkpoint),
  );
}

/// 동결 판(items를 가진 attempt)의 attempt_seq 오름차순 목록.
Future<List<int>> frozenAttempts(DatabaseExecutor ex, CampaignRunKey key) async {
  final rows = await ex.rawQuery(
    'SELECT DISTINCT attempt_seq FROM campaign_attempt_items WHERE run_key=? '
    'ORDER BY attempt_seq ASC',
    [key.stableId],
  );
  return [for (final r in rows) (r['attempt_seq'] as num).toInt()];
}

/// 동결 판의 항목(정렬 유지). 없으면 빈 목록.
Future<List<CampaignItem>> frozenItems(
  CampaignStore store,
  CampaignRunKey key,
  int attempt,
  DatabaseExecutor ex,
) async {
  final pages = await store.loadFrozenPages(key, attempt, ex);
  return [
    for (final page in pages)
      for (final item in page) CampaignItem.fromJson(item),
  ];
}
