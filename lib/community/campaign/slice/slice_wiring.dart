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
import '../control/ownership.dart';
import 'slice_units.dart';
import 'slice_runner.dart';
import 'slice_auth_services.dart';
import 'slice_unit_registry.dart';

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

  /// 여섯 실제 owner 진입점. 등록 시 I/O 없이 준비할 descriptor만 만든다.
  static List<SliceUnit> defaultUnits(
    CommunityStore store, {
    Future<bool> Function()? verify,
    SliceAuthServices? authServices,
  }) {
    final catchup = ConsentCatchup(
      store,
      authority: authServices?.authority,
      reader: authServices?.sessionReader,
    );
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
      ...SliceUnitRegistry.product(store, verify: verify,
          sessionReader: authServices?.sessionReader).units(),
    ];
  }

  /// trigger: foreground | resume | periodic | wake. 켜져 있지 않거나 native가 없으면 no-op.
  /// 이미 열린 [store]를 쓰는 호출(포그라운드·시험)용이다.
  static Future<SliceResult?> runSliceFromTrigger(
    CommunityStore store,
    String trigger, {
    String? claimedHandle,
    Future<bool> Function()? verify,
    Future<bool> Function()? networkAllowed,
  }) => runSliceLazy(
    () async => store,
    trigger,
    claimedHandle: claimedHandle,
    verify: verify,
    networkAllowed: networkAllowed,
  );

  /// 업무 store를 **입장(Running) 뒤에** 열어야 하는 호출(headless wake)용이다 (R2-P2-A).
  /// [openStore]는 native status·driver 입장이 끝난 뒤에만 불린다.
  static Future<SliceResult?> runSliceLazy(
    Future<CommunityStore?> Function() openStore,
    String trigger, {
    String? claimedHandle,
    WorkerSession? session,
    Future<bool> Function()? verify,
    Future<bool> Function()? networkAllowed,
  }) async {
    if (!enabled) return null;
    final client = CampaignControlClient(
      invoker ?? methodChannelInvoker(),
      newRequestId: newUuidV4,
    );
    CommunityStore? opened;
    Future<CommunityStore?> store() async => opened ??= await openStore();
    SliceAuthServices? resolved;
    Future<SliceAuthServices> services() async {
      if (resolved != null) return resolved!;
      final s = await store();
      if (s == null) throw const AuthUnavailable('store_unavailable');
      final uuid = await readDbIncarnation(s);
      if (uuid == null) {
        throw const AuthUnavailable('db_incarnation_unavailable');
      }
      return resolved = SliceAuthServices.resolve(
        store: s,
        dbUuid: uuid,
        factory: ConsentCatchup.authFenceFactory,
        reader: ConsentCatchup.authSessionReader,
      );
    }

    try {
      return await CampaignSliceRunner(
        client: client,
        units: const [],
        unitsBuilder: () async {
          if (units.isNotEmpty) return List.of(units);
          final s = await store();
          if (s == null) throw StateError('store_unavailable');
          return defaultUnits(
            s,
            verify: verify,
            authServices: await services(),
          );
        },
        dbUuid: () async => throw StateError('unused'),
        localDbUuid: () async {
          final s = await store();
          return s == null ? null : readDbIncarnation(s);
        },
        wallMs: () => DateTime.now().millisecondsSinceEpoch,
        newId: newUuidV4,
        // 공통 인증 세대(sol-m3a) 미공급이면 slice는 쓰기 전에 auth_fence_unavailable로 대기한다.
        networkAllowed: networkAllowed,
        authServicesBuilder: services,
      ).runSlice(trigger, claimedHandle: claimedHandle, session: session);
    } on MissingPluginException {
      return null; // native 채널 없음: 기존 동작 유지
    }
  }

  /// 최초 부팅 bootstrap 전용 (body 권한 없음). capability를 받은 경우에만 [openStore]를 부른다.
  static Future<SliceResult?> runBootstrapOnly(
    Future<CommunityStore?> Function() openStore, {
    WorkerSession? session,
  }) async {
    if (!enabled) return null;
    final client = CampaignControlClient(
      invoker ?? methodChannelInvoker(),
      newRequestId: newUuidV4,
    );
    try {
      return await CampaignSliceRunner(
        client: client,
        units: const [],
        dbUuid: () async => throw StateError('unused'),
        bootstrapDb: () async {
          final s = await openStore();
          if (s == null) throw StateError('store_unavailable');
          return ensureDbIncarnation(s);
        },
        wallMs: () => DateTime.now().millisecondsSinceEpoch,
        newId: newUuidV4,
      ).runBootstrap(session: session);
    } on MissingPluginException {
      return null;
    }
  }

  /// 옛 token·legacy 예약: engine body 없이 재평가만 요청한다. **업무 DB를 열지 않는다** —
  /// native 정본(status)의 bound DB identity로만 요청한다.
  static Future<void> requestEvaluationOnly() async {
    if (!enabled) return;
    final client = CampaignControlClient(
      invoker ?? methodChannelInvoker(),
      newRequestId: newUuidV4,
    );
    try {
      final st = await client.status();
      final db = st.data['boundDbUuid'] as String?;
      if (db == null) return;
      await client.requestEvaluation(dbUuid: db, eventId: newUuidV4());
    } on MissingPluginException {
      return;
    } on ControlError {
      return;
    }
  }
}
