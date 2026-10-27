import 'package:flutter/foundation.dart';
import 'package:in_app_update/in_app_update.dart';
import 'package:package_info_plus/package_info_plus.dart';

enum PlayVersionState {
  checking,
  current,
  available,
  downloading,
  downloaded,
  unavailable,
}

class PlayUpdateStatus extends ChangeNotifier {
  PlayUpdateStatus({
    Future<String?> Function()? installer,
    Future<AppUpdateInfo> Function()? check,
    Future<AppUpdateResult> Function()? download,
    Future<void> Function()? complete,
  }) : installer =
           installer ??
           (() async => (await PackageInfo.fromPlatform()).installerStore),
       check = check ?? InAppUpdate.checkForUpdate,
       download = download ?? InAppUpdate.startFlexibleUpdate,
       complete = complete ?? InAppUpdate.completeFlexibleUpdate;
  static final shared = PlayUpdateStatus();
  final Future<String?> Function() installer;
  final Future<AppUpdateInfo> Function() check;
  final Future<AppUpdateResult> Function() download;
  final Future<void> Function() complete;
  PlayVersionState state = PlayVersionState.unavailable;
  bool hasUpdate = false, busy = false, flexibleAllowed = false;
  String? message;
  bool _checking = false;

  String get label => switch (state) {
    PlayVersionState.checking => '확인 중',
    PlayVersionState.current => '이 기기 기준 최신',
    PlayVersionState.available => '새 버전 있음',
    PlayVersionState.downloading => '다운로드 중',
    PlayVersionState.downloaded => '다운로드 완료',
    PlayVersionState.unavailable => '버전 확인 불가',
  };

  /// Caller must own a visible foreground screen (Play API needs an Activity).
  Future<void> refresh({required bool foreground}) async {
    if (!foreground || busy || _checking) return;
    _checking = true;
    state = PlayVersionState.checking;
    message = null;
    notifyListeners();
    try {
      if (await installer() != 'com.android.vending') {
        state = PlayVersionState.unavailable;
        hasUpdate = false;
        return;
      }
      final info = await check();
      flexibleAllowed = info.flexibleUpdateAllowed;
      if (info.installStatus == InstallStatus.downloaded) {
        state = PlayVersionState.downloaded;
      } else if ([
        InstallStatus.downloading,
        InstallStatus.pending,
        InstallStatus.installing,
      ].contains(info.installStatus)) {
        state = PlayVersionState.downloading;
      } else if (info.updateAvailability ==
          UpdateAvailability.updateAvailable) {
        state = PlayVersionState.available;
      } else if (info.updateAvailability ==
          UpdateAvailability.updateNotAvailable) {
        state = PlayVersionState.current;
      } else {
        state = PlayVersionState.unavailable;
      }
      hasUpdate = [
        PlayVersionState.available,
        PlayVersionState.downloading,
        PlayVersionState.downloaded,
      ].contains(state);
    } catch (_) {
      state = PlayVersionState.unavailable;
      hasUpdate = false;
      flexibleAllowed = false;
    } finally {
      _checking = false;
      notifyListeners();
    }
  }

  Future<void> startDownload() async {
    if (busy || state != PlayVersionState.available || !flexibleAllowed) return;
    busy = true;
    state = PlayVersionState.downloading;
    message = null;
    notifyListeners();
    try {
      final result = await download();
      state = result == AppUpdateResult.success
          ? PlayVersionState.downloaded
          : PlayVersionState.available;
      if (result != AppUpdateResult.success) {
        message = result == AppUpdateResult.userDeniedUpdate
            ? '업데이트를 취소했습니다.'
            : '업데이트를 시작하지 못했습니다.';
      }
    } catch (_) {
      state = PlayVersionState.available;
      message = '업데이트를 시작하지 못했습니다.';
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> installDownloaded() async {
    if (busy || state != PlayVersionState.downloaded) return;
    busy = true;
    message = null;
    notifyListeners();
    try {
      await complete();
    } catch (_) {
      message = '설치를 마치지 못했습니다. 다시 시도해 주세요.';
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> openStore(Future<bool> Function() launch) async {
    try {
      if (!await launch()) {
        message = 'Play 스토어를 열지 못했습니다.';
      }
    } catch (_) {
      message = 'Play 스토어를 열지 못했습니다.';
    }
    notifyListeners();
  }
}
