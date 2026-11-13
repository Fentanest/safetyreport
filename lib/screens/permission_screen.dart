import 'package:flutter/material.dart';

import '../services/permission_service.dart';

import 'package:provider/provider.dart';

import '../models/app_mode.dart';
import '../providers/report_provider.dart';
import '../main.dart';
import '../theme/sr_colors.dart';
import '../widgets/sr_page_padding.dart';
import '../theme/sr_tokens.dart';

class PermissionScreen extends StatefulWidget {
  /// true면 초기 설정 단계(완료 버튼으로 대시보드 이동), false면 설정 화면 내 탭
  final bool isSetup;
  final VoidCallback? onDone;

  /// 게이트 뒤 진입 순서용 단계 분리 (§6.2):
  /// - `common`: 모드와 무관한 항목(알림 접근·배터리·알림 표시·위치 선택).
  /// - `mode`: 모드 의존 항목(서버 모드 WsService). 이미 허용된 항목은 건너뛴다.
  final PermissionPhase phase;

  const PermissionScreen({
    super.key,
    this.isSetup = false,
    this.onDone,
    this.phase = PermissionPhase.common,
  });

  @override
  State<PermissionScreen> createState() => _PermissionScreenState();
}

/// 권한 요청 단계. OS 별 집합은 [PermissionService] (`supports*`)를 따른다.
enum PermissionPhase { common, mode }

class _PermissionScreenState extends State<PermissionScreen>
    with WidgetsBindingObserver {
  bool _listenerEnabled = false;
  bool _batteryIgnored = false;
  bool _notifGranted = false;
  bool _locationGranted = false;
  bool _wsRunning = false;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _checkAll();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  // 앱이 포그라운드로 돌아올 때 권한 재확인 (설정 화면에서 돌아온 경우)
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _checkAll();
    }
  }

  Future<void> _checkAll() async {
    // 권한 요청·서비스 시작을 기다린 뒤 불리므로 그사이 화면이 닫혔을 수 있다(SQ-B09).
    if (!mounted) return;
    setState(() => _loading = true);
    final results = await Future.wait([
      PermissionService.supportsNotificationListener
          ? PermissionService.isNotificationListenerEnabled()
          : Future.value(true),
      PermissionService.supportsBatteryOptimization
          ? PermissionService.isBatteryOptimizationIgnored()
          : Future.value(true),
      PermissionService.isNotificationPermissionGranted(),
      PermissionService.isLocationPermissionGranted(),
      PermissionService.supportsWsService
          ? PermissionService.isWsServiceRunning()
          : Future.value(false),
    ]);
    if (mounted) {
      setState(() {
        _listenerEnabled = results[0];
        _batteryIgnored = results[1];
        _notifGranted = results[2];
        _locationGranted = results[3];
        _wsRunning = results[4];
        _loading = false;
      });
    }
  }

  bool get _isModePhase => widget.phase == PermissionPhase.mode;

  /// 단계별 필수 판정. 위치(선택)는 제외(일괄 허용은 위치도 요청한다). iOS 에서는 Android 전용 카드를 보지 않는다.
  bool get _allGranted {
    final isStandalone =
        context.read<ReportProvider>().appMode == AppMode.standalone;
    if (_isModePhase) {
      // 모드 의존 보충: 서버 모드에서만 WsService. 이미 허용됐으면 건너뛴다.
      if (isStandalone) return true;
      return PermissionService.supportsWsService ? _wsRunning : true;
    }
    // 위치는 신고 지도 현재 위치 표시용 선택 권한이므로 필수 판정에서 제외한다.
    if (PermissionService.isIOS) return _notifGranted;
    return _listenerEnabled && _batteryIgnored && _notifGranted;
  }

  Future<void> _grantAll() async {
    final isStandalone =
        context.read<ReportProvider>().appMode == AppMode.standalone;
    if (_isModePhase) {
      if (!isStandalone && !_wsRunning) {
        await PermissionService.startWsService();
        await Future.delayed(const Duration(seconds: 1));
        await _checkAll();
      }
      return;
    }
    if (!_notifGranted) {
      await PermissionService.requestNotificationPermission();
      await _checkAll();
    }
    // 위치(선택)도 일괄 허용에 넣는다(2026-11-04 실기기: 버튼을 눌러도 위치만 남음).
    // 앱은 전경 위치(ACCESS_FINE/COARSE)만 쓰므로 백그라운드 위치는 요청하지 않는다.
    // 거부해도 필수 판정(_allGranted)에는 영향이 없다.
    if (!_locationGranted) {
      await PermissionService.requestLocationPermission();
      await _checkAll();
    }
    if (!_batteryIgnored) {
      await PermissionService.requestIgnoreBatteryOptimizations();
      await _checkAll();
    }
    if (!_listenerEnabled) {
      await PermissionService.openNotificationListenerSettings();
      // 돌아오면 didChangeAppLifecycleState에서 재확인
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('권한 설정')),
      body: _buildBody(),
    );
  }

  Widget _buildBody() {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }

    final isStandalone =
        context.select<ReportProvider, AppMode>((p) => p.appMode) ==
        AppMode.standalone;

    return SingleChildScrollView(
      // 시스템 바 여백(SQ-U26).
      padding: srPagePadding(context, const EdgeInsets.all(20)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 안내 박스
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: context.tone(SrTone.primary).background,
              borderRadius: BorderRadius.circular(SrRadius.lg),
              border: Border.all(color: context.tone(SrTone.primary).border),
            ),
            child: Row(
              children: [
                Icon(
                  Icons.info_outline,
                  color: context.tone(SrTone.primary).foreground,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    PermissionService.isIOS
                        ? '동기화 결과를 알림으로 받으려면 알림 표시 권한이 필요해요. 다른 앱의 알림은 읽을 수 없어요.'
                        : '선택한 공식 앱·카카오톡·문자 알림에서 신고번호를 자동으로 찾고,\n동기화 결과를 알림으로 받으려면\n아래 권한이 모두 필요합니다.',
                    style: TextStyle(fontSize: 13, height: 1.5),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 20),

          // 권한 카드들: common 단계는 모드와 무관한 항목만, mode 단계는 모드 의존 항목만.
          // Android 전용(알림 리스너·배터리·WsService)은 iOS 에서 표시·요청하지 않는다.
          // mode 단계에서 이미 허용된 항목은 건너뛴다.
          if (!_isModePhase) ...[
            if (PermissionService.supportsNotificationListener) ...[
              _PermCard(
                icon: Icons.notifications_active,
                title: '알림 접근 권한',
                desc:
                    '선택한 공식 앱·카카오톡·문자 알림에서 신고번호를 자동으로 찾습니다.\n휴대폰 설정에서 직접 허용해 주세요.',
                granted: _listenerEnabled,
                grantedLabel: '활성화됨',
                deniedLabel: '허용 안 됨',
                onGrant: () async {
                  await PermissionService.openNotificationListenerSettings();
                  // 돌아왔을 때 didChangeAppLifecycleState에서 재확인
                },
                buttonLabel: '알림 접근 허용하기',
              ),
              const SizedBox(height: 12),
            ],
            if (PermissionService.supportsBatteryOptimization) ...[
              _PermCard(
                icon: Icons.battery_full,
                title: '배터리 최적화 제외',
                desc: '앱이 꺼져 있어도 알림을 계속 찾으려면\n배터리 최적화에서 제외해야 합니다.',
                granted: _batteryIgnored,
                grantedLabel: '제외됨',
                deniedLabel: '최적화 대상',
                onGrant: () async {
                  await PermissionService.requestIgnoreBatteryOptimizations();
                  await _checkAll();
                },
                buttonLabel: '배터리 최적화 제외 요청',
              ),
              const SizedBox(height: 12),
            ],
            _PermCard(
              icon: Icons.circle_notifications,
              title: PermissionService.isIOS
                  ? '알림 표시 권한'
                  : '알림 표시 권한 (Android 13+)',
              desc: '동기화 후 처리 결과를 알림으로 받으려면\n알림 표시 권한이 필요합니다.',
              granted: _notifGranted,
              grantedLabel: '허용됨',
              deniedLabel: '거부됨',
              onGrant: () async {
                await PermissionService.requestNotificationPermission();
                await _checkAll();
              },
              buttonLabel: '알림 권한 요청',
            ),
            const SizedBox(height: 12),
            _PermCard(
              icon: Icons.my_location,
              title: '위치 권한 (선택)',
              desc:
                  '신고 지도에 내 위치를 표시하는 선택 권한입니다.\n허용하지 않아도 다른 기능은 그대로 쓸 수 있고, 지도의 현재 위치 버튼을 누를 때 다시 물어봅니다.',
              granted: _locationGranted,
              grantedLabel: '허용됨',
              deniedLabel: '미허용',
              onGrant: () async {
                await PermissionService.requestLocationPermission();
                await _checkAll();
              },
              buttonLabel: '위치 권한 요청',
            ),
            const SizedBox(height: 12),
          ],

          // common 단계(설정 탭 포함)는 기존처럼 전 항목 표시.
          // mode 단계는 서버 모드 WsService 미실행 때만 보충 카드를 보인다.
          if ((!_isModePhase &&
                  !widget.isSetup &&
                  !isStandalone &&
                  PermissionService.supportsWsService) ||
              (_isModePhase &&
                  !isStandalone &&
                  !_wsRunning &&
                  PermissionService.supportsWsService)) ...[
            _PermCard(
              icon: Icons.wifi_tethering,
              title: '백그라운드 서버 연결',
              desc:
                  '앱을 닫아도 내 서버의 새 소식을 바로 받으려면\n백그라운드 서비스를 시작해야 합니다.\n상단 상태바에 알림이 계속 표시됩니다.',
              granted: _wsRunning,
              grantedLabel: '실행 중',
              deniedLabel: '중지됨',
              onGrant: () async {
                await PermissionService.startWsService();
                await Future.delayed(const Duration(seconds: 1));
                await _checkAll();
              },
              buttonLabel: '백그라운드 서비스 시작',
            ),
            const SizedBox(height: 28),
          ] else ...[
            const SizedBox(height: 16),
          ],

          // 일괄 허용 버튼
          if (!_allGranted) ...[
            FilledButton.icon(
              icon: _loading
                  ? SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Theme.of(context).colorScheme.onPrimary,
                      ),
                    )
                  : Icon(Icons.shield_outlined, size: 18),
              label: const Text('모든 권한 한 번에 허용하기'),
              style: FilledButton.styleFrom(
                padding: const EdgeInsets.symmetric(vertical: 14),
              ),
              onPressed: _loading ? null : _grantAll,
            ),
            const SizedBox(height: 16),
          ],

          // 전체 상태
          AnimatedContainer(
            duration: const Duration(milliseconds: 300),
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: _allGranted
                  ? context.tone(SrTone.success).background
                  : context.tone(SrTone.warning).background,
              borderRadius: BorderRadius.circular(SrRadius.lg),
              border: Border.all(
                color: _allGranted
                    ? context.tone(SrTone.success).border
                    : context.tone(SrTone.warning).border,
              ),
            ),
            child: Row(
              children: [
                Icon(
                  _allGranted ? Icons.check_circle : Icons.warning_amber,
                  color: _allGranted
                      ? context.tone(SrTone.success).foreground
                      : context.tone(SrTone.warning).foreground,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    PermissionService.isIOS
                        ? (_allGranted
                              ? '동기화 결과를 알림으로 받을 수 있도록 권한을 허용했어요.'
                              : '알림 표시 권한이 꺼져 있어 동기화 결과 알림을 받을 수 없어요.')
                        : _allGranted
                        ? '필수 권한이 모두 허용됐어요. 알림 자동 처리가 켜집니다.'
                        : '허용되지 않은 권한이 있어 알림 자동 처리가 제한될 수 있어요.',
                    style: TextStyle(
                      fontSize: 13,
                      color: _allGranted
                          ? context.tone(SrTone.success).foreground
                          : context.tone(SrTone.warning).foreground,
                    ),
                  ),
                ),
              ],
            ),
          ),

          if (widget.isSetup) ...[
            const SizedBox(height: 20),
            FilledButton(
              onPressed: () {
                if (widget.onDone != null) {
                  widget.onDone!();
                } else {
                  Navigator.of(context).pushAndRemoveUntil(
                    MaterialPageRoute(
                      builder: (_) => const MainNavigationScreen(),
                    ),
                    (_) => false,
                  );
                }
              },
              style: FilledButton.styleFrom(
                padding: const EdgeInsets.symmetric(vertical: 14),
              ),
              child: Text(_allGranted ? '완료' : '나중에 설정하기'),
            ),
          ],
          const SizedBox(height: 12),
          Center(
            child: TextButton.icon(
              icon: Icon(Icons.refresh, size: 16),
              label: const Text('권한 상태 새로고침'),
              onPressed: _checkAll,
            ),
          ),
        ],
      ),
    );
  }
}

class _PermCard extends StatelessWidget {
  final IconData icon;
  final String title;
  final String desc;
  final bool granted;
  final String grantedLabel;
  final String deniedLabel;
  final VoidCallback onGrant;
  final String buttonLabel;

  const _PermCard({
    required this.icon,
    required this.title,
    required this.desc,
    required this.granted,
    required this.grantedLabel,
    required this.deniedLabel,
    required this.onGrant,
    required this.buttonLabel,
  });

  @override
  Widget build(BuildContext context) {
    final color = granted
        ? context.tone(SrTone.success).foreground
        : Theme.of(context).colorScheme.error;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  icon,
                  color: Theme.of(context).colorScheme.primary,
                  size: 22,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    title,
                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: color.withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(SrRadius.pill),
                    border: Border.all(color: color.withValues(alpha: 0.4)),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        granted ? Icons.check_circle : Icons.cancel,
                        size: 12,
                        color: color,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        granted ? grantedLabel : deniedLabel,
                        style: TextStyle(
                          fontSize: SrFontSize.caption,
                          color: color,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              desc,
              style: TextStyle(
                color: context.sr.textSecondary,
                fontSize: 12,
                height: 1.5,
              ),
            ),
            if (!granted) ...[
              const SizedBox(height: 12),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  icon: Icon(Icons.open_in_new, size: 16),
                  label: Text(buttonLabel, style: TextStyle(fontSize: 13)),
                  onPressed: onGrant,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
