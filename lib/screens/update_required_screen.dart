import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:in_app_update/in_app_update.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../community/update_requirement.dart';
import '../services/community_auth_service.dart';
import '../services/app_exit.dart';
import '../services/app_store_links.dart';

/// 필수 버전 잠금 화면(CLIENT-RULES 6절·11절 문구). 로컬 자료는 지우지 않는다.
///
/// 업데이트 버튼: Play 설치본이면 Play In-App Updates **즉시 업데이트**를 먼저 시도하고, 안 되면 서버가 준
/// `url.mobile`(없으면 Play 스토어). GitHub APK 설치본은 GitHub 릴리스 주소를 연다.
///
/// 카카오 로그인이 끊겼으면 잠금을 풀 확인(status)을 받을 수 없으므로, 이 화면에서도 카카오 로그인·재로그인을 연다(D3).
class UpdateRequiredScreen extends StatefulWidget {
  const UpdateRequiredScreen({super.key, required this.requirement, this.auth});

  final UpdateRequirement requirement;

  /// 카카오 로그인(없으면 앱 공용 인스턴스).
  final CommunityAuthService? auth;

  /// 시험용 주입: 설치 출처(`com.android.vending` 이면 Play).
  @visibleForTesting
  static Future<String?> Function()? installerForTest;

  /// 시험용 주입: 즉시 업데이트 시도(성공하면 true).
  @visibleForTesting
  static Future<bool> Function()? immediateUpdateForTest;

  /// 시험용 주입: 주소 열기.
  @visibleForTesting
  static Future<bool> Function(Uri uri)? launcherForTest;

  @override
  State<UpdateRequiredScreen> createState() => _UpdateRequiredScreenState();
}

const _playInstaller = 'com.android.vending';

/// 업데이트 주소 고르기(시험 가능하게 뺀 순수 함수).
/// 2026-10-25 사용자 결정으로 배포는 Google Play 하나다(GitHub 레포 비공개 전환, APK 배포 중단) —
/// Android는 설치 출처와 관계없이 Play 주소로 보낸다. iOS 주소는 발급 전이다. [installer] 는 호출부 호환을 위해 남긴다.
Uri updateTarget(UpdateRequirement requirement, String? installer) {
  final uri = AppStoreLinks.updateTarget(requirement.url);
  if (uri == null) {
    throw UnsupportedError('App Store address is not configured');
  }
  return uri;
}

class _UpdateRequiredScreenState extends State<UpdateRequiredScreen> {
  bool _busy = false;
  String? _error;

  Future<String?> _installer() async {
    final injected = UpdateRequiredScreen.installerForTest;
    if (injected != null) return injected();
    try {
      return (await PackageInfo.fromPlatform()).installerStore;
    } catch (_) {
      return null;
    }
  }

  Future<bool> _immediateUpdate() async {
    final injected = UpdateRequiredScreen.immediateUpdateForTest;
    if (injected != null) return injected();
    if (defaultTargetPlatform != TargetPlatform.android) return false;
    try {
      final info = await InAppUpdate.checkForUpdate();
      if (info.updateAvailability != UpdateAvailability.updateAvailable ||
          !info.immediateUpdateAllowed) {
        return false;
      }
      return await InAppUpdate.performImmediateUpdate() ==
          AppUpdateResult.success;
    } catch (_) {
      return false;
    }
  }

  bool _loginBusy = false;

  CommunityAuthService get _auth =>
      widget.auth ?? CommunityAuthService.instance;

  Future<void> _login() async {
    if (_loginBusy) return;
    setState(() {
      _loginBusy = true;
      _error = null;
    });
    try {
      final outcome = await _auth.startLogin();
      if (outcome != CommunityStartOutcome.launched && mounted) {
        setState(() => _error = '카카오 로그인 화면을 열지 못했어요. 잠시 뒤 다시 눌러 주세요.');
      }
    } catch (_) {
      if (mounted) {
        setState(() => _error = '카카오 로그인 화면을 열지 못했어요. 잠시 뒤 다시 눌러 주세요.');
      }
    } finally {
      if (mounted) setState(() => _loginBusy = false);
    }
  }

  /// 로그인 버튼 문구(로그인이 필요 없으면 null).
  static String? _loginLabel(CommunityAccountPhase phase) => switch (phase) {
    CommunityAccountPhase.disconnected => '카카오 로그인',
    CommunityAccountPhase.reauthRequired => '카카오 다시 로그인',
    CommunityAccountPhase.awaitingBrowser => '카카오 로그인 다시 열기',
    _ => null,
  };

  Widget _loginSection(BuildContext context) {
    final theme = Theme.of(context);
    return ValueListenableBuilder<CommunityAuthState>(
      valueListenable: _auth.state,
      builder: (context, auth, _) {
        final label = _loginLabel(auth.phase);
        if (label == null) return const SizedBox.shrink();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const SizedBox(height: 16),
            Text(
              '업데이트를 마쳤다면 카카오 로그인을 해 주세요. 로그인하면 바로 다시 확인해요.',
              key: const Key('updateRequiredLoginHint'),
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall,
            ),
            const SizedBox(height: 8),
            OutlinedButton(
              key: const Key('updateRequiredKakaoLogin'),
              onPressed: _loginBusy ? null : _login,
              child: Text(label),
            ),
          ],
        );
      },
    );
  }

  Future<void> _update() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final installer = await _installer();
      final fromPlay =
          installer == null || installer.isEmpty || installer == _playInstaller;
      if (fromPlay && await _immediateUpdate()) return;
      final uri = updateTarget(widget.requirement, installer);
      final launcher =
          UpdateRequiredScreen.launcherForTest ??
          (u) => launchUrl(u, mode: LaunchMode.externalApplication);
      if (!await launcher(uri) && mounted) {
        setState(() => _error = '업데이트 화면을 열지 못했어요. 잠시 뒤 다시 눌러 주세요.');
      }
    } catch (_) {
      if (mounted) {
        setState(() => _error = '업데이트 화면을 열지 못했어요. 잠시 뒤 다시 눌러 주세요.');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final req = widget.requirement;
    // D361: 이 기기에서 열 업데이트 주소가 없으면(App Store 발급 전 iOS)
    // 버튼을 그리지 않고 출시 준비 안내를 보인다. 주소가 있으면 기존과 같다.
    final updateUri = AppStoreLinks.updateTarget(req.url);
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) AppExit.closeThenPop();
      },
      child: Scaffold(
        key: const Key('updateRequiredScreen'),
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Icon(
                    Icons.system_update,
                    size: 56,
                    color: theme.colorScheme.primary,
                  ),
                  const SizedBox(height: 16),
                  Text(
                    '앱을 업데이트해 주세요',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.titleLarge,
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    '이 버전으로는 더 이상 신고를 공유할 수 없어요. 최신 버전으로 업데이트하면 이어서 쓸 수 있어요. '
                    '휴대폰에 저장된 신고 내용은 그대로 남아 있어요.',
                    textAlign: TextAlign.center,
                    style: TextStyle(height: 1.5),
                  ),
                  if (req.minVersion != null) ...[
                    const SizedBox(height: 12),
                    Text(
                      '필요한 버전: ${req.minVersion} 이상',
                      key: const Key('updateRequiredVersion'),
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ],
                  if (req.message != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      req.message!,
                      key: const Key('updateRequiredMessage'),
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                  const SizedBox(height: 24),
                  if (updateUri == null)
                    const Text(
                      'App Store 출시를 준비하고 있어요. 출시되면 이 화면에서 바로 업데이트할 수 있어요.',
                      key: Key('updateRequiredNoStoreNotice'),
                      textAlign: TextAlign.center,
                      style: TextStyle(height: 1.5),
                    )
                  else
                    FilledButton(
                      key: const Key('updateRequiredButton'),
                      onPressed: _busy ? null : _update,
                      child: _busy
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Text('업데이트'),
                    ),
                  _loginSection(context),
                  if (_error != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      _error!,
                      textAlign: TextAlign.center,
                      style: TextStyle(color: theme.colorScheme.error),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
