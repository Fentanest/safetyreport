// M1d tx 안 fence (구현 계획 G-I4: `CampaignSender._checkpointFenced`의 공개
// 복제). 같은 술어를 reconcile 쓰기 tx마다 확인한다. lease/attempt CAS는
// UnitFence를 대신하지 않고 UnitFence는 lease/CAS를 대신하지 않는다.
library;

import 'package:sqflite/sqflite.dart';

import 'campaign_store.dart';
import '../auth/auth_commit_fence.dart' as core;
import 'reconcile_scope_fence.dart';
import 'reconcile_model.dart';
import 'run_key.dart';

enum FenceVerdict { ok, fenced, lostScope, lostOwner, terminal, noRun }

/// [scopeFence]는 context·local·work_generation·upload lease·snapshot 일치를
/// **같은 tx executor로** 읽어 판정한다(M1f ScopeFence / 제품 배선이 주입).
Future<FenceVerdict> reconcileTxFence(
  DatabaseExecutor tx, {
  required CampaignStore store,
  required core.AuthWriteContext writeContext,
  required CampaignRunKey key,
  required String leaseToken,
  required ReconcileUnitGuard guard,
  required ReconcileScopeCheck scopeFence,
  required DateTime now,
}) async {
  final run = await store.loadRun(key, tx);
  if (run == null) return FenceVerdict.noRun;
  if (run.state != CampaignStates.scheduled &&
      run.state != CampaignStates.active) {
    return FenceVerdict.terminal;
  }
  if (!await guard.valid(tx)) return FenceVerdict.fenced;
  if (!await scopeFence(tx, writeContext)) return FenceVerdict.lostScope;
  if (run.key.generation != key.generation) return FenceVerdict.lostOwner;
  if (run.leaseOwner != leaseToken ||
      run.leaseUntil == null ||
      !run.leaseUntil!.isAfter(now.toUtc())) {
    return FenceVerdict.lostOwner;
  }
  return FenceVerdict.ok;
}
