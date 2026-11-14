import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/community_wiring.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/upload_hooks.dart';

class _NoStore implements CommunityStore {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('unselected_db_io');
}

class _NoGate implements CommunityGate {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('unselected_gate_io');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    SharingScope.resetForTest();
    SharingStarter.resetForTest();
  });
  tearDown(() {
    AuthControlSharing.unbind();
    SharingScope.resetForTest();
    SharingStarter.resetForTest();
  });
  test(
    'FLOW instance is preserved; unselected wire/catchup/wake/job performs no I/O',
    () async {
      var checks = 0;
      final instance = SharingStatusService(
        serverCheck: () async {
          checks++;
          return SharingServerDecision.allowed;
        },
      );
      var recovered = 0;
      CommunityWiring.wire(
        communityGate: _NoGate(),
        store: _NoStore(),
        assembledSharingStatus: instance,
        mayQueryServer: () async => false,
        isSharingActive: () async => false,
        recoverPendingSharing: () async {
          recovered++;
        },
      );
      expect(identical(CommunityWiring.sharingStatus, instance), isTrue);
      await CommunityUploadHooks.registerBackgroundJobs!();
      await CommunityUploadHooks.catchUp!('resume');
      await CommunityUploadHooks.resendFineEstimate!();
      CommunityUploadHooks.wakeUpload!('foreground');
      await Future<void>.delayed(Duration.zero);
      expect(recovered, 0);
      expect(checks, 0);
      await CommunityUploadHooks.prepareCollectionUploadPump!();
      await Future<void>.delayed(Duration.zero);
      expect(checks, 0);
      expect(await AuthControlSharing.mayPrepare(), isFalse);
      expect(await AuthControlSharing.mayRunBusiness(), isFalse);
    },
  );
  test(
    'missing binding does not become upload permission or a default service',
    () async {
      CommunityWiring.wire(communityGate: _NoGate(), store: _NoStore());
      expect(CommunityWiring.sharingStatus, isNull);
      await expectLater(
        CommunityUploadHooks.registerBackgroundJobs!(),
        throwsStateError,
      );
      await expectLater(
        CommunityUploadHooks.catchUp!('resume'),
        throwsStateError,
      );
    },
  );
}
