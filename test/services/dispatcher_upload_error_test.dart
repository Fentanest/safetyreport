// OPTLINK-BACKFILL-3X ③: 예약 작업(공유 업로드) 안의 예외는 삼키지 않는다.
// 예전에는 업로드 작업의 바깥 catch가 false를 돌려 디스패처가 'deferred'로 받고
// WorkManager에 성공(true)으로 보고했다. 디스패처 본문의 catch도 원 오류를 다시
// 던지지 않아 dispatch_exception 기록에 닿지 않았다.
// 이제 원 오류가 dispatch_exception으로 기록되고, Exception은 실패(false),
// Error는 다시 던져진다 — 그 기록·보고는 runLegacyBackgroundTask(:55-91)가 한다.
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:safetyreport/community/upload/community_schedule.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/background_login_check.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    PackageInfo.setMockInitialValues(
      appName: 'safetyreport',
      packageName: 'x',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
    );
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.secureStorageV10Migrated: true,
      AppPrefsKeys.sharingSelected: true,
    });
  });
  tearDown(() {
    communityUploadTaskForTest = null;
  });

  // runLegacyBackgroundTask(engine-orphan 소유)는 이 시험 환경에서 소유 제어 정리를
  // 끝낼 수 없어 결과가 늘 false다. 그래서 이 갈래가 고친 디스패처 본문의 값을 본다:
  // 원 오류가 그대로 올라가야 바깥 진입이 dispatch_exception으로 기록한다.
  test('an exception in the upload task reaches the outer entry unchanged', () async {
    communityUploadTaskForTest = (_) async => throw StateError('upload exploded');
    await expectLater(
      dispatchFixedBackgroundTask(communityPeriodicTaskName),
      throwsA(
        isA<StateError>().having((e) => e.message, 'message', 'upload exploded'),
      ),
    );
  });

  test('an Error in the upload task reaches the outer entry unchanged', () async {
    communityUploadTaskForTest = (_) async => throw ArgumentError('bad state');
    await expectLater(
      dispatchFixedBackgroundTask(communityPeriodicTaskName),
      throwsA(isA<ArgumentError>()),
    );
  });

  test('a normal upload task result is unchanged', () async {
    communityUploadTaskForTest = (_) async => true;
    expect(
      await dispatchFixedBackgroundTask(communityPeriodicTaskName),
      'executed',
    );
    communityUploadTaskForTest = (_) async => false;
    expect(
      await dispatchFixedBackgroundTask(communityPeriodicTaskName),
      'deferred',
    );
  });
}
