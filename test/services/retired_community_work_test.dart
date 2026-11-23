import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/services/background_login_check.dart';
import 'package:safetyreport/services/retired_community_work.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'exact retired names return before auth callbacks, storage and native',
    () async {
      AuthCommitFenceBindings.productBootstrap = null;
      AuthCommitFenceBindings.businessUnits = null;
      AuthCommitFenceBindings.sessionTransitions = null;
      var nativeCalls = 0;
      const control = MethodChannel(
        'com.fentanest.mysafetyreport/campaign_control_v2',
      );
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(control, (_) async {
        nativeCalls++;
        throw StateError('retired_control');
      });
      addTearDown(() => messenger.setMockMethodCallHandler(control, null));
      for (final task in [
        'community-campaign-wake',
        'campaign-control-recovery-v2',
        'campaign-control-drain-v2',
      ]) {
        expect(isRetiredCommunityWork(task), isTrue);
        expect(await runLegacyBackgroundTask(task), isTrue);
        expect(await dispatchFixedBackgroundTask(task), 'feature_retired');
      }
      final result = await dispatchCampaignWake({
        'campaignBootstrap': true,
      }, openStore: () => throw StateError('retired_store'));
      expect(result, isA<NotAdmitted>());
      expect(nativeCalls, 0);
      expect(AuthCommitFenceBindings.productBootstrap, isNull);
      expect(AuthCommitFenceBindings.businessUnits, isNull);
      expect(AuthCommitFenceBindings.sessionTransitions, isNull);
    },
  );
  test('normal and unknown names do not become blanket tombstones', () {
    for (final task in [
      'community-upload-periodic',
      'notification-recovery',
      'background-login-check',
      'community-status',
      'unknown',
      'community-campaign-wake-other',
    ]) {
      expect(isRetiredCommunityWork(task), isFalse);
    }
  });
}
