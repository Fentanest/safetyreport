import 'ownership_upload_card.dart';
import 'writer_reconnect_notice.dart';
import '../community/v3/legacy_outbox.dart';
import 'dart:async';
import '../community/raw_backfill_runtime.dart';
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
    this.blocked = 0,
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
  });

  final bool clientMode;
  final Map<String, dynamic>? rawBackfill;
  final int pending;
  final int blocked;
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
}

/// 패널 데이터 로드 (게이트 불필요 — 로컬 개수만 읽는다).
Future<CommunityPanelData> loadCommunityPanelData({
  CommunityServerUploadClient? serverClient,
}) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final mode = AppModeX.fromString(prefs.getString(AppPrefsKeys.appMode));
    if (mode != AppMode.standalone) {
      CommunityServerUploadState? serverState;
      try {
        serverState = await serverClient?.status();
      } catch (_) {
        serverState = null;
      }
      return CommunityPanelData(clientMode: true, serverState: serverState);
    }
    final uploader = await buildDefaultUploader(
      gate: CommunityWiring.gateCheck(),
    );
    final status = await uploader.uploadStatus();
    return CommunityPanelData(
      clientMode: false,
      rawBackfill: await RawBackfillRuntime.status(),
      pending: status.pending,
      blocked: status.blocked,
      blockedReasons: status.blockedReasons,
      deadLetter: status.deadLetter,
      lastResult: status.lastResult,
      lastFinishedAt: status.lastFinishedAt,
      reshareCandidates: status.reshareCandidateCount,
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
    );
  } catch (e) {
    return CommunityPanelData(clientMode: false, error: '$e');
  }
}

/// 수동 업로드 → 사용자 문구(PC 지도 패널과 같은 문구).
Future<String> runCommunityUploadNow() async {
  final uploader = await buildDefaultUploader(
    gate: CommunityWiring.gateCheck(),
  );
  return uploadRunMessage(await uploader.requestCommunityUpload('manual'));
}

Future<String> runCommunityReshareNow() async {
  final uploader = await buildDefaultUploader(
    gate: CommunityWiring.gateCheck(),
  );
  return uploadRunMessage(await uploader.requestReshare());
}

String uploadRunMessage(UploadRunResult result) {
  var text = runMessage(result.result);
  if (result.result == 'cooldown' && result.nextAttemptAt != null) {
    text += ' (${kstLabel(result.nextAttemptAt)}까지)';
  }
  if (result.errorCode != null &&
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
    'ownership_review': '공유 기준에 맞지 않아 비공개로 뒀어요',
    'policy_or_quality': '공유 기준에 맞지 않아 비공개로 뒀어요',
    'ownership_excluded': '운영자 확인으로 공유에서 뺐어요',
    'rate_limited': '요청이 많아 서버가 잠시 기다려 달라고 했어요(429)',
    'busy': '서버가 붐벼요(503)',
    'service_unavailable': '서비스가 잠시 멈췄어요(503)',
    'server_error': '서버에 일시적인 오류가 있어요(500)',
    'offline': '네트워크에 연결하지 못했어요',
    'invalid_ack': '서버 응답이 올바르지 않아요',
    'ack_missing': '서버 응답 일부가 빠졌어요',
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
  return '알 수 없는 오류($code)';
}

/// 필터 바 아래에 두는 접이식 카드 호스트 (스스로 로드·새로고침).
class CommunityUploadPanelHost extends StatefulWidget {
  const CommunityUploadPanelHost({
    super.key,
    this.serverClient,
    this.loader = loadCommunityPanelData,
  });

  final CommunityServerUploadClient? serverClient;
  final Future<CommunityPanelData> Function({
    CommunityServerUploadClient? serverClient,
  })
  loader;

  @override
  State<CommunityUploadPanelHost> createState() =>
      _CommunityUploadPanelHostState();
}

class _CommunityUploadPanelHostState extends State<CommunityUploadPanelHost> {
  CommunityPanelData? _data;
  var _running = false;
  String? _notice;
  Timer? _refresh;

  @override
  void initState() {
    super.initState();
    RawBackfillRuntime.changed.addListener(_onBackfillChanged);
    _reload();
  }

  @override
  void dispose() {
    RawBackfillRuntime.changed.removeListener(_onBackfillChanged);
    _refresh?.cancel();
    super.dispose();
  }

  /// A marker change reloads the card (event based); there is no fixed-rate polling.
  void _onBackfillChanged() {
    if (_refresh?.isActive ?? false) return;
    _refresh = Timer(const Duration(seconds: 1), () => unawaited(_reload()));
  }

  /// Only while something is in progress does the card re-read by itself, every 10 seconds
  /// (the Client card asks the PC, so it never polls).
  bool _inProgress(CommunityPanelData data) {
    if (data.clientMode || data.error != null) return false;
    const active = {'listing', 'filling', 'uploading', 'waiting_optimize'};
    return _running || active.contains(data.rawBackfill?['state']);
  }

  Future<void> _reload() async {
    final data = await widget.loader(serverClient: widget.serverClient);
    if (!mounted) return;
    setState(() => _data = data);
    _refresh?.cancel();
    _refresh = _inProgress(data)
        ? Timer(const Duration(seconds: 10), () => unawaited(_reload()))
        : null;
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
        result = await runCommunityUploadNow();
      }
      if (!mounted) return;
      setState(() => _notice = result);
    } catch (e) {
      if (!mounted) return;
      setState(() => _notice = '공유를 요청하지 못했어요: $e');
    } finally {
      if (mounted) setState(() => _running = false);
      await _reload();
    }
  }

  Future<void> _reshare() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('이전에 모은 신고 다시 공유'),
        content: Text(
          '다시 동의하거나 기기를 바꾸기 전에 모은 신고 ${_data?.reshareCandidates ?? 0}건을 다시 공유할까요?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('취소'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('다시 공유'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _running = true;
      _notice = null;
    });
    try {
      final result = await runCommunityReshareNow();
      if (!mounted) return;
      setState(() => _notice = result);
    } catch (e) {
      if (!mounted) return;
      setState(() => _notice = '다시 공유하지 못했어요: $e');
    } finally {
      if (mounted) setState(() => _running = false);
      await _reload();
    }
  }

  @override
  Widget build(BuildContext context) {
    final data = _data;
    if (data == null) return const SizedBox.shrink();
    return Column(
      children: [
        if (!data.clientMode) const OwnershipUploadCardHost(),
        CommunityUploadPanel(
          data: data,
          running: _running,
          notice: _notice,
          onUploadNow: _uploadNow,
          onReshare: _reshare,
          onRetryRaw: () async {
            await RawBackfillRuntime.retry();
            await _reload();
          },
        ),
      ],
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
    case 'not_due':
      return '아직 못 보낸 자료는 다음 재시도 때 보내요';
    case 'more_pending':
      return '남은 자료를 이어서 보내요';
    case 'partial':
      return '일부만 서버에 저장됐어요. 남은 신고의 상태는 아래 숫자에서 확인할 수 있어요. 보낼 수 있는 것은 자동으로 다시 시도해요.';
    case 'cooldown':
      return '서버가 잠시 요청을 받지 못해 기다리는 중이에요';
    case 'deferred':
      return '다음에 다시 시도해요';
    case 'busy_other_run':
      return '다른 공유가 진행 중이에요';
    case 'ownership_blocked':
      return '공유가 보류됐어요. 운영자에게 문의해 주세요.';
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
      return '공유하지 못했어요($result)';
  }
}

/// 접이식 카드 본체. 라이트·다크 대응, 스크린리더 라벨·live region.
class CommunityUploadPanel extends StatelessWidget {
  const CommunityUploadPanel({
    super.key,
    required this.data,
    this.running = false,
    this.notice,
    this.onUploadNow,
    this.onReshare,
    this.onRetryRaw,
  });

  final CommunityPanelData data;
  final bool running;
  final String? notice;
  final VoidCallback? onUploadNow;
  final VoidCallback? onReshare;
  final VoidCallback? onRetryRaw;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!data.clientMode) const WriterReconnectNotice(),
        _panel(context, cs),
      ],
    );
  }

  Widget _panel(BuildContext context, ColorScheme cs) {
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
          subtitle: data.clientMode
              ? null
              : Text(
                  data.rawBackfill == null
                      ? _summarySubtitle()
                      : '${rawBackfillProgress(data.rawBackfill!)}\n${_summarySubtitle()}',
                ),
          children: [
            Semantics(
              liveRegion: true,
              label: '공유 상세 상태',
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    ..._detailLines().map(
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
                    if (data.rawBackfill != null &&
                        data.rawBackfill!['state'] != 'done')
                      TextButton(
                        onPressed: running ? null : onRetryRaw,
                        child: const Text('신고 내용 다시 보내기'),
                      ),
                    Row(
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
                        if (!data.clientMode && data.reshareCandidates > 0) ...[
                          const SizedBox(width: 8),
                          OutlinedButton(
                            onPressed: running ? null : () => onReshare?.call(),
                            child: Text(
                              '이전에 모은 신고 다시 공유 (${data.reshareCandidates}건)',
                            ),
                          ),
                        ],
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

  String _summaryTitle() {
    if (data.error != null) return '공유 상태 확인 필요';
    if (data.clientMode) return '공유(서버)';
    if (data.pending > 0) return '보내기 대기 ${data.pending}건';
    return '공유';
  }

  String _summarySubtitle() {
    if (data.controlState == 'cooling_down') {
      return '서버가 잠시 요청을 받지 못해 ${kstLabel(data.controlUntil)}까지 기다려요';
    }
    if (data.authRequired > 0) return '카카오 계정 로그인이 필요해요';
    if (data.lastProjection != null) {
      return projectionMessage(data.lastProjection);
    }
    if (data.lastResult != null) return runMessage(data.lastResult!);
    return '보내기 대기 없음';
  }

  List<String> _detailLines() {
    if (data.error != null) return ['상태를 불러오지 못했어요: ${data.error}'];
    if (data.clientMode) {
      return [
        '공유는 연결한 서버가 해요',
        if (data.serverState?.statusText != null)
          '서버: ${data.serverState!.statusText}',
      ];
    }
    final lines = <String>[
      '보내기 대기 ${data.pending}건',
      ...data.legacy.lines,
      if (data.unreadSources > 0) '휴대폰에서 내용을 읽지 못한 신고 ${data.unreadSources}건(다시 시도하고 있어요)',
      if (data.authRequired > 0)
        '로그인이 필요한 자료 ${data.authRequired}건. 다시 연결하면 대기 중인 자료를 그대로 보내요',
      if (data.controlState == 'cooling_down')
        '서버 대기: ${kstLabel(data.controlUntil)}까지'
            '${data.controlReason == null ? '' : ' · ${uploadErrorText(data.controlReason)}'}',
      if (data.oldestUnsentAt != null)
        '가장 오래 기다린 자료: ${kstLabel(data.oldestUnsentAt)}',
      if (data.nextRetryAt != null) '다음 재시도: ${kstLabel(data.nextRetryAt)}',
      data.lastCentralAckAt != null
          ? '마지막으로 서버에 저장된 때: ${kstLabel(data.lastCentralAckAt)}'
          : data.lastCentralAckUnknown || data.stored > 0
          ? '저장된 시각 기록 없음(이전 버전에서 보낸 기록)'
          : '서버에 저장된 기록 없음',
      if (data.stored > 0) '서버에 저장된 ${data.stored}건 중 지도에 나온 것 ${data.published}건',
      if (data.quarantined > 0) '서버에 저장됐지만 지도에 안 나온 것 ${data.quarantined}건(확인 필요)',
      if (data.lastProjection != null)
        '최근: ${projectionMessage(data.lastProjection)}',
      if (data.blocked > 0) '보류된 신고 ${data.blocked}건(이유는 아래에 있어요)',
      for (final entry in data.blockedReasons.entries)
        if (entry.value > 0) '${uploadErrorText(entry.key)} ${entry.value}건',
      if (data.deadLetter > 0) '보낼 수 없는 자료 ${data.deadLetter}건',
      if (data.lastFinishedAt != null)
        '마지막으로 보낸 때: ${kstLabel(data.lastFinishedAt)}'
            '${data.lastResult == null ? '' : ' · ${runMessage(data.lastResult!)}'}'
            '${data.lastRequest == null ? '' : ' · 요청 번호 ${data.lastRequest}'}',
      '(한국 시간)',
    ];
    return lines;
  }
}

String rawBackfillProgress(Map<String, dynamic> marker) {
  final stats = marker['stats'] as Map? ?? {};
  final suffix = marker['state'] == 'done'
      ? ' · 끝났어요'
      : (marker['state'] == 'waiting_optimize'
            ? ' · DB 정리가 끝나면 이어서 해요'
            : (marker['state'] == 'paused' ? ' · 잠시 멈춤, 곧 다시 시도해요' : ''));
  return '신고 내용 보내기 ${stats['sent'] ?? 0}/${stats['available'] ?? 0}건 · 휴대폰에 내용이 없는 신고 ${stats['raw_unavailable'] ?? 0}건 · 다시 받아 채운 신고 ${stats['filled'] ?? 0}건 · 채우지 못한 신고 ${stats['unfilled'] ?? 0}건 · 잠시 미룬 신고 ${stats['holds'] ?? 0}건$suffix';
}
