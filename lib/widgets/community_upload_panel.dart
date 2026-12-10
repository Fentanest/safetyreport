import '../services/app_platform_capabilities.dart';
import '../community/attestation/attestation_issue.dart';
import '../services/community_auth_service.dart';
import '../community/sharing_restart_service.dart';
import '../community/sharing_restart_state.dart';
import '../community/sharing/sharing_status.dart';
import '../community/sharing/sharing_assembly.dart' show SharingScope;
import '../community/diagnostics/runtime_diagnostics.dart';
import '../community/community_assembly.dart';
import '../community/gate/community_gate.dart';
import '../providers/report_provider.dart';
import 'package:provider/provider.dart';
import 'ownership_upload_card.dart';
import 'battery_optimization_guide.dart';
import '../community/deletion_retry.dart' show deletionUploadStoppedText;
import 'deletion_retry_notice.dart';
import 'sharing_restart_notice.dart';
import 'writer_reconnect_notice.dart';
import '../community/v3/legacy_outbox.dart';
import 'dart:async';
import '../community/raw_backfill_runtime.dart';
import '../community/raw_backfill.dart' show isWaitingBackfillHoldCode;
import '../community/v3/normal_backlog.dart' show NormalUploadBacklogCancelled;
import '../community/upload/upload_controller.dart'
    show CommunityUploadController;
import '../services/standalone_auto_sync_service.dart';
import '../services/sync_engine.dart';
// 지도 탭 공유 업로드 패널 (plan-final §8.4).
//
// PC 와 같은 문구·상태. 필터 바 아래 접이식 카드로 두고 지도 컨트롤·FAB 과
// 겹치지 않게 한다. 라이트·다크는 Theme colorScheme, 스크린리더 라벨·live region.
//
// Client 모드: `업로드는 연결된 서버가 수행합니다` + 서버 상태/실행.
// 서버 경로 상수는 T5 가 server_contract.dart 에 추가하므로 여기서는 두지 않고,
// [CommunityServerUploadClient] 로 주입받는다 (테스트는 가짜, T5 병합 후 연결).
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../community/community_wiring.dart';
import '../navigation/app_routes.dart';

import '../../models/app_mode.dart';
import '../../services/app_prefs_keys.dart';
import '../community/upload/community_uploader.dart';
import '../community/upload/upload_defaults.dart';

/// Client 모드 서버 업로드 상태 (T5 가 server_contract.dart 로 구현해 주입).
class CommunityServerUploadState {
  const CommunityServerUploadState({this.statusText, this.pending});
  final String? statusText;
  final int? pending;
}

abstract class CommunityServerUploadClient {
  Future<CommunityServerUploadState?> status();
  Future<void> run();
}

class CommunityPanelData {
  const CommunityPanelData({
    required this.clientMode,
    this.rawBackfill,
    this.pending = 0,
    this.countsAreReports = true,
    this.blocked = 0,
    this.storageUnconfirmed = 0,
    this.blockedReasons = const {},
    this.deadLetter = 0,
    this.lastResult,
    this.lastFinishedAt,
    this.reshareCandidates = 0,
    this.lastProjection,
    this.serverState,
    this.error,
    this.authRequired = 0,
    this.quarantined = 0,
    this.stored = 0,
    this.published = 0,
    this.oldestUnsentAt,
    this.nextRetryAt,
    this.lastCentralAckAt,
    this.lastCentralAckUnknown = false,
    this.unreadSources = 0,
    this.legacy = const LegacySummary(),
    this.controlState = 'ready',
    this.controlUntil,
    this.controlReason,
    this.lastRequest,
    this.isV3 = false,
    this.normalUploadRunning = false,
    this.normalNextRetryAt,
    this.receiptCheckAt,
    this.receiptWaitingCount = 0,
    this.serverProcessing = 0,
    this.attestationIssue,
    this.hasSyncHistory = true,
  });

  final bool clientMode;
  final Map<String, dynamic>? rawBackfill;
  final int pending;
  final bool countsAreReports;
  final int blocked;
  final int storageUnconfirmed;
  final Map<String, int> blockedReasons;
  final int deadLetter;
  final String? lastResult;
  final String? lastFinishedAt;
  final int reshareCandidates;
  final String? lastProjection;
  final CommunityServerUploadState? serverState;
  final String? error;
  final int authRequired;
  final int quarantined;
  final int stored;
  final int published;

  /// UTC ISO 시각(표시할 때 한국 시간으로).
  final String? oldestUnsentAt;
  final String? nextRetryAt;
  final String? lastCentralAckAt;

  /// 저장 건수는 있는데 확인 시각을 모를 때(이전 버전 기록) true.
  final bool lastCentralAckUnknown;

  /// 읽지 못한 원문(source) 수(v3 소진 진단).
  final int unreadSources;
  final LegacySummary legacy;
  final String controlState;
  final String? controlUntil;
  final String? controlReason;
  final String? lastRequest;

  /// 일반 전송(자동·수동 보내기)이 V3 경로인지. 백엔드 연결 전에는 기본값(false).
  final bool isV3;

  /// 자동·일반 전송이 지금 실제로 진행 중인지.
  final bool normalUploadRunning;

  /// 일반 전송의 실제 다음 보내기 예정 시각(UTC ISO). 없으면 확정 정지 또는 무예정.
  final String? normalNextRetryAt;

  /// 이미 보낸 신고의 저장 확인 예정 시각(UTC ISO).
  final String? receiptCheckAt;

  /// 이미 보낸 신고 중 저장 확인을 기다리는 건수.
  final int receiptWaitingCount, serverProcessing;
  final AttestationIssue? attestationIssue;

  /// 이 기기에서 동기화(신고 불러오기)를 한 번이라도 마쳤는지. 새 설치에서 지도
  /// 공유 카드가 "먼저 동기화하라"고 안내할 때만 false 다(기본값은 기존 화면 호환).
  final bool hasSyncHistory;
}

/// 화면 숨김·위젯 해제로 진행 중 조회를 끝내기 전에 멈췄다. 호스트가 조용히 무시한다.
class PanelLoadCancelled implements Exception {
  const PanelLoadCancelled();
}

/// 일반 전송이 확정 정지된 결과(다시 시도 예정이 없으면 멈춤으로 본다).
const _definiteStopResults = {
  'needs_consent',
  'consent_required',
  'writer_superseded',
  'ownership_blocked',
  'blocked_gate',
  'offline',
  'failed',
};

/// 잠시 뒤 다시 시도하는 일시 대기 결과.
const _transientResults = {
  'busy_other_run',
  'cooldown',
  'deferred',
  'not_due',
  'more_pending',
};

/// 기록된 최근 활동 시각(못 보낸 첫 신고·마지막 완료·마지막 저장 확인) 중 가장 최근.
DateTime? _latestPanelActivity(CommunityPanelData data) {
  DateTime? latest;
  for (final raw in [
    data.oldestUnsentAt,
    data.lastFinishedAt,
    data.lastCentralAckAt,
  ]) {
    if (raw == null) continue;
    final parsed = DateTime.tryParse(raw)?.toUtc();
    if (parsed == null) continue;
    if (latest == null || parsed.isAfter(latest)) latest = parsed;
  }
  return latest;
}

/// 오래 멈춤: 보낼 신고가 있는데 활성 전송이 아니고 확정 정지·일시 대기가 아니며,
/// 기록된 최근 활동이 15분 이상 없다.
bool _panelStalled(CommunityPanelData data, DateTime nowUtc) {
  if (data.pending <= 0 || data.normalNextRetryAt != null) return false;
  if (data.controlState == 'cooling_down') return false;
  if (_definiteStopResults.contains(data.lastResult)) return false;
  if (_transientResults.contains(data.lastResult)) return false;
  final latest = _latestPanelActivity(data);
  if (latest == null) return false;
  return nowUtc.difference(latest) >= const Duration(minutes: 15);
}

/// 패널 데이터 로드 (게이트 불필요 — 로컬 개수만 읽는다).
Future<CommunityPanelData> loadCommunityPanelData({
  CommunityServerUploadClient? serverClient,
  SharingStatusService? sharing,
  bool Function()? isCancelled,
  bool includeAttestationIssue = false,
  CommunityUploader? uploaderForTest,
  Future<String?> Function()? lastSyncTime,
}) async {
  void checkCancelled() {
    if (isCancelled?.call() == true) throw const PanelLoadCancelled();
  }
  Future<T> read<T>(UploadStep phase, Future<T> Function() action) async {
    checkCancelled();
    final result = await RuntimeDiagnostics.uploadStep(phase, action);
    checkCancelled();
    return result;
  }

  try {
    final prefs = await read(UploadStep.panelPreferences, () async {
      final prefs = await SharedPreferences.getInstance();
      checkCancelled();
      await prefs.reload();
      return prefs;
    });
    final mode = AppModeX.fromString(prefs.getString(AppPrefsKeys.appMode));
    if (mode != AppMode.standalone) {
      CommunityServerUploadState? serverState;
      try {
        serverState = await serverClient?.status();
      } catch (_) {
        serverState = null;
      }
      checkCancelled();
      return CommunityPanelData(clientMode: true, serverState: serverState);
    }
    // 첫 설치(동기화 기록 없음)에서만 지도 공유 카드가 동기화 선행 안내를 보인다.
    // 읽기 실패는 오탐을 막기 위해 기록 있음(true)으로 둔다.
    var hasSyncHistory = true;
    try {
      final syncTime = await read(
        UploadStep.panelPreferences,
        () => (lastSyncTime ?? SyncEngine.getLastSyncTime)(),
      );
      hasSyncHistory = syncTime != null && syncTime.isNotEmpty;
    } on PanelLoadCancelled {
      rethrow;
    } catch (_) {
      hasSyncHistory = true;
    }
    checkCancelled();
    final uploader = await read(
      UploadStep.panelBuildUploader,
      () async =>
          uploaderForTest ??
          await buildDefaultUploader(
            gate: CommunityWiring.gateCheck(),
            sharing: sharing,
          ),
    );
    final UploadStatus status;
    try {
      status = await uploader.uploadStatus(
        isCancelled: isCancelled,
        includeAttestationIssue: includeAttestationIssue,
      );
    } on NormalUploadBacklogCancelled {
      throw const PanelLoadCancelled();
    }
    final backfill = await read(
      UploadStep.panelBackfill,
      () => RawBackfillRuntime.status(null, true),
    );
    return CommunityPanelData(
      clientMode: false,
      rawBackfill: backfill,
      pending: status.pending,
      countsAreReports: status.countsAreReports,
      blocked: status.blocked,
      storageUnconfirmed: status.storageUnconfirmed,
      blockedReasons: status.blockedReasons,
      deadLetter: status.deadLetter,
      lastResult: status.lastResult,
      lastFinishedAt: status.lastFinishedAt,
      // TODO: Restore candidate loading only with an explicit reshare UI.
      lastProjection: status.lastProjection,
      authRequired: status.authRequired,
      quarantined: status.quarantined,
      stored: status.stored,
      published: status.published,
      oldestUnsentAt: status.oldestUnsentAt,
      nextRetryAt: status.nextRetryAt,
      lastCentralAckAt: status.lastCentralAckAt,
      lastCentralAckUnknown: status.lastCentralAckUnknown,
      unreadSources: status.unreadSources,
      legacy: status.legacy,
      controlState: status.controlState,
      controlUntil: status.controlUntil,
      controlReason: status.controlReason,
      lastRequest: status.lastRequest,
      isV3: status.isV3,
      normalUploadRunning: status.normalUploadRunning,
      normalNextRetryAt: status.normalNextRetryAt,
      receiptCheckAt: status.receiptCheckAt,
      receiptWaitingCount: status.receiptWaitingCount,
      serverProcessing: status.serverProcessing,
      attestationIssue: status.attestationIssue,
      hasSyncHistory: hasSyncHistory,
    );
  } on PanelLoadCancelled {
    rethrow;
  } catch (e) {
    return CommunityPanelData(clientMode: false, error: '$e');
  }
}

/// 수동 업로드 → 사용자 문구(PC 지도 패널과 같은 문구).
Future<String> runCommunityUploadNow({SharingStatusService? sharing}) async {
  final uploader = await buildDefaultUploader(
    gate: CommunityWiring.gateCheck(),
    sharing: sharing,
  );
  return uploadRunMessage(await uploader.requestCommunityUpload('manual'));
}

Future<String> runCommunityReshareNow({SharingStatusService? sharing}) async {
  final uploader = await buildDefaultUploader(
    gate: CommunityWiring.gateCheck(),
    sharing: sharing,
  );
  return uploadRunMessage(await uploader.requestReshare());
}

String uploadRunMessage(UploadRunResult result) {
  // 삭제 대기 표시로 막혔다(업로드 실행이 다른 막음보다 먼저 이것을 본다 — 앱 모드·데모
  // 다음): 연결 문제처럼 보이지 않게 그 사실만 말한다(D309 후속).
  if (result.errorCode == 'deletion_cleanup_pending') {
    return deletionUploadStoppedText;
  }
  final schemaPartial =
      result.result == 'partial' && result.errorCode == 'schema_invalid';
  var text = schemaPartial
      ? '일부 신고의 자료 형식을 확인하지 못했어요.'
      : runMessage(result.result);
  final superseded = result.counts['superseded'] ?? 0;
  if (superseded > 0 && result.result != 'server_superseded') {
    text += ' · 더 최신 자료가 있어 $superseded건을 건너뛰었어요';
  }
  final unconfirmed = result.counts['ownership_unconfirmed'] ?? 0;
  if (unconfirmed > 0 && !const {'ownership_unconfirmed', 'ownership_blocked'}.contains(result.result)) {
    text += ' · 저장 여부 확인 필요 $unconfirmed건';
  }
  if (result.result == 'cooldown' && result.nextAttemptAt != null) {
    text += ' (${kstLabel(result.nextAttemptAt)}까지)';
  }
  if (!schemaPartial &&
      result.errorCode != null &&
      result.result != 'sent' &&
      result.result != 'no_pending') {
    text += ' · ${uploadErrorText(result.errorCode)}';
  }
  return text;
}

/// UTC ISO → 한국 시간 'YYYY-MM-DD HH:mm'. 읽을 수 없으면 원문.
String kstLabel(String? iso) {
  if (iso == null) return '';
  final t = DateTime.tryParse(iso);
  if (t == null) return iso;
  final k = t.toUtc().add(const Duration(hours: 9));
  String two(int v) => v.toString().padLeft(2, '0');
  return '${k.year}-${two(k.month)}-${two(k.day)} ${two(k.hour)}:${two(k.minute)}';
}

/// 확인된 코드만 사람이 읽는 말로(원인을 추정하지 않는다 — PC ERROR_TEXT 와 같음).
String uploadErrorText(String? code) {
  if (code == null || code.isEmpty) return '';
  const known = {
    'writer_superseded': '이 휴대폰에서 다시 연결해 주세요',
    'connection_superseded': '이 휴대폰에서 다시 연결해 주세요',
    'blocked:writer_superseded': '다른 휴대폰에서 공유 중이라 멈췄어요',
    'ownership_blocked': '공유가 보류됐어요. 운영자에게 문의해 주세요.',
    'ownership_review': '서버에 백업으로만 보관하고 지도에는 공개하지 않아요',
    'policy_or_quality': '서버에 백업으로만 보관하고 지도에는 공개하지 않아요',
    'not_completed': '서버에 백업으로만 보관하고 지도에는 공개하지 않아요',
    'ownership_excluded': '운영자 확인으로 공유에서 뺐어요',
    'rate_limited': '요청이 많아 서버가 잠시 기다려 달라고 했어요(429)',
    'busy': '서버가 붐벼요(503)',
    'service_unavailable': '서비스가 잠시 멈췄어요(503)',
    'server_error': '서버에 일시적인 오류가 있어요(500)',
    'offline': '네트워크에 연결하지 못했어요',
    'invalid_ack': '서버 응답이 올바르지 않아요',
    'ack_missing': '서버 응답 일부가 빠졌어요',
    'schema_invalid': '신고 자료 형식을 확인하지 못했어요',
    'auth_unavailable': '로그인 서버에 연결하지 못했어요',
    'blocked:cross_account_mismatch': '다른 계정의 같은 신고와 처리상태 외 내용이 달라 옮길 수 없어요',
    'blocked:report_identity_mismatch':
        '같은 신고인데 신고번호가 서로 다르거나, 이전 계정 기록에 신고번호가 없어 옮길 수 없어요',
    'blocked:ambiguous_existing_owners': '기존에 올린 계정이 여러 개라 자동으로 옮길 수 없어요',
  };
  final hit = known[code];
  if (hit != null) return hit;
  final http = RegExp(r'^http_(\d{3})$').firstMatch(code);
  if (http != null) return '서버에 일시적인 오류가 있어요(HTTP ${http.group(1)})';
  return '공유 상태를 확인하지 못했어요. 잠시 뒤 다시 시도해 주세요.';
}

/// 공유 카드가 쓰는 공유 판정. 비어 있을 수 없다(검수 2회차 P3): 이 isolate에 판정
/// 서비스가 없으면 사유를 가진 값을 넘겨, 카드가 버튼을 조용히 막지 않고 사유를 보인다.
sealed class UploadPanelSharing {
  const UploadPanelSharing();

  /// 이 isolate에 설치된 판정 서비스. 없으면(앱 시작 때 공유 저장소를 열지 못함) 사유 값.
  factory UploadPanelSharing.installed() {
    final service = SharingScope.service;
    return service == null
        ? const UploadPanelSharingUnavailable()
        : UploadPanelSharingReady(service);
  }
}

final class UploadPanelSharingReady extends UploadPanelSharing {
  const UploadPanelSharingReady(this.service);
  final SharingStatusService service;
}

/// 판정 서비스가 설치되지 않았다(앱 시작 때 공용 저장소를 열지 못함). '다시 보내기'를 누르면
/// 앱 안에서 저장소를 다시 열어 시작과 같은 조립을 하고 이어서 보낸다(검수 3회차 P2).
final class UploadPanelSharingUnavailable extends UploadPanelSharing {
  const UploadPanelSharingUnavailable();
}

/// 필터 바 아래에 두는 접이식 카드 호스트 (스스로 로드·새로고침).
class CommunityUploadPanelHost extends StatefulWidget {
  const CommunityUploadPanelHost({
    super.key,
    this.serverClient,
    required this.sharing,
    this.loader = loadCommunityPanelData,
    this.cancellableLoader,
    this.recover,
    this.restart,
    this.showAttestationIssue = false,
  });

  /// D274 공유 새로 시작. 비우면 제품 서비스([SharingRestartService.instance]). 시험이 넣는다.
  final SharingRestartService? restart;

  final CommunityServerUploadClient? serverClient;
  final bool showAttestationIssue;
  final UploadPanelSharing sharing;

  /// 앱 안 회복. 비우면 제품 회복([CommunityAssembly.recoverInApp] — 앱의 게이트·공유 작업
  /// 시작을 쓴다). 시험은 이 인자로 회복 결과를 넣는다.
  final Future<CommunityRecovery> Function(BuildContext context)? recover;
  final Future<CommunityPanelData> Function({
    CommunityServerUploadClient? serverClient,
  })
  loader;

  /// 취소 토큰을 받는 조회. 백엔드 연결·위젯 시험에서 진행 중 조회 취소를 직접
  /// 전달·검증한다. 비우면 기존 [loader]를 쓴다(호환 유지).
  final Future<CommunityPanelData> Function({
    CommunityServerUploadClient? serverClient,
    bool Function()? isCancelled,
  })?
  cancellableLoader;

  @override
  State<CommunityUploadPanelHost> createState() =>
      _CommunityUploadPanelHostState();
}

class _CommunityUploadPanelHostState extends State<CommunityUploadPanelHost>
    with WidgetsBindingObserver {
  // The map and standalone upload screen share one foreground SQLite reader.
  static Future<void>? _activeRead;
  CommunityPanelData? _data;
  var _running = false;
  var _setupRestartConfirming = false;
  String? _notice;
  Timer? _refresh;
  bool _signalQueued = false;

  /// 단일 진행 조회: true면 조회가 실행 중이다. 실행 중 온 요청은 [_reloadQueued]에 둔다.
  var _loading = false;
  var _reloadQueued = false;

  /// 조회 식별자. 숨김·해제로 취소된 조회는 [_cancelledLoads]에 남아 뒤늦게 돌아와도
  /// setState·타이머 재예약을 하지 않는다.
  var _loadSeq = 0;
  final _cancelledLoads = <int>{};

  /// 화면이 보이는지. 숨김(TickerMode 끔·백그라운드) 동안에는 자동 갱신을 돌리지 않는다.
  var _visible = false;
  var _tickerEnabled = false;
  AppLifecycleState? _lifecycle;
  late final _attestationAuth = CommunityAuthService.instance.state;
  CommunityGate? _attestationGate;
  var _attestationRevision = 0;
  var _loadedAttestationRevision = -1;

  SharingRestartService get _restart =>
      widget.restart ?? SharingRestartService.instance;

  @override
  void initState() {
    super.initState();
    _lifecycle = WidgetsBinding.instance.lifecycleState;
    WidgetsBinding.instance.addObserver(this);
    _restart.loadStartup();
    RawBackfillRuntime.changed.addListener(_onBackfillChanged);
    if (widget.showAttestationIssue) {
      AttestationIssueStore.addUploadViewListener(_onAttestationChanged);
      _attestationAuth.addListener(_onAttestationChanged);
      // 시작 때 위젯이 게이트 연결(wire)보다 먼저 그려져도, 게이트가 붙는 순간
      // 그 게이트를 구독해 최신 상태를 다시 읽는다(이슈 165).
      CommunityWiring.installedGate.addListener(_syncAttestationGate);
      _syncAttestationGate(notify: false);
    }
    CommunityUploadController.instance.stateChanges.addListener(
      _onUploadStateChanged,
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    RawBackfillRuntime.changed.removeListener(_onBackfillChanged);
    if (widget.showAttestationIssue) {
      AttestationIssueStore.removeUploadViewListener(_onAttestationChanged);
      _attestationAuth.removeListener(_onAttestationChanged);
      CommunityWiring.installedGate.removeListener(_syncAttestationGate);
      _attestationGate?.removeListener(_onAttestationChanged);
      _attestationGate = null;
    }
    CommunityUploadController.instance.stateChanges.removeListener(
      _onUploadStateChanged,
    );
    _refresh?.cancel();
    _refresh = null;
    if (_loading) _cancelledLoads.add(_loadSeq);
    _reloadQueued = false;
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _tickerEnabled = TickerMode.valuesOf(context).enabled;
    _updateVisibility();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _lifecycle = state;
    _updateVisibility();
  }

  void _updateVisibility() {
    final visible = _tickerEnabled &&
        _lifecycle != AppLifecycleState.paused &&
        _lifecycle != AppLifecycleState.hidden;
    if (visible == _visible) return;
    if (visible) {
      _visible = true;
      _requestReload();
    } else {
      _hide();
    }
  }

  /// 화면이 가려졌다: 예약 타이머를 멈추고 진행 중 조회에 취소 표시를 남긴다.
  void _hide() {
    _visible = false;
    _attestationRevision++;
    _signalQueued = false;
    _refresh?.cancel();
    _refresh = null;
    if (_loading) _cancelledLoads.add(_loadSeq);
    _reloadQueued = false;
  }

  /// A marker change reloads the card (event based); there is no fixed-rate polling.
  void _onBackfillChanged() {
    if (!mounted || !_visible) return;
    _noteExternalChange();
  }

  /// 업로드 제어기 상태가 바뀌면 겹침 없이 갱신한다. 숨김 중에는 조회하지 않는다.
  void _onUploadStateChanged() {
    if (!mounted || !_visible) return;
    _noteExternalChange();
  }

  void _onAttestationChanged() {
    if (!mounted || !_visible) return;
    setState(() => _attestationRevision++);
    _noteExternalChange();
  }

  /// 설치된 게이트가 생기거나 바뀌면 그 게이트를 구독한다. 첫 실행에서 게이트가
  /// null 인 채 마운트된 위젯도, 연결 뒤 상태 변경을 놓치지 않는다(이슈 165).
  void _syncAttestationGate({bool notify = true}) {
    final next = CommunityWiring.installedGate.value;
    if (!identical(next, _attestationGate)) {
      _attestationGate?.removeListener(_onAttestationChanged);
      _attestationGate = next;
      next?.addListener(_onAttestationChanged);
    }
    if (notify && next != null) _onAttestationChanged();
  }

  void _noteExternalChange() {
    if (_loading) {
      // 조회가 실행 중이면 겹쳐 시작하지 않고 끝나면 딱 1번만 다시 조회한다.
      _reloadQueued = true;
      return;
    }
    if (_signalQueued) return;
    _refresh?.cancel();
    _signalQueued = true;
    _refresh = Timer(const Duration(seconds: 1), () => unawaited(_reload()));
  }

  void _requestReload() {
    if (!mounted || !_visible) return;
    if (_loading) {
      _reloadQueued = true;
      return;
    }
    unawaited(_reload());
  }

  /// 자동 재조회 간격. 활성 전송·원문 보충 활성 상태는 10초, 일시 대기는 예정까지
  /// 남은 시간(최소 10초·최대 60초, 예정 없으면 30초), 오래 멈춤은 재조회 안 함.
  Duration? _nextRefreshDelay(CommunityPanelData data) {
    if (data.clientMode || data.error != null) return null;
    if (_running || data.normalUploadRunning) {
      return const Duration(seconds: 10);
    }
    const active = {'listing', 'filling', 'uploading', 'waiting_optimize'};
    if (active.contains(data.rawBackfill?['state'])) {
      return const Duration(seconds: 10);
    }
    if (data.pending == 0 && data.serverProcessing > 0) {
      return const Duration(seconds: 60);
    }
    if (data.pending > 0) {
      if (data.normalNextRetryAt == null &&
          _definiteStopResults.contains(data.lastResult)) {
        return null;
      }
      if (_panelStalled(data, DateTime.now().toUtc())) return null;
      if (data.controlState == 'cooling_down' ||
          data.normalNextRetryAt != null ||
          _transientResults.contains(data.lastResult)) {
        final nowUtc = DateTime.now().toUtc();
        DateTime? target;
        for (final raw in [data.controlUntil, data.normalNextRetryAt]) {
          if (raw == null) continue;
          final parsed = DateTime.tryParse(raw)?.toUtc();
          if (parsed == null || !parsed.isAfter(nowUtc)) continue;
          if (target == null || parsed.isBefore(target)) target = parsed;
        }
        if (target == null) return const Duration(seconds: 30);
        final wait = target.difference(nowUtc);
        if (wait <= const Duration(seconds: 10)) {
          return const Duration(seconds: 10);
        }
        if (wait >= const Duration(seconds: 60)) {
          return const Duration(seconds: 60);
        }
        return wait;
      }
      return const Duration(seconds: 10);
    }
    return null;
  }

  /// 지금 판정. 처음엔 위젯 값, 앱 안 회복 뒤에는 설치된 값을 다시 읽는다.
  late UploadPanelSharing _sharing = widget.sharing;

  @override
  void didUpdateWidget(covariant CommunityUploadPanelHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.sharing != widget.sharing) _sharing = widget.sharing;
  }

  /// 업로드 쪽 기존 계약(`buildDefaultUploader`의 선택 인자)에 넘기는 값. 그 계약의
  /// 선택형은 UPLOAD 갈래 소유라 여기서는 형을 그대로 옮긴다.
  SharingStatusService? get _serviceForUploader => switch (_sharing) {
    UploadPanelSharingReady(:final service) => service,
    UploadPanelSharingUnavailable() => null,
  };

  Future<CommunityRecovery> _recover() {
    final override = widget.recover;
    if (override != null) return override(context);
    return CommunityAssembly.recoverInApp(
      gate: context.read<CommunityGate>(),
      startSharingWork: context.read<ReportProvider>().startSharingWork,
    );
  }

  /// '신고 내용 다시 보내기'. 판정이 없으면 앱 안에서 회복해 이어서 보낸다. 회복하지 못하면
  /// 실제 상태를 보인다(재시작을 처방하지 않는다). 보내기 실패도 보인다.
  Future<void> _retryRaw() async {
    if (_sharing is UploadPanelSharingUnavailable) {
      setState(() {
        _running = true;
        _notice = null;
      });
      final CommunityRecovery recovery;
      try {
        recovery = await _recover();
      } catch (error) {
        // 회복 중간 단계가 실패했다. 회복은 되풀이할 수 있으므로(남은 단계를 잇는다) 다시 누르면
        // 이어서 준비한다. 원래 오류 종류는 진단에 남긴다.
        RuntimeDiagnostics.emit(
          RuntimeDiagEvent.channel,
          RuntimeDiagStage.error,
          code: 'community_recovery_failed',
          error: error,
        );
        if (mounted) {
          setState(() {
            _running = false;
            _notice =
                '공유 기능을 준비하다 멈췄어요. 신고 내용은 그대로예요. 다시 누르면 이어서 준비해요. '
                "계속되면 설정의 '버그 제보하기'로 알려 주세요.";
          });
        }
        return;
      } finally {
        if (mounted) setState(() => _running = false);
      }
      if (!mounted) return;
      switch (recovery) {
        case CommunityRecovered():
          setState(() => _sharing = UploadPanelSharing.installed());
        case CommunityStoreStillUnavailable():
          setState(
            () => _notice =
                '휴대폰 안의 공유 저장소를 열지 못했어요. 신고 내용은 그대로예요. '
                "문제가 계속되면 설정의 '버그 제보하기'로 알려 주세요.",
          );
          return;
        case CommunityRecoveryGateStorePresent():
          setState(
            () => _notice =
                '공유 기능을 다시 준비하지 못했어요. 신고 내용은 그대로예요. '
                "문제가 계속되면 설정의 '버그 제보하기'로 알려 주세요.",
          );
          return;
      }
    }
    switch (_sharing) {
      case UploadPanelSharingUnavailable():
        // 회복했다고 했는데 설치된 판정이 없다: 조립 결과와 맞지 않는 상태를 드러낸다.
        throw StateError('sharing_not_installed_after_recovery');
      case UploadPanelSharingReady(:final service):
        setState(() {
          _running = true;
          _notice = null;
        });
        try {
          await RawBackfillRuntime.retry(sharing: service);
        } catch (error) {
          RuntimeDiagnostics.emit(
            RuntimeDiagEvent.channel,
            RuntimeDiagStage.error,
            code: 'raw_backfill_retry_failed',
            error: error,
          );
          if (mounted) {
            setState(() => _notice = '신고 내용을 다시 보내지 못했어요. 잠시 뒤 다시 시도해 주세요.');
          }
        } finally {
          if (mounted) setState(() => _running = false);
        }
        await _reload();
    }
  }

  Future<CommunityPanelData> _loadData({
    required bool Function() isCancelled,
  }) {
    final cancellable = widget.cancellableLoader;
    if (cancellable != null) {
      return cancellable(
        serverClient: widget.serverClient,
        isCancelled: isCancelled,
      );
    }
    if (widget.loader == loadCommunityPanelData) {
      return loadCommunityPanelData(
        serverClient: widget.serverClient,
        sharing: _serviceForUploader,
        isCancelled: isCancelled,
        includeAttestationIssue: widget.showAttestationIssue,
      );
    }
    return widget.loader(serverClient: widget.serverClient);
  }

  Future<void> _reload() async {
    if (!mounted || !_visible) return;
    if (_loading) {
      _reloadQueued = true;
      return;
    }
    _signalQueued = false;
    _refresh?.cancel();
    _refresh = null;
    _loading = true;
    final seq = ++_loadSeq;
    bool cancelled() => _cancelledLoads.contains(seq) || !mounted || !_visible;
    Completer<void>? released;
    try {
      var previous = _activeRead;
      while (previous != null) {
        await previous;
        if (cancelled()) return;
        previous = _activeRead;
      }
      released = Completer<void>();
      _activeRead = released.future;
      final attestationRevision = _attestationRevision;
      final data = await _loadData(isCancelled: cancelled);
      if (cancelled()) return;
      setState(() {
        _data = data;
        _loadedAttestationRevision = attestationRevision;
      });
      final delay = _nextRefreshDelay(data);
      if (delay != null) {
        _refresh = Timer(delay, () => unawaited(_reload()));
      }
    } on PanelLoadCancelled {
      return;
    } catch (_) {
      if (!cancelled()) rethrow;
    } finally {
      if (released != null) {
        _activeRead = null;
        released.complete();
      }
      final wasCancelled = _cancelledLoads.remove(seq);
      _loading = false;
      if (_reloadQueued) {
        _reloadQueued = false;
        if (mounted && _visible) {
          if (wasCancelled) {
            await _reload();
          } else {
            _noteExternalChange();
          }
        }
      }
    }
  }

  Future<void> _uploadNow() async {
    setState(() {
      _running = true;
      _notice = null;
    });
    try {
      String result;
      if ((_data?.clientMode ?? false) && widget.serverClient != null) {
        await widget.serverClient!.run();
        result = runMessage('requested');
      } else {
        result = await runCommunityUploadNow(sharing: _serviceForUploader);
      }
      if (!mounted) return;
      setState(() => _notice = result);
    } catch (e) {
      if (!mounted) return;
      setState(() => _notice = '공유를 요청하지 못했어요. 잠시 뒤 다시 시도해 주세요.');
    } finally {
      if (mounted) setState(() => _running = false);
      await _reload();
    }
  }

  Future<void> _confirmSetupRestart(SharingSetupRestartOffer offer) async {
    if (_setupRestartConfirming) return;
    bool current() =>
        mounted &&
        _restart.state.value == null &&
        _restart.setupOffer.value == offer;
    setState(() => _setupRestartConfirming = true);
    try {
      if (await SharingSetupRestartNotice.ask(context) == true && current()) {
        await _restart.confirmSharedHistory(offer, current: current);
        if (mounted &&
            _restart.state.value == null &&
            _restart.setupOffer.value == offer) {
          await _restart.evaluateForSharingSetup();
        }
      }
    } finally {
      if (mounted) setState(() => _setupRestartConfirming = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final data = _data;
    if (data == null) {
      // 첫 조회가 끝나기 전에도 카드 틀을 먼저 그려 화면·접근성에서 사라지지 않게 한다.
      return Semantics(
        label: '공유 상태',
        child: Card(
          margin: EdgeInsets.zero,
          color: Theme.of(context).colorScheme.surfaceContainerLow,
          child: ExpansionTile(
            initiallyExpanded: true,
            leading: const Icon(Icons.cloud_upload_outlined),
            title: const Text('공유 상태'),
            subtitle: const Text('공유 상태를 확인하고 있어요'),
            children: [
              Semantics(
                liveRegion: true,
                label: '공유 상세 상태',
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                  child: Text(
                    '공유 상태를 확인하고 있어요',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }
    return ListenableBuilder(
      listenable: Listenable.merge([_restart.state, _restart.setupOffer]),
      builder: (context, _) {
        final restart = _restart.state.value;
        final setupOffer = restart == null ? _restart.setupOffer.value : null;
        return Column(
          children: [
            if (!data.clientMode) const DeletionRetryNoticeHost(),
            // D274: 멈춘 공유의 "공유 새로 시작" 안내(상태가 없으면 아무것도 그리지 않는다).
            if (restart != null)
              SharingRestartNotice(
                state: restart,
                onConfirmRestart: _restart.confirm,
              )
            else if (setupOffer != null)
              SharingSetupRestartNotice(
                onPressed: _setupRestartConfirming
                    ? null
                    : () => unawaited(_confirmSetupRestart(setupOffer)),
              ),
            if (!data.clientMode) const OwnershipUploadCardHost(),
            CommunityUploadPanel(
              data: data,
              running: _running,
              notice: restart != null || setupOffer != null ? null : _notice,
              attestationIssue: widget.showAttestationIssue &&
                      _loadedAttestationRevision == _attestationRevision
                  ? data.attestationIssue
                  : null,
              onUploadNow: _uploadNow,
              onRetryRaw: () => unawaited(_retryRaw()),
              sharingEnabled: _sharing is UploadPanelSharingReady,
            ),
          ],
        );
      },
    );
  }
}

/// 실행 결과 코드 → 문구. 새 코드(UC-1)와 예전 기록의 코드를 모두 읽는다(PC RESULT_TEXT 와 같음).
String runMessage(String result) {
  switch (result) {
    case 'sent':
    case 'success':
      return '서버에 저장됨';
    case 'no_pending':
    case 'no_change':
      return '보낼 자료가 없어요';
    case 'server_superseded':
      return '서버에 더 최신 자료가 있어 이 전송은 건너뛰었어요';
    case 'not_due':
      return '아직 못 보낸 자료는 다음 재시도 때 보내요';
    case 'more_pending':
      return '남은 자료를 이어서 보내요';
    case 'partial':
      return '일부 신고를 보내지 못했어요. 공유 상태를 확인해 주세요.';
    case 'cooldown':
      return '서버가 잠시 요청을 받지 못해 기다리는 중이에요';
    case 'deferred':
      return '다음에 다시 시도해요';
    case 'busy_other_run':
      return '다른 공유가 진행 중이에요';
    case 'ownership_blocked':
      return '공유가 보류됐어요. 운영자에게 문의해 주세요.';
    case 'ownership_unconfirmed':
      return '저장 여부 확인 필요';
    case 'writer_superseded':
      return '다른 휴대폰에서 공유 중이라 멈췄어요';
    case 'blocked_gate':
      return '커뮤니티 연결을 확인한 뒤 보내요';
    case 'needs_auth':
    case 'auth_required':
      return '로그인이 필요해요. 카카오 계정을 다시 연결해 주세요';
    case 'needs_consent':
    case 'consent_required':
      return '공유 동의를 확인해야 해요';
    case 'connection_required':
      return '연결을 확인해야 해요';
    case 'offline':
      return '네트워크에 연결되면 보내요';
    case 'requested':
      return '서버에 공유를 요청했어요';
    default:
      return '공유하지 못했어요. 잠시 뒤 다시 시도해 주세요.';
  }
}

/// 접이식 카드 본체. 라이트·다크 대응, 스크린리더 라벨·live region.
class CommunityUploadPanel extends StatelessWidget {
  static final _syncActivity = Listenable.merge([
    SyncEngine.runStateChanges,
    StandaloneAutoSyncService.runningListenable,
  ]);

  const CommunityUploadPanel({
    super.key,
    required this.data,
    this.running = false,
    this.notice,
    this.attestationIssue,
    this.onUploadNow,
    this.onReshare,
    this.onRetryRaw,
    this.onOpenSync,
    this.sharingEnabled = false,
    this.isBatteryIgnored,
    this.requestBatteryIgnore,
    this.now,
  });

  final CommunityPanelData data;
  final bool running;
  final String? notice;
  final AttestationIssue? attestationIssue;
  final VoidCallback? onUploadNow;
  final VoidCallback? onReshare;
  final VoidCallback? onRetryRaw;

  /// 첫 동기화 안내의 '동기화 화면으로 이동'. 비우면 앱의 동기화 화면을 연다.
  final VoidCallback? onOpenSync;

  /// 호스트가 전달하는 공유 판정 서비스의 설치 여부.
  final bool sharingEnabled;

  /// 시험 주입용 현재 시각. 비우면 지금(UTC)을 쓴다.
  final DateTime Function()? now;

  /// 시험 주입용 배터리 제외 확인·요청. 비우면 안내 위젯이 제품 경로
  /// ([PermissionService])를 쓴다.
  final Future<bool> Function()? isBatteryIgnored;
  final Future<void> Function()? requestBatteryIgnore;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!data.clientMode) const WriterReconnectNotice(),
        ListenableBuilder(
          listenable: _syncActivity,
          builder: (context, _) => _panel(
            context,
            cs,
            syncing: SyncEngine.isRunning || StandaloneAutoSyncService.isRunning,
          ),
        ),
      ],
    );
  }

  Widget _panel(
    BuildContext context,
    ColorScheme cs, {
    required bool syncing,
  }) {
    final subtitle = data.clientMode ? null : _summarySubtitle(syncing: syncing);
    return Semantics(
      label: '공유 상태',
      child: Card(
        margin: EdgeInsets.zero,
        color: cs.surfaceContainerLow,
        child: ExpansionTile(
          leading: const Icon(Icons.cloud_upload_outlined),
          title: Text(
            _summaryTitle(),
            semanticsLabel: '공유, ${_summaryTitle()}',
          ),
          subtitle: subtitle == null ? null : Text(subtitle),
          children: [
            Semantics(
              liveRegion: true,
              label: '공유 상세 상태',
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    ..._detailLines(syncing: syncing, subtitle: subtitle).map(
                      (line) => Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: Text(
                          line,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                    ),
                    if (notice != null)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: Text(
                          notice!,
                          style: Theme.of(
                            context,
                          ).textTheme.bodySmall?.copyWith(color: cs.primary),
                        ),
                      ),
                    if (!data.clientMode)
                      BatteryOptimizationGuide(
                        sharingEnabled: sharingEnabled,
                        pending: data.pending,
                        isIgnored: isBatteryIgnored,
                        requestIgnore: requestBatteryIgnore,
                      ),
                    if (const {
                      'holds',
                      'paused',
                      'failed',
                    }.contains(data.rawBackfill?['state']))
                      TextButton(
                        onPressed: running ? null : onRetryRaw,
                        child: const Text('신고 내용 다시 보내기'),
                      ),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        if (!data.clientMode || onUploadNow != null)
                          FilledButton.tonal(
                            onPressed: running
                                ? null
                                : () => onUploadNow?.call(),
                            child: Text(
                              running
                                  ? '보내는 중…'
                                  : (data.clientMode ? '서버에서 공유' : '지금 공유'),
                            ),
                          ),
                        // 새 설치는 자동 동기화를 시작하지 않고 화면만 연다(이슈 35).
                        if (_needsFirstSync && !syncing)
                          FilledButton.tonal(
                            onPressed: () =>
                                (onOpenSync ??
                                    () => AppRoutes.openCrawl(context))(),
                            child: const Text('동기화 화면으로 이동'),
                          ),
                        // D136: historical reshare candidates include saved reports.
                        // Hide the action until a server-backed target contract exists.
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  int get _needsCheck => data.blocked + data.deadLetter + data.quarantined;

  /// 새 설치에서 보낼 것도 보관한 것도 없을 때만 '먼저 동기화' 안내를 보인다.
  /// 이력이 있거나 대기·보관 건이 있으면 기존 화면을 그대로 둔다.
  bool get _needsFirstSync =>
      !data.clientMode &&
      data.error == null &&
      !data.hasSyncHistory &&
      !_sending &&
      data.pending == 0 &&
      data.stored == 0 &&
      data.serverProcessing == 0 &&
      _needsCheck == 0 &&
      data.unreadSources == 0 &&
      data.authRequired == 0 &&
      data.lastCentralAckAt == null;

  bool get _sending =>
      running ||
      (data.normalUploadRunning && (data.pending > 0 || data.serverProcessing == 0));

  DateTime get _nowUtc => (now?.call() ?? DateTime.now().toUtc()).toUtc();

  String _summaryTitle() => data.clientMode ? '공유(서버)' : '공유 상태';

  String _summarySubtitle({required bool syncing}) {
    if (data.error != null) return '공유 상태를 불러오지 못했어요';
    if (_needsFirstSync && !syncing) return '아직 동기화 기록이 없어요';
    if (!data.countsAreReports) {
      return _sending
          ? '신고를 보내고 있어요'
          : '공유할 신고는 보낼 때 확인해요';
    }
    if (data.authRequired > 0 ||
        (data.pending > 0 &&
            !running &&
            !data.normalUploadRunning &&
            (data.lastResult == 'needs_auth' ||
                data.lastResult == 'auth_required'))) {
      return '카카오 계정 로그인이 필요해요';
    }
    if (_needsCheck > 0 || data.unreadSources > 0) {
      return '확인이 필요한 신고가 있어요';
    }
    if (data.controlState == 'cooling_down') {
      return '서버가 잠시 요청을 받지 못해 기다려요';
    }
    // 일반 전송이 진행 중이면 원문 보충이 멈춤·대기여도 전송 중을 먼저 보인다.
    if (_sending) return '신고를 보내고 있어요';
    if (data.pending == 0 && data.serverProcessing > 0) {
      return '서버에서 처리하고 있어요';
    }
    if (data.pending > 0 &&
        data.normalNextRetryAt == null &&
        _definiteStopResults.contains(data.lastResult)) {
      return runMessage(data.lastResult!);
    }
    if (data.pending > 0 &&
        data.normalNextRetryAt == null &&
        _panelStalled(data, _nowUtc)) {
      return '신고 보내기가 멈춰 있어요';
    }
    if (data.pending > 0) return '보내기 대기 ${data.pending}건';
    // 보낼 신고가 없을 때만 원문 보충 상태를 보인다.
    final progress = rawBackfillProgress(
      data.rawBackfill ?? const {},
      syncing: syncing,
      now: _nowUtc,
    );
    if (progress.isNotEmpty) return progress;
    return '보내기 대기 없음';
  }

  List<String> _detailLines({
    required bool syncing,
    required String? subtitle,
  }) {
    if (data.error != null) return ['공유 상태를 불러오지 못했어요. 잠시 뒤 다시 확인해 주세요.'];
    if (data.clientMode) {
      return [
        '공유는 연결한 서버가 해요',
        if (data.serverState?.statusText != null)
          '서버: ${data.serverState!.statusText}',
      ];
    }
    if (_needsFirstSync && !syncing) {
      return ['동기화 화면에서 신고를 먼저 불러오면 공유할 신고가 준비돼요.'];
    }
    if (!data.countsAreReports) {
      return [
        '지금 공유를 누르면 보낼 신고를 확인해요',
        if (data.unreadSources > 0) '휴대폰에서 내용을 읽지 못한 신고가 있어요',
        if (data.lastCentralAckAt != null)
          '마지막 저장 확인: ${kstLabel(data.lastCentralAckAt)} (한국 시간)',
      ];
    }
    final uploading = _sending;
    final lines = <String>[];
    final issue = attestationIssue;
    if (issue != null) {
      lines.add(issue.message);
      if (issue.nextStep case final nextStep?) lines.add(nextStep);
    }
    if (uploading) lines.add('신고를 보내고 있어요');
    final waiting = '보내기 대기 ${data.pending}건';
    // 확인할 신고만 있고 보낼 신고가 없으면 "보내기 대기 0건"을 숨긴다.
    if (subtitle != waiting && !(data.pending == 0 && _needsCheck > 0)) {
      lines.add(waiting);
    }
    if (data.serverProcessing > 0) {
      lines.add('서버에서 처리하는 중 ${data.serverProcessing}건');
    }
    if (data.pending > 0 &&
        data.normalNextRetryAt == null &&
        _definiteStopResults.contains(data.lastResult)) {
      lines.add(runMessage(data.lastResult!));
    } else if (data.pending > 0 &&
        data.normalNextRetryAt == null &&
        _panelStalled(data, _nowUtc)) {
      lines.add('신고 보내기가 오래 멈춰 있어요. 지금 공유를 눌러 다시 시도해 주세요.');
    }
    if (data.isV3) {
      // V3에서는 일반 전송 예정과 저장 확인 예정을 구분하고, 예전 '다음 시도'와 섞지 않는다.
      if (data.pending > 0 && data.normalNextRetryAt != null) {
        lines.add('다음 보내기 예정: ${kstLabel(data.normalNextRetryAt)} (한국 시간)');
      }
      if (data.receiptCheckAt != null) {
        lines.add(
          '이미 보낸 신고 저장 확인 예정: ${kstLabel(data.receiptCheckAt)} (한국 시간)',
        );
      }
    } else {
      if (data.nextRetryAt != null) {
        lines.add('다음 시도: ${kstLabel(data.nextRetryAt)} (한국 시간)');
      }
    }
    final progress = rawBackfillProgress(
      data.rawBackfill ?? const {},
      syncing: syncing,
      now: _nowUtc,
    );
    if (progress.isNotEmpty) {
      // 일반 전송이 있거나 대기 건이 있으면 원문 보충과 구분해 표시한다.
      lines.add(uploading || data.pending > 0 || data.serverProcessing > 0
          ? '이전 신고 내용 확인: $progress'
          : progress);
    }
    return [
      ...lines,
      if (data.storageUnconfirmed > 0) '저장 여부 확인 필요 ${data.storageUnconfirmed}건',
      if (_needsCheck > data.storageUnconfirmed)
        '확인이 필요한 신고 ${_needsCheck - data.storageUnconfirmed}건',
      if (_needsCheck > 0) '신고는 휴대폰에 그대로 있어요. 문제가 계속되면 설정에서 문의해 주세요.',
      if (data.unreadSources > 0) '휴대폰에서 내용을 읽지 못한 신고가 있어요',
      if (data.authRequired > 0) '로그인이 필요한 신고 ${data.authRequired}건',
      if (data.controlState == 'cooling_down' && data.controlUntil != null)
        '다시 보내는 때: ${kstLabel(data.controlUntil)} (한국 시간)',
      if (data.lastCentralAckAt != null)
        '마지막 저장 확인: ${kstLabel(data.lastCentralAckAt)} (한국 시간)',
    ];
  }
}

/// These numbers describe reports within one active run, never enrichment tasks
/// or all shared reports. Completed runs and receipt-time map status stay hidden.
String rawBackfillProgress(
  Map<String, dynamic> marker, {
  bool syncing = false,
  DateTime? now,
}) {
  final stats = marker['stats'] as Map? ?? {};
  final holds = (stats['holds'] as num?)?.toInt() ?? 0;
  final notice = marker['notice'];
  final state = marker['state'];
  final nowSec =
      (now ?? DateTime.now().toUtc()).toUtc().millisecondsSinceEpoch ~/ 1000;
  if (state == 'listing') return '공유할 신고를 확인하고 있어요';
  if (state == 'filling' || state == 'uploading') {
    return '신고 내용 보내는 중 ${stats['sent'] ?? 0}/${stats['available'] ?? 0}건';
  }
  if (state == 'waiting_optimize') return '휴대폰의 자료 정리가 끝나면 이어서 보내요';
  // iOS 분기는 기존 그대로: 정해진 안내 문구가 있으면 그 문구를 먼저 보인다.
  if ((state == 'holds' || state == 'paused' || state == 'failed') &&
      isIosApp &&
      notice is String &&
      notice.isNotEmpty) {
    return notice;
  }
  // paused 사유는 holds 수보다 먼저 본다. 보류가 있어도 "동기화 중/점검/로그인"을
  // "보내지 못했어요"로 덮지 않는다(이슈 174).
  final reason = marker['reason'];
  if (state == 'paused') {
    switch (reason) {
      case 'sync_busy':
        return syncing ? '동기화 중이라 잠시 기다려요' : '신고 내용 확인을 잠시 멈췄어요';
      case 'maintenance':
        return '서버를 점검 중이에요';
      case 'official_login_required':
        return '안전신문고에 다시 로그인해 주세요';
      case 'network' ||
          'timeout' ||
          'rate_limited' ||
          'server_5xx' ||
          'db_locked' ||
          'list_incomplete' ||
          'no_result':
        final at = (marker['next_attempt_at'] as num?)?.toInt() ?? 0;
        return at > nowSec
            ? '잠시 기다렸다가 ${_kstHhMm(at)} 이후 이어서 보내요'
            : '잠시 기다렸다가 이어서 보내요';
    }
    // consecutive_failures·원인 미상은 아래 hold 판정으로 내려보낸다.
  }
  if (state == 'holds' || state == 'paused' || state == 'failed') {
    final counts = _backfillHoldCounts(marker, holds);
    final waiting = counts.waiting, failed = counts.failed;
    // 자동 재시도 경로가 있는 state 는 holds 뿐이다. failed·paused(연속 실패 중단·
    // 원인 미상)에서는 "자동으로 다시 보내요"를 쓰지 않고 실패로 fail-closed 한다.
    if (state == 'holds' && waiting > 0 && failed == 0) {
      final at = (marker['next_hold_at'] as num?)?.toInt() ?? 0;
      final suffix = at > nowSec
          ? ' · ${_kstHhMm(at)} 이후 자동으로 이어서 보내요'
          : ' · 동기화가 끝나면 자동으로 이어서 보내요';
      return '신고 내용 $waiting건이 대기 중이에요$suffix';
    }
    if (state == 'holds' && waiting > 0 && failed > 0) {
      return '신고 내용 $failed건을 보내지 못했어요 (대기 $waiting건은 나중에 자동으로 다시 보내요)';
    }
    if (failed > 0) return '신고 내용 $failed건을 보내지 못했어요';
    return '일부 신고 내용을 보내지 못했어요';
  }
  return '';
}

/// KST `HH:mm`(24시간, 2자리 0-padding).
String _kstHhMm(int epochSeconds) {
  final k = DateTime.fromMillisecondsSinceEpoch(
    epochSeconds * 1000,
    isUtc: true,
  ).add(const Duration(hours: 9));
  return '${k.hour.toString().padLeft(2, '0')}:'
      '${k.minute.toString().padLeft(2, '0')}';
}

/// 새 marker 는 stats 의 waiting_holds/failed_holds 를 쓴다. 업그레이드 직후처럼
/// 두 값이 없으면 failure_counts 로 같은 표를 적용하고, 불완전하면 fail-closed.
({int waiting, int failed}) _backfillHoldCounts(
  Map<String, dynamic> marker,
  int holds,
) {
  final stats = marker['stats'] as Map? ?? {};
  if (stats.containsKey('waiting_holds') ||
      stats.containsKey('failed_holds')) {
    final w = (stats['waiting_holds'] as num?)?.toInt() ?? 0;
    final f = (stats['failed_holds'] as num?)?.toInt() ?? 0;
    if (w + f == holds) return (waiting: w, failed: f);
    return (waiting: 0, failed: holds);
  }
  final counts = marker['failure_counts'];
  final pending = (stats['pending'] as num?)?.toInt() ?? 0;
  final queued = (stats['queued'] as num?)?.toInt() ?? 0;
  if (counts is Map && pending == 0 && queued == 0) {
    var waiting = 0, failed = 0, sum = 0;
    for (final e in counts.entries) {
      final n = (e.value as num?)?.toInt() ?? 0;
      sum += n;
      final code = e.key;
      if (code is String && isWaitingBackfillHoldCode(code)) {
        waiting += n;
      } else {
        failed += n;
      }
    }
    if (sum == holds) return (waiting: waiting, failed: failed);
  }
  return (waiting: 0, failed: holds);
}
