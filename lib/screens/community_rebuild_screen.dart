import '../community/manifest_result.dart';

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../community/gate/community_gate.dart';
import '../community/rebuild/community_rebuild.dart';
import '../community/rebuild/standalone_rebuild_runner.dart';
import '../community/sharing/sharing_assembly.dart';
import '../services/community_auth_service.dart';
import '../services/community_server_link_service.dart';
import '../theme/sr_colors.dart';
import '../widgets/community_server_account_card.dart';
import 'community_onboarding_screen.dart';

/// 초기화 크롤링 안내·확인·진행 화면 (`contracts/community-ingest/rebuild.md`).
///
/// Standalone: 로컬 job. Client: 서버 job (`연결된 서버에서 초기화 크롤링을 진행합니다`).
/// 초기화 필요·진행 중 조회·설정·도움말은 허용되므로 AppBar 뒤로가기는 막지 않는다.
class CommunityRebuildScreen extends StatefulWidget {
  const CommunityRebuildScreen({
    super.key,
    this.rebuild,
    this.isClient = false,
    this.serverBaseUrl = '',
    this.serverApiKey = '',
    this.auth,
    this.serverClient,
    this.onDone,
  });

  final CommunityRebuild? rebuild;
  final bool isClient;
  final String serverBaseUrl;
  final String serverApiKey;
  final CommunityAuthService? auth;
  final CommunityServerRebuildClient? serverClient;
  final Future<void> Function()? onDone;

  @override
  State<CommunityRebuildScreen> createState() => _CommunityRebuildScreenState();
}

/// 서버 job 호출 자리 (테스트 주입용).
class CommunityServerRebuildClient {
  const CommunityServerRebuildClient();
  Future<CommunityGateLinkResult> fetch(
    String baseUrl,
    String apiKey,
    String? token,
  ) => CommunityServerLinkService.fetchCommunityRebuild(
    baseUrl: baseUrl,
    apiKey: apiKey,
    userToken: token,
  );
  Future<CommunityGateLinkResult> start(
    String baseUrl,
    String apiKey,
    String? token,
  ) => CommunityServerLinkService.startCommunityRebuild(
    baseUrl: baseUrl,
    apiKey: apiKey,
    userToken: token,
  );
  Future<CommunityGateLinkResult> resume(
    String baseUrl,
    String apiKey,
    String? token,
  ) => CommunityServerLinkService.resumeCommunityRebuild(
    baseUrl: baseUrl,
    apiKey: apiKey,
    userToken: token,
  );
}

const _phases = ['백업 준비', '전체 신고 확인', '상세 내용 가져오기', '새 형식으로 저장', '완료'];

class _CommunityRebuildScreenState extends State<CommunityRebuildScreen>
    with WidgetsBindingObserver {
  bool _busy = false;
  bool _done = false;
  Timer? _refreshTimer;
  String? _error;
  Map<String, dynamic>? _serverJob;
  bool _serverLoading = false;
  bool _permissionRequired = false;
  String? _recoveryCode;

  /// 공유 줄 표시 여부(연동한 폰만). 서버 요청 0 — 로컬 판정만 읽는다.
  Future<bool>? _mayQuerySharing;

  CommunityAuthService get _auth =>
      widget.auth ?? CommunityAuthService.instance;

  /// 이전 버전 DB 를 비운 기록(기존 사용자 안내). Standalone 은 로컬 판정, Client 는 서버 상태의 legacy_reset.
  Map<String, Object?>? get _legacyReset {
    if (widget.isClient) {
      final v = _serverJob?['legacy_reset'];
      return v is Map ? v.cast<String, Object?>() : null;
    }
    return widget.rebuild?.legacyReset;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.rebuild?.addListener(_onRebuild);
    _refreshSharingVisibility();
    if (_background) StandaloneRebuildRunner.instance.addListener(_onRebuild);
    if (!widget.isClient) {
      _refreshTimer = Timer.periodic(const Duration(seconds: 2), (_) {
        if (WidgetsBinding.instance.lifecycleState ==
                AppLifecycleState.resumed &&
            widget.rebuild?.isExecuting == false) {
          unawaited(widget.rebuild?.refresh());
        }
      });
    }
    _init();
  }

  Future<void> _init() async {
    if (widget.isClient) {
      await _loadServer();
    } else {
      await widget.rebuild?.refresh();
    }
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    widget.rebuild?.removeListener(_onRebuild);
    StandaloneRebuildRunner.instance.removeListener(_onRebuild);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && !widget.isClient) {
      unawaited(widget.rebuild?.refresh());
    }
  }

  void _refreshSharingVisibility() {
    _mayQuerySharing = SharingScope.mayQueryServer().then(
      (v) => v,
      onError: (_) => false,
    );
  }

  void _onRebuild() {
    _refreshSharingVisibility();
    if (mounted) setState(() {});
    final s = widget.rebuild?.state;
    if (!_done &&
        (s == RebuildStates.completed ||
            s == RebuildStates.completedWithGaps)) {
      _done = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final pending = widget.rebuild?.pendingUploads;
        if (pending != null && pending > 0) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('초기화를 마쳤어요 · 공유 대기 $pending건')),
          );
        }
        widget.onDone?.call();
      });
    }
  }

  Future<String?> _userToken() => _auth.getAccessToken();

  Future<void> _loadServer() async {
    setState(() {
      _serverLoading = true;
      _error = null;
      _recoveryCode = null;
    });
    try {
      final token = await _userToken();
      final res =
          await (widget.serverClient ?? const CommunityServerRebuildClient())
              .fetch(widget.serverBaseUrl, widget.serverApiKey, token);
      if (!mounted) return;
      if (res.isOk) {
        setState(() {
          _serverJob = res.data;
          _permissionRequired = false;
        });
        // 서버가 초기화 필요 없음(완료했거나 새 설치)이라고 하면 이 화면에 머물지 않는다.
        // 예전엔 완료된 서버에서도 앱을 켤 때마다 시작 버튼을 눌러야 했다.
        if (res.data?['required'] == false) await widget.onDone?.call();
      } else if (_handleRecovery(res, token: token)) {
        return;
      } else if (res.needsPermission) {
        setState(() {
          _serverJob = null;
          _permissionRequired = true;
        });
      } else if (res.needsOnboarding) {
        setState(() => _error = '내 서버에서 커뮤니티 설정을 먼저 마쳐야 해요.');
      } else {
        setState(() => _error = res.message ?? '서버 상태를 확인하지 못했어요.');
      }
    } finally {
      if (mounted) setState(() => _serverLoading = false);
    }
  }

  bool _handleRecovery(CommunityGateLinkResult result, {String? token}) {
    if (result.code != 'user_token_required' &&
        result.code != 'server_login_required' &&
        result.code != 'cloud_unavailable') {
      return false;
    }
    // 구버전 PC는 자기 세션이 없어도 휴대폰 토큰 오류를 돌려준다.
    // 사용 가능한 휴대폰 세션이 있으면 서버 로그인 복구를 안내한다(권한 검증은 서버가 계속 수행).
    final legacyServerLogin =
        result.code == 'user_token_required' &&
        token != null &&
        token.isNotEmpty &&
        _auth.state.value.phase == CommunityAccountPhase.connected;
    setState(() {
      _permissionRequired = false;
      _recoveryCode = legacyServerLogin ? 'server_login_required' : result.code;
      _error = legacyServerLogin
          ? '연결 화면에서 같은 카카오 계정으로 로그인한 뒤 다시 시도해 주세요.'
          : switch (result.code) {
              'server_login_required' =>
                result.message ?? '연결 화면에서 카카오 로그인을 마친 뒤 다시 시도해 주세요.',
              'user_token_required' => '카카오 계정으로 다시 로그인해 주세요.',
              _ => '커뮤니티 서버에 연결할 수 없어요. 잠시 뒤 다시 시도해 주세요.',
            };
    });
    return true;
  }

  Future<void> _openServerLogin() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (serverContext) => Scaffold(
          appBar: AppBar(title: const Text('연결된 기기의 카카오 계정')),
          body: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              CommunityServerAccountCard(
                baseUrl: widget.serverBaseUrl,
                apiKey: widget.serverApiKey,
              ),
              TextButton(
                onPressed: () => Navigator.of(serverContext).pop(),
                child: const Text('로그인 후 상태 다시 확인'),
              ),
            ],
          ),
        ),
      ),
    );
    if (mounted) await _loadServer();
  }

  Future<void> _openLogin() async {
    await _auth.load();
    if (!mounted) return;
    final gate = context.read<CommunityGate?>();
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (loginContext) => CommunityOnboardingScreen(
          auth: _auth,
          gate: gate,
          accountClient: gate?.accountClient,
          returnable: true,
          clientServer: widget.isClient
              ? (baseUrl: widget.serverBaseUrl, apiKey: widget.serverApiKey)
              : null,
          onNext: () async {
            if (gate != null && !(await gate.requireFresh()).canEnter) return;
            if (loginContext.mounted) Navigator.of(loginContext).pop();
          },
        ),
      ),
    );
    if (!mounted) return;
    if (widget.isClient) {
      await _loadServer();
    } else {
      await _retryLocal();
    }
  }

  Future<void> _takeOverLocal() async {
    final gate = context.read<CommunityGate?>();
    if (gate != null && await gate.requestTakeover()) {
      if (mounted) await _retryLocal();
    } else if (mounted) {
      setState(() => _error = '이 휴대폰으로 공유를 옮기지 못했어요. 카카오 로그인과 공유 동의를 확인해 주세요.');
    }
  }

  Future<void> _retryLocal() async {
    final rebuild = widget.rebuild;
    if (rebuild == null || rebuild.isExecuting) return;
    if (_background) {
      StandaloneRebuildRunner.instance.runInBackground(confirmedBy: 'resume');
    } else {
      await rebuild.start(confirmedBy: 'resume');
    }
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } catch (_) {
      if (mounted) {
        setState(() => _error = '진행 상태를 확인하지 못했어요. 상태를 다시 확인해 주세요.');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.isClient && _permissionRequired) {
      return Scaffold(
        appBar: AppBar(title: const Text('서버 확인')),
        body: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Card(
                child: Padding(
                  padding: EdgeInsets.all(16),
                  child: Text(
                    CommunityGateLinkResult.permissionMessage,
                    style: TextStyle(fontSize: 13, height: 1.5),
                  ),
                ),
              ),
              if (_error != null) Text(_error!),
              const SizedBox(height: 12),
              FilledButton(
                onPressed: _serverLoading ? null : _loadServer,
                child: Text(_serverLoading ? '확인 중...' : '상태 다시 확인'),
              ),
            ],
          ),
        ),
      );
    }
    return Scaffold(
      appBar: AppBar(title: const Text('신고 내역 다시 불러오기')),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _RebuildGuideCards(
              isClient: widget.isClient,
              legacyReset: _legacyReset,
            ),
            const SizedBox(height: 12),
            if (widget.isClient) _serverBody() else _localBody(),
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(
                _error!,
                style: TextStyle(
                  fontSize: 12.5,
                  color: Theme.of(context).colorScheme.error,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _phaseRow(String state, {bool? listComplete}) {
    final activeIndex = switch (state) {
      RebuildStates.preparingBackup => 0,
      RebuildStates.running => listComplete == false ? 1 : 2,
      RebuildStates.validating => 3,
      RebuildStates.committing => 3,
      RebuildStates.completed || RebuildStates.completedWithGaps => 4,
      _ => -1,
    };
    return Column(
      children: [
        for (var i = 0; i < _phases.length; i++)
          ListTile(
            dense: true,
            leading: Icon(
              i < activeIndex || activeIndex == 4
                  ? Icons.check_circle
                  : i == activeIndex
                  ? Icons.sync
                  : Icons.radio_button_unchecked,
              color: i <= activeIndex ? context.semantic(SrTone.success) : null,
              size: 20,
            ),
            title: Text(_phases[i], style: const TextStyle(fontSize: 13)),
          ),
      ],
    );
  }

  /// 앱 전역 실행기가 맡은 작업이면(대시보드 카드 '자세히') 시작·누락 수락도 실행기로 보낸다 — 화면을 닫아도 계속되고
  /// 알림·재시도·목록 새로 고침이 같은 경로로 처리된다.
  bool get _background =>
      widget.rebuild != null &&
      identical(StandaloneRebuildRunner.instance.current, widget.rebuild);

  Widget _localBody() {
    final rebuild = widget.rebuild;
    if (rebuild == null) return const SizedBox.shrink();
    final counts = rebuild.counts();
    final failed = counts['failed_permanent'] ?? 0;
    final executing = rebuild.isExecuting;
    final runner = _background ? StandaloneRebuildRunner.instance : null;
    final unavailable =
        _busy || executing || (rebuild.waitingForWorker && runner == null);
    final remaining =
        (counts['pending'] ?? 0) + (counts['failed_retryable'] ?? 0);
    final at = rebuild.lastProgressAt?.toLocal();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '상태: ${rebuild.stopping
                      ? '중단 확인 중'
                      : runner?.waitingToRetry == true
                      ? '자동 재시도 대기 중'
                      : runner?.retryStopped == true
                      ? '자동 재시도가 멈췄어요. 확인이 필요해요'
                      : rebuild.waitingForWorker
                      ? '다른 작업이 끝나기를 기다리는 중'
                      : _stateLabel(rebuild.state)}',
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                if (runner?.retryNotice != null) Text(runner!.retryNotice!),
                if (rebuild.job?['backup_ref'] != null)
                  Text(
                    '백업: ${rebuild.job!['backup_ref']}',
                    style: const TextStyle(fontSize: 12),
                  ),
                Text(
                  rebuild.countsKnown
                      ? '성공 ${counts['fetched'] ?? 0}건 · 실패 $failed건 · 남은 $remaining건\n'
                            '그대로 둔 기존 신고 ${counts['orphan_preserved'] ?? 0}건'
                      : '진행 건수 확인 중...',
                  style: const TextStyle(fontSize: 12.5),
                ),
                // D217: 개인 완료와 공유 진행을 따로 보인다. 공유 줄은
                // 연동한 폰에만 보인다(서버 요청 0 — 로컬 판정만 읽음).
                FutureBuilder<bool>(
                  future: _mayQuerySharing,
                  builder: (context, snap) {
                    final showSharing =
                        (snap.data ?? false) &&
                        rebuild.sharing != null &&
                        rebuild.sharingProgress.phase !=
                            RebuildSharingPhase.notSelected;
                    final result = rebuild.result;
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          result.personalComplete
                              ? '개인 다시 불러오기가 끝났어요.'
                              : '개인 다시 불러오는 중이에요.',
                          style: const TextStyle(fontSize: 12.5),
                        ),
                        if (showSharing)
                          Text(
                            _sharingLine(rebuild.sharingProgress),
                            style: const TextStyle(fontSize: 12.5),
                          ),
                      ],
                    );
                  },
                ),
                if (at != null)
                  Text(
                    '마지막 진행: ${at.year}-${at.month.toString().padLeft(2, '0')}-${at.day.toString().padLeft(2, '0')} '
                    '${at.hour.toString().padLeft(2, '0')}:${at.minute.toString().padLeft(2, '0')}:${at.second.toString().padLeft(2, '0')}',
                    style: const TextStyle(fontSize: 12),
                  ),
                if (rebuild.notice != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      rebuild.notice!,
                      style: const TextStyle(fontSize: 12.5),
                    ),
                  ),
                const SizedBox(height: 8),
                _phaseRow(
                  rebuild.state,
                  listComplete: rebuild.job?['list_complete'] == 1,
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        if (executing)
          OutlinedButton(
            onPressed: rebuild.stopping ? null : () => rebuild.requestPause(),
            child: Text(rebuild.stopping ? '중단 확인 중...' : '일시정지'),
          ),
        if (!executing && rebuild.manifestFailure?.actionLabel != null)
          FilledButton(
            key: const Key('rebuildRecoveryAction'),
            onPressed: _busy ? null : () => _run(_openLogin),
            child: Text(rebuild.manifestFailure!.actionLabel!),
          ),
        if (!executing &&
            rebuild.manifestFailure?.action == RebuildRecoveryAction.connection)
          OutlinedButton(
            key: const Key('rebuildTakeover'),
            onPressed: _busy ? null : () => _run(_takeOverLocal),
            child: const Text('이 휴대폰으로 공유 옮기기'),
          ),
        if (!executing &&
            !RebuildStates.terminalOk.contains(rebuild.state) &&
            rebuild.manifestFailure == null)
          FilledButton(
            onPressed: unavailable
                ? null
                : () => _background
                      ? StandaloneRebuildRunner.instance.runInBackground()
                      : _run(() async {
                          await rebuild.start(confirmedBy: 'user');
                        }),
            child: Text(
              unavailable
                  ? '상태를 확인하는 중...'
                  : rebuild.state == RebuildStates.required ||
                        rebuild.state == RebuildStates.prerequisitesRequired
                  ? '확인 — 초기화 동기화 시작'
                  : '이어서 진행',
            ),
          ),
        if (failed > 0 && rebuild.state == RebuildStates.validating)
          OutlinedButton(
            onPressed: unavailable
                ? null
                : () => _background
                      ? StandaloneRebuildRunner.instance
                            .acceptGapsInBackground()
                      : _run(() => rebuild.acceptGaps()),
            child: Text('가져오지 못한 $failed건을 확인하고 계속'),
          ),
        // 공유 목록 실패일 때만 실제 재시도로 잇는다. 그 밖에는 시작 확인을 건너뛰지 않게 상태만 다시 읽는다.
        if (!RebuildStates.terminalOk.contains(rebuild.state))
          rebuild.manifestFailure != null
              ? TextButton(
                  onPressed: _busy || executing
                      ? null
                      : () => _run(_retryLocal),
                  child: const Text('다시 시도'),
                )
              : TextButton(
                  onPressed: () => _run(() => rebuild.refresh()),
                  child: const Text('상태 다시 확인'),
                ),
      ],
    );
  }

  Widget _serverBody() {
    if (_serverLoading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_recoveryCode != null) {
      return FilledButton(
        onPressed: _busy
            ? null
            : () => _run(switch (_recoveryCode) {
                'server_login_required' => _openServerLogin,
                'user_token_required' => _openLogin,
                _ => _loadServer,
              }),
        child: Text(switch (_recoveryCode) {
          'server_login_required' => '연결된 기기의 카카오 로그인',
          'user_token_required' => '카카오 로그인 화면으로 이동',
          _ => '다시 시도',
        }),
      );
    }
    final job = _serverJob;
    final state = job?['state']?.toString() ?? 'required';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '상태: ${_stateLabel(state)}',
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 8),
                _phaseRow(state),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        FilledButton(
          onPressed: _busy
              ? null
              : () => _run(() async {
                  final token = await _userToken();
                  final client =
                      widget.serverClient ??
                      const CommunityServerRebuildClient();
                  final res = state == 'paused'
                      ? await client.resume(
                          widget.serverBaseUrl,
                          widget.serverApiKey,
                          token,
                        )
                      : await client.start(
                          widget.serverBaseUrl,
                          widget.serverApiKey,
                          token,
                        );
                  if (!mounted) return;
                  if (res.isOk) {
                    setState(() => _serverJob = res.data);
                    final s = res.data?['state']?.toString();
                    // 서버가 백그라운드로 진행한다 — 시작(또는 이어서 진행)이 받아들여지면 앱은 바로 메인으로 간다(2026-10-11 결정).
                    if (s == 'completed' ||
                        s == 'completed_with_gaps' ||
                        s == 'preparing_backup' ||
                        s == 'running' ||
                        s == 'validating' ||
                        s == 'committing') {
                      await widget.onDone?.call();
                    }
                  } else if (!_handleRecovery(res, token: token)) {
                    setState(() => _error = res.message ?? '서버 초기화를 하지 못했어요.');
                  }
                }),
          child: Text(_busy ? '진행 중...' : '확인 — 초기화 동기화 시작'),
        ),
      ],
    );
  }

  /// D217 공유 진행 한 줄. 개인 결과와 섞지 않고, 성공을 꾸미지 않는다.
  /// 쉬운 말로, 가짜 성공 금지(공유 줄은 연동한 폰에만 보인다).
  String _sharingLine(RebuildSharingProgress progress) =>
      switch (progress.phase) {
        RebuildSharingPhase.notSelected => '',
        RebuildSharingPhase.pending => '공유를 준비하고 있어요.',
        RebuildSharingPhase.confirmed => '공유도 확인됐어요.',
        RebuildSharingPhase.blocked =>
          '공유가 막혀 있어요. 앱은 계속 쓸 수 있어요.',
        RebuildSharingPhase.unknown => '공유 상태를 확인하는 중이에요.',
      };

  String _stateLabel(String state) => switch (state) {
    RebuildStates.required => '필요',
    RebuildStates.prerequisitesRequired => '준비 필요',
    RebuildStates.waitingRetry => '자동 재시도 대기 중',
    RebuildStates.awaitingConfirmation => '확인 대기',
    RebuildStates.preparingBackup => '백업 준비',
    RebuildStates.running => '전체 신고 확인·상세 내용 가져오는 중',
    RebuildStates.validating => '검증 중',
    RebuildStates.committing => '새 형식으로 저장하는 중',
    RebuildStates.completed => '완료',
    RebuildStates.completedWithGaps => '완료(일부는 가져오지 못함)',
    RebuildStates.paused => '일시정지',
    RebuildStates.failed => '실패',
    _ => '상태 확인 필요',
  };
}

/// 안내 문구 카드(업데이트 안내 + 사과 문장) + 보존 항목(또는 이전 DB 를 비운 안내) 카드. 두 화면이 같이 쓴다.
class _RebuildGuideCards extends StatelessWidget {
  const _RebuildGuideCards({required this.isClient, this.legacyReset});

  final bool isClient;
  final Map<String, Object?>? legacyReset;

  @override
  Widget build(BuildContext context) {
    final legacy = legacyReset;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  isClient
                      ? communityRebuildClientGuideText
                      : communityRebuildGuideText,
                  key: const Key('rebuildGuideText'),
                  style: const TextStyle(fontSize: 13, height: 1.5),
                ),
                const SizedBox(height: 8),
                Text(
                  isClient
                      ? communityRebuildApologyText
                      : communityRebuildStandaloneApologyText,
                  key: const Key('rebuildApologyText'),
                  style: const TextStyle(
                    fontSize: 13,
                    height: 1.5,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Text(
              legacy == null
                  ? communityRebuildPreservedText
                  : '$communityRebuildLegacyText'
                        '${legacy['backup'] == null ? '' : '\n백업: ${legacy['backup']}'}',
              key: const Key('rebuildPreservedText'),
              style: const TextStyle(fontSize: 12.5, height: 1.5),
            ),
          ),
        ),
      ],
    );
  }
}

/// Standalone 새 버전 첫 실행 안내(2026-10-11 사용자 결정 — 백그라운드). 한 번만 보인다.
///
/// '확인' 을 누르면 바로 메인으로 가고 다시 불러오기는 백그라운드에서 진행한다(진행: 대시보드 카드·알림).
/// 상태·진행 화면은 대시보드 카드의 '자세히' 로 여는 [CommunityRebuildScreen] 이 그대로 맡는다.
class StandaloneRebuildGuideScreen extends StatelessWidget {
  const StandaloneRebuildGuideScreen({
    super.key,
    this.legacyReset,
    required this.onConfirm,
    this.busy = false,
  });

  final Map<String, Object?>? legacyReset;
  final Future<void> Function() onConfirm;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final sr = context.sr;
    return Scaffold(
      appBar: AppBar(
        title: const Text('신고 내역 다시 불러오기'),
        automaticallyImplyLeading: false,
      ),
      body: SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _RebuildGuideCards(isClient: false, legacyReset: legacyReset),
              const SizedBox(height: 12),
              Text(
                '진행 단계: ${_phases.join(' → ')}. 걸리는 시간은 신고 수와 안전신문고 응답 속도에 따라 달라요.',
                key: const Key('rebuildGuidePhases'),
                style: TextStyle(
                  fontSize: 12.5,
                  height: 1.5,
                  color: sr.textSecondary,
                ),
              ),
              const SizedBox(height: 16),
              FilledButton(
                key: const Key('rebuildGuideConfirm'),
                onPressed: busy ? null : onConfirm,
                child: const Text('확인 — 초기화 동기화 시작'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
