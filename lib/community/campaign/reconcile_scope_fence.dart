// M1d 제품용 ScopeFence — **소비 쪽만** (Astra 공통 세대 fence 해결안 `reports/auth-fence-astra.md`).
//
// 공통 `AuthCommitFence` 서비스(인증 권한 행·전환 producer·ticket 발급)는 sol-m3a의 공통
// 브랜치(feat/2.7.0-authfence)가 소유한다. M1d는 그 서비스를 **만들지 않고**, 해결안 §4의
// API 모양(불변 `AuthTicket`, tx 안 SQL-only `requireAuthInTx`)을 소비하는 인터페이스만 둔다.
// 공통 브랜치가 커밋되면 이 파일의 두 인터페이스를 그 타입으로 교체한다.
//
// 이 fence가 확인하는 것(전부 **같은 tx executor의 SQL만**, 외부 세션·secure storage·HTTP 0):
//  1. 공통 `requireAuthInTx`: DB UUID·auth_generation·owner·login_instance·phase=stable
//  2. **run key ↔ ticket.scopeSnapshot 결합**: key의 account·dataset·local·generation이
//     snapshot과 모두 같다(다른 물리 범위 run에 A의 현재성 증거가 통용되지 않게)
//  3. ticket의 owner == key.account (owner 귀속)
//  4. live context·local이 snapshot과 모든 필드에서 같음(exact scope)
//  5. `upload` lease가 `campaign:<token>`이고 만료 전
// run 행의 lease/상태/세대는 [reconcileTxFence]가 따로 본다.
library;

import 'package:sqflite/sqflite.dart';
import '../auth/auth_commit_fence.dart' as core;

import '../community_store.dart' show isoUtc;
import '../v3/run_identity.dart' show UploadRunSnapshot;
import 'run_key.dart';

/// 해결안 §2.2의 불변 ticket 중 M1d가 읽는 부분. 공통 모듈의 `AuthTicket`이 구현한다.
abstract interface class AuthTicketView {
  String get dbUuid;
  int get authGeneration;
  String get ownerId;
  String get loginInstance;

  /// ticket에 고정된 물리 범위(local·dataset·fingerprint·connection·grant·writer).
  UploadRunSnapshot get scopeSnapshot;
}

/// 해결안 §4 `sqlOnly requireAuthInTx(tx, ticket, writeContext)`의 소비측 모양.
/// 공통 서비스가 구현한다: 권한 행이 stable이고 ticket과 모든 필수값이 같을 때만 true.
/// 행 없음·잘못된 타입·transitioning·logged_out·reauth_required는 false(= 대기).
abstract interface class AuthTxVerifier {
  Future<void> requireAuthInTx(
    DatabaseExecutor tx,
    AuthTicketView ticket,
    core.AuthWriteContext writeContext,
  );
}

typedef ReconcileScopeCheck =
    Future<bool> Function(
      DatabaseExecutor tx,
      core.AuthWriteContext writeContext,
    );

ReconcileScopeCheck campaignProductScopeFence({
  required CampaignRunKey key,
  required AuthTicketView ticket,
  required AuthTxVerifier auth,
  required String leaseToken,
  DateTime Function()? clock,
}) {
  final now = clock ?? DateTime.now;
  final snapshot = ticket.scopeSnapshot;
  return (tx, wc) async {
    // 2·3. run key ↔ snapshot ↔ ticket 결합 (순수 비교 — 먼저 거절)
    if (key.accountId != snapshot.owner) return false;
    if (key.datasetKey != snapshot.datasetKey) return false;
    if (key.localDatasetId != snapshot.localDatasetId) return false;
    if (key.generation != snapshot.campaignGeneration) return false;
    if (ticket.ownerId != key.accountId) return false;
    // 1. 공통 인증 세대 (SQL only)
    await auth.requireAuthInTx(tx, ticket, wc);
    // 4. exact scope
    final ctxRows = await tx.query('context', where: 'id=1');
    if (ctxRows.isEmpty || ctxRows.single['state'] != 'active') return false;
    final ctx = ctxRows.single;
    final localRows = await tx.query(
      'meta',
      columns: ['value'],
      where: 'key=?',
      whereArgs: ['local_dataset_id'],
    );
    final local = localRows.isEmpty ? '' : '${localRows.single['value']}';
    if (local != snapshot.localDatasetId) return false;
    if (ctx['dataset_key'] != snapshot.datasetKey) return false;
    if (ctx['connection_id'] != snapshot.connectionId) return false;
    if (ctx['consent_grant_id'] != snapshot.consentGrantId) return false;
    if (ctx['writer_epoch'] != snapshot.writerEpoch) return false;
    if (ctx['contributor_fingerprint'] != snapshot.contributorFingerprint) {
      return false;
    }
    // 5. upload lease
    final lease = await tx.query(
      'leases',
      columns: ['owner', 'until'],
      where: 'name=?',
      whereArgs: ['upload'],
    );
    if (lease.isEmpty) return false;
    if (lease.single['owner'] != 'campaign:$leaseToken') return false;
    if ((lease.single['until'] as String?)?.compareTo(isoUtc(now().toUtc())) !=
        1) {
      return false;
    }
    return true;
  };
}
