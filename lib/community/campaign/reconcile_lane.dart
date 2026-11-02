// M1d 제품 진입 `runReconcileStep` (구현 계획 §3.1 reconcile_lane).
//
// `runCampaignLane`과 같은 형태로 session·서명·sequence를 구성하지만 M1c 파일은
// 수정하지 않는다(공개 조각만 재사용). 앱 주기→이 함수 호출 배선은 M1f 몫이다.
// UploadPause(로컬)이면 **세션 발급·store 열기 이전에** 반환한다(D54).
library;

import 'dart:typed_data';

import 'package:community_attestation/community_attestation.dart'
    show AndroidAttestationProvider;
import 'package:http/http.dart' as http;
import 'package:sqflite/sqflite.dart' show DatabaseExecutor, DatabaseFactory;

import '../../services/community_auth_config.dart';
import '../../services/community_auth_service.dart';
import '../attestation/session_contract.dart' show IssuedUploadSession;
import '../community_store.dart' show CommunityStore;
import '../v3/client.dart' show V3Api, V3Http;
import '../v3/wire.dart' show v3Hash;
import 'campaign_store.dart';
import 'reconcile_model.dart';
import 'reconcile_rec_store.dart';
import 'reconcile_sender.dart';
import 'reconcile_transport.dart';
import 'run_key.dart';

Future<StepResult> runReconcileStep({
  required CampaignRunKey key,
  required int expectedAttemptSeq,
  required String leaseToken,
  required String runId,
  required bool uploadPause,
  required Future<IssuedUploadSession> Function() sessionFactory,
  required Future<Uint8List> Function(Uint8List) sign,

  /// tx 안 ScopeFence (M1f ScopeSnapshot 일치·work_generation 등). 생략 불가.
  required Future<bool> Function(DatabaseExecutor tx) scopeFence,

  /// 호출자 current (로그인/epoch/snapshot live 동등). 생략 불가: true로 열리는
  /// fallback을 두지 않는다.
  required Future<bool> Function() current,
  ReconcileUnitGuard guard = const AlwaysValidGuard(),
  CommunityStore? store,
  DatabaseFactory? dbFactory,
  V3Api? api,
  http.Client? httpClient,
  Future<String?> Function({String? rejected})? token,
  Future<int> Function()? sequenceAllocator,
}) async {
  // D54: 앱 UploadPause 중에는 어떤 I/O도 하지 않는다.
  if (uploadPause) return const StepWaitExternal('upload_resume');
  final owned = store ?? await CommunityStore.open(factory: dbFactory);
  final campaignStore = CampaignStore(owned.db);
  await campaignStore.init();
  await RecStore.init(owned.db);
  final session = await sessionFactory();
  final sessionScope = Map<String, Object?>.from(session.signingScope);
  final alloc = sequenceAllocator ??
      () => const AndroidAttestationProvider().nextSequence(v3Hash(session.sessionId));
  final V3Api v3api = api ??
      () {
        final config = CommunityAuthConfig.fromEnvironment;
        final auth = CommunityAuthService.instance;
        return V3Http(
          origin: config.supabaseUrl,
          publicKey: config.publishableKey,
          client: httpClient ?? http.Client(),
          token: token ??
              ({String? rejected}) async =>
                  (await auth.getAccessTokenResult(rejected: rejected)).accessToken,
          current: current,
        );
      }();
  final sender = CampaignReconcileSender(
    store: campaignStore,
    transport: V3HttpReconcileTransport(v3api),
    sign: (bytes) async => (await sign(Uint8List.fromList(bytes))).toList(),
    sequenceAllocator: alloc,
    scopeFence: scopeFence,
    scopeCurrent: current,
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
