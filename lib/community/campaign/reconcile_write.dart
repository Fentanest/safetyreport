// M1d 공통 write executor (Astra `reports/auth-fence-astra.md` §4 withAuthWrite의 소비 쪽).
//
// reconcile이 community.db에 쓰는 **모든** tx(K 생성·sent 표시·정착·late/corrupt 조기 반환·
// 정지/clear·backoff·wait)는 이 한 함수의 모양을 따른다:
//   pre  : run·lease·UnitFence·ScopeFence (= [reconcileTxFence])
//   action: SQL만 (외부 세션·HTTP·MethodChannel 호출 없음)
//   post : UnitFence·ScopeFence를 **같은 executor로 다시** 확인
// pre/post 어느 쪽이든 닫혀 있으면 [WriteFenceClosed]를 던져 tx **전체를 rollback**한다
// (일부 쓰기 뒤 false를 반환해 commit하는 경로를 만들지 않는다).
library;

import 'package:sqflite/sqflite.dart';

import 'campaign_store.dart';
import '../auth/authorized_sql.dart' as auth;
import '../auth/auth_commit_fence.dart' as core;
import 'reconcile_scope_fence.dart';
import 'reconcile_fence.dart';
import 'reconcile_model.dart';
import 'run_key.dart';

class WriteFenceClosed implements Exception {
  const WriteFenceClosed(this.verdict);
  final FenceVerdict verdict;
}

/// 닫히면 [WriteFenceClosed] (이미 rollback됨). 성공하면 action 결과.
Future<T> reconcileWriteTx<T>({
  required CampaignStore store,
  required auth.UnitSqlRunner writeRunner,
  required CampaignRunKey key,
  required String leaseToken,
  required ReconcileUnitGuard guard,
  required ReconcileScopeCheck scopeFence,
  required DateTime Function() clock,
  required Future<T> Function(
    Transaction tx,
    core.AuthWriteContext wc,
    DateTime now,
  )
  action,
}) => writeRunner<T>((tx, wc) async {
  final now = clock().toUtc();
  final fv = await reconcileTxFence(
    tx,
    store: store,
    writeContext: wc,
    key: key,
    leaseToken: leaseToken,
    guard: guard,
    scopeFence: scopeFence,
    now: now,
  );
  if (fv != FenceVerdict.ok) auth.AuthSqlInvocation.deny(WriteFenceClosed(fv));
  final out = await action(tx, wc, now);
  if (!await guard.valid(tx)) {
    auth.AuthSqlInvocation.deny(const WriteFenceClosed(FenceVerdict.fenced));
  }
  if (!await scopeFence(tx, wc)) {
    auth.AuthSqlInvocation.deny(const WriteFenceClosed(FenceVerdict.lostScope));
  }
  return out;
});
