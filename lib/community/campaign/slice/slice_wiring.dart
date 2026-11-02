// 앱 배선 진입점 (v7 §A-3). 호출처(포그라운드 훅·headless·주기 작업)는 `runSliceFromTrigger`를 부른다.
//
// 기본값은 **비활성**이다: native 채널(campaign_control_v1)과 유닛 등록이 갖춰진 릴리스에서만
// `CampaignSliceWiring.enabled = true`로 켠다 (M2와 같은 릴리스, D30). 꺼져 있으면 아무 일도 하지
// 않고 기존 동작을 바꾸지 않는다.
library;

import 'package:flutter/services.dart';

import '../../community_store.dart';
import '../../catchup/auth_fence_port.dart';
import '../../consent_catchup.dart';
import '../control/control_channel.dart';
import 'slice_units.dart';
import 'slice_runner.dart';

class CampaignSliceWiring {
  static bool enabled = false;

  /// 소유 단위가 등록하는 유닛(M2 `M2Unit`, M1c lane, M1d, M1e, GC). 순서는 runner가 정한다.
  static final List<SliceUnit> units = [];

  /// 시험·교체용. null이면 실제 MethodChannel.
  static ControlInvoker? invoker;

  /// `meta.db_incarnation`: DB 생성/도입 transaction에서 한 번 만든다 (정본 §1.3).
  /// 이미 있으면 그대로 읽는다. 참가자는 새 DB를 따라 자동으로 바꾸지 않는다.
  static Future<String> ensureDbIncarnation(CommunityStore store) =>
      store.transaction((tx) async {
        final cur = await store.meta('db_incarnation', tx);
        if (cur != null && cur.isNotEmpty) return cur;
        final id = newUuidV4();
        await store.setMeta('db_incarnation', id, tx);
        return id;
      });

  /// 정상 경로의 읽기 전용 조회: 없으면 null (생성하지 않는다).
  static Future<String?> readDbIncarnation(CommunityStore store) =>
      store.transaction((tx) async {
        final cur = await store.meta('db_incarnation', tx);
        return cur == null || cur.isEmpty ? null : cur;
      });

  /// 이 저장소가 직접 연결하는 유닛: U-M2. 나머지 다섯은 소유 단위(M1c·M1d·M1e)가
  /// [units]에 등록한다(등록이 없으면 그 유닛은 이번 slice에서 실행되지 않는다).
  static List<SliceUnit> defaultUnits(
    CommunityStore store, {
    Future<bool> Function()? verify,
  }) {
    final catchup = ConsentCatchup(store);
    return [
      NetworkGatedUnit(M2Unit(
        engine: catchup.engine(),
        protocol: () async => ConsentCatchup.protocolResolver == null
            ? CatchupProtocol.v2
            : await ConsentCatchup.protocolResolver!(store),
        directive: () async => ConsentCatchup.directiveProvider == null
            ? null
            : await ConsentCatchup.directiveProvider!(store),
        verify: verify ?? () async => true,
      )),
    ];
  }

  /// trigger: foreground | resume | periodic | wake. 켜져 있지 않거나 native가 없으면 no-op.
  static Future<SliceResult?> runSliceFromTrigger(
    CommunityStore store,
    String trigger, {
    String? claimedHandle,
    Future<bool> Function()? verify,
    Future<bool> Function()? networkAllowed,
  }) async {
    if (!enabled) return null;
    final client = CampaignControlClient(
      invoker ?? methodChannelInvoker(),
      newRequestId: newUuidV4,
    );
    try {
      return await CampaignSliceRunner(
        client: client,
        units: units.isNotEmpty ? List.of(units) : defaultUnits(store, verify: verify),
        dbUuid: () => ensureDbIncarnation(store),
        bootstrapDb: () => ensureDbIncarnation(store),
        localDbUuid: () => readDbIncarnation(store),
        wallMs: () => DateTime.now().millisecondsSinceEpoch,
        newId: newUuidV4,
        // 공통 인증 세대(sol-m3a) 미공급이면 slice는 쓰기 전에 auth_fence_unavailable로 대기한다.
        networkAllowed: networkAllowed,
        authFence: ConsentCatchup.authFence ?? const UnavailableAuthFence(),
        sessionReader:
            ConsentCatchup.authSessionReader ?? const UnavailableAuthSessionReader(),
      ).runSlice(trigger, claimedHandle: claimedHandle);
    } on MissingPluginException {
      return null; // native 채널 없음: 기존 동작 유지
    }
  }

  /// 옛 token·legacy 예약: engine body 없이 재평가만 요청한다 (업무 DB 접근 없음).
  static Future<void> requestEvaluationOnly(CommunityStore store) async {
    if (!enabled) return;
    final client = CampaignControlClient(
      invoker ?? methodChannelInvoker(),
      newRequestId: newUuidV4,
    );
    try {
      final db = await readDbIncarnation(store);
      if (db == null) return;
      await client.requestEvaluation(dbUuid: db, eventId: newUuidV4());
    } on MissingPluginException {
      return;
    } on ControlError {
      return;
    }
  }
}
