import 'package:flutter_test/flutter_test.dart';
import 'package:in_app_update/in_app_update.dart';
import 'package:safetyreport/services/play_update_status.dart';

AppUpdateInfo info({
  UpdateAvailability availability = UpdateAvailability.updateAvailable,
  InstallStatus install = InstallStatus.unknown,
}) => AppUpdateInfo(
  updateAvailability: availability,
  immediateUpdateAllowed: false,
  immediateAllowedPreconditions: [],
  flexibleUpdateAllowed: true,
  flexibleAllowedPreconditions: [],
  availableVersionCode: 99,
  installStatus: install,
  packageName: 'synthetic',
  clientVersionStalenessDays: null,
  updatePriority: 0,
);
void main() {
  test('no Activity or non-Play install never invokes update API', () async {
    var called = 0;
    final status = PlayUpdateStatus(
      installer: () async => 'adb',
      check: () async {
        called++;
        return info();
      },
    );
    await status.refresh(foreground: false);
    expect(called, 0);
    await status.refresh(foreground: true);
    expect(called, 0);
    expect(status.state, PlayVersionState.unavailable);
  });
  test(
    'only Play updateNotAvailable is considered current for this device',
    () async {
      final status = PlayUpdateStatus(
        installer: () async => 'com.android.vending',
        check: () async =>
            info(availability: UpdateAvailability.updateNotAvailable),
      );
      await status.refresh(foreground: true);
      expect(status.state, PlayVersionState.current);
      expect(status.hasUpdate, false);
      final unknown = PlayUpdateStatus(
        installer: () async => 'com.android.vending',
        check: () async => info(availability: UpdateAvailability.unknown),
      );
      await unknown.refresh(foreground: true);
      expect(unknown.state, PlayVersionState.unavailable);
    },
  );
  test(
    'cancel preserves update action; successful download waits for explicit installation',
    () async {
      var result = AppUpdateResult.userDeniedUpdate, installed = 0;
      final status = PlayUpdateStatus(
        installer: () async => 'com.android.vending',
        check: () async => info(),
        download: () async => result,
        complete: () async {
          installed++;
        },
      );
      await status.refresh(foreground: true);
      expect(status.hasUpdate, true);
      await status.startDownload();
      expect(status.state, PlayVersionState.available);
      expect(installed, 0);
      result = AppUpdateResult.success;
      await status.startDownload();
      expect(status.state, PlayVersionState.downloaded);
      expect(installed, 0);
      await status.installDownloaded();
      expect(installed, 1);
    },
  );
  test(
    'downloaded update is restored by querying Play after process restart',
    () async {
      final status = PlayUpdateStatus(
        installer: () async => 'com.android.vending',
        check: () async => info(install: InstallStatus.downloaded),
      );
      await status.refresh(foreground: true);
      expect(status.state, PlayVersionState.downloaded);
      expect(status.hasUpdate, true);
    },
  );
}
