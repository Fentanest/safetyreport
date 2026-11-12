// M1d 제품 진입 `runReconcileStep` (구현 계획 §3.1 reconcile_lane).
//
// `runCampaignLane`과 같은 형태로 session·서명·sequence를 구성하지만 M1c 파일은
// 수정하지 않는다(공개 조각만 재사용). 앱 주기→이 함수 호출 배선은 M1f 몫이다.
// UploadPause(로컬)이면 **세션 발급·store 열기 이전에** 반환한다(D54).
library;

import '../gate/status_read_cache.dart';

import 'dart:typed_data';

import 'package:community_attestation/community_attestation.dart'
    show AndroidAttestationProvider;
import 'package:http/http.dart' as http;
import 'package:sqflite/sqflite.dart' show DatabaseFactory;

import '../../services/community_auth_config.dart';
import '../../services/community_auth_service.dart';
import '../attestation/session_contract.dart' show IssuedUploadSession;
import '../community_store.dart' show CommunityStore;
import '../v3/client.dart' show OwnershipRulesV3Api, V3Api, V3Http;
import '../v3/wire.dart' show v3Hash;
import 'campaign_store.dart';
import '../auth/authorized_sql.dart' as auth;
import 'reconcile_model.dart';
import 'reconcile_rec_store.dart';
import 'reconcile_scope_fence.dart';
import 'reconcile_sender.dart';
import 'reconcile_transport.dart';
import 'run_key.dart';

Future<StepResult> runReconcileStep({
  required CampaignRunKey key,
  required CommunityStore store,
  required auth.UnitSqlRunner writeRunner,
  required int expectedAttemptSeq,
  required String leaseToken,
  required String runId,
  required bool uploadPause,
  required Future<IssuedUploadSession> Function() sessionFactory,
  required Future<Uint8List> Function(Uint8List) sign,

  /// tx 안 ScopeFence. 직접 주입하거나(M1f 등), 공통 AuthCommitFence의 [ticket]+[authVerifier]를
  /// 주면 제품 기본 구현([campaignProductScopeFence], 소비 쪽만)을 쓴다. 둘 다 없으면
  /// 시작하지 않는다(true로 열리는 fallback 없음 — 공통 서비스 공급이 없으면 대기).
  ReconcileScopeCheck? scopeFence,
  AuthTicketView? ticket,
  AuthTxVerifier? authVerifier,

  /// 호출자 current (로그인/epoch/snapshot live 동등). 생략 불가: true로 열리는
  /// fallback을 두지 않는다.
  required Future<bool> Function() current,
  ReconcileUnitGuard guard = const AlwaysValidGuard(),
  DatabaseFactory? dbFactory,
  V3Api? api,
  http.Client? httpClient,
  Future<String?> Function({String? rejected})? token,
  Future<int> Function()? sequenceAllocator,
}) async {
  // D54: 앱 UploadPause 중에는 어떤 I/O도 하지 않는다.
  if (uploadPause) return const StepWaitExternal('upload_resume');
  if (scopeFence == null && (ticket == null || authVerifier == null)) {
    throw ArgumentError('scopeFence 또는 AuthTicket+AuthTxVerifier가 필요하다');
  }
  final owned = store;
  final campaignStore = CampaignStore(owned.db, writeRunner: writeRunner);
  await writeRunner<void>((tx, wc) async {
    await campaignStore.init(tx);
    await RecStore.init(tx);
  });
  final session = await sessionFactory();
  Future<StepResult> stepWith(IssuedUploadSession session) async {
  final sessionScope = Map<String, Object?>.from(session.signingScope);
  final alloc =
      sequenceAllocator ??
      () => const AndroidAttestationProvider().nextSequence(
        v3Hash(session.sessionId),
      );
  final V3Api v3api =
      api ??
      () {
        final config = CommunityAuthConfig.fromEnvironment;
        final auth = CommunityAuthService.instance;
        return V3Http(
          statusReads: StatusReadCache.shared,
          origin: config.supabaseUrl,
          publicKey: config.publishableKey,
          client: httpClient ?? http.Client(),
          token:
              token ??
              ({String? rejected}) async => (await auth.getAccessTokenResult(
                rejected: rejected,
              )).accessToken,
          current: current,
        );
      }();
  final sender = CampaignReconcileSender(
    store: campaignStore,
    writeRunner: writeRunner,
    transport: V3HttpReconcileTransport(v3api),
    sign: (bytes) async => (await sign(Uint8List.fromList(bytes))).toList(),
    sequenceAllocator: alloc,
    scopeFence:
        scopeFence ??
        campaignProductScopeFence(
          key: key,
          ticket: ticket!,
          auth: authVerifier!,
          leaseToken: leaseToken,
        ),
    scopeCurrent: current,
    accountControlPin: v3api is OwnershipRulesV3Api
        ? (v3api as OwnershipRulesV3Api).signingPin
        : null,
    notePreparation: v3api is OwnershipRulesV3Api
        ? (v3api as OwnershipRulesV3Api).notePreparation
        : null,
  );
  return sender.step(
    key: key,
    expectedAttemptSeq: expectedAttemptSeq,
    leaseToken: leaseToken,
    runId: runId,
    sessionScope: sessionScope,
    uploadPause: uploadPause,
    guard: guard,
  );
  }
  final result = await stepWith(session);
  if (result is StepNotReady && result.reason == 'session_renewal' && await current()) {
    final renewed = await sessionFactory();
    if (renewed.sessionId != session.sessionId) return stepWith(renewed);
  }
  return result;
}
