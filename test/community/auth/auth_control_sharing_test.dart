import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/auth_control_adapters.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import '../campaign/control/control_harness.dart';
import '../campaign/control/fake_native.dart';
import 'auth_fence_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FenceFixture fixture;
  late CH control;
  late FakeNative native;
  var opens = 0, activeChecks = 0;
  setUp(() async {
    OwnershipBroker.resetEngineForTest();
    AuthControlSharing.unbind();
    AuthCommitFenceBindings.productBootstrap = null;
    AuthCommitFenceBindings.businessUnits = null;
    AuthCommitFenceBindings.sessionTransitions = null;
    fixture = FenceFixture();
    await fixture.open();
    control = await CH.createUnbound();
    native = FakeNative(control);
    AuthControlWiring.invoker = native.invoke;
    opens = 0;
    activeChecks = 0;
    registerM1fAuthProduct(
      openStore: () async {
        opens++;
        return fixture.store;
      },
    );
  });
  tearDown(() async {
    AuthControlSharing.unbind();
    AuthControlWiring.invoker = null;
    AuthCommitFenceBindings.productBootstrap = null;
    AuthCommitFenceBindings.businessUnits = null;
    AuthCommitFenceBindings.sessionTransitions = null;
    await control.dispose();
    await fixture.close();
  });

  test('unassembled service cannot open DB or create a native root', () async {
    await expectLater(
      AuthProductLifecycle.ensureInstalled(),
      throwsA(waitCode('sharing_status_unavailable')),
    );
    expect(opens, 0);
    expect(native.calls, isEmpty);
  });
  test('unselected auth preparation performs native0 and DB open0', () async {
    AuthControlSharing.bind(
      service: Object(),
      mayQueryServer: () async => false,
      isSharingActive: () async {
        activeChecks++;
        return true;
      },
    );
    await expectLater(
      AuthProductLifecycle.ensureInstalled(),
      throwsA(waitCode('sharing_not_allowed')),
    );
    expect(opens, 0);
    expect(activeChecks, 0);
    expect(native.calls, isEmpty);
  });
  test(
    'chosen auth preparation does not query active sharing and cannot deadlock it',
    () async {
      AuthControlSharing.bind(
        service: Object(),
        mayQueryServer: () async => true,
        isSharingActive: () async {
          activeChecks++;
          return false;
        },
      );
      await AuthProductLifecycle.ensureInstalled();
      expect(AuthCommitFenceBindings.sessionTransitions, isNotNull);
      expect(
        activeChecks,
        0,
        reason: 'auth preparation must not call its own server checker',
      );
      expect(opens, 1);
      final before = native.calls.length;
      var bodies = 0;
      await expectLater(
        AuthCommitFenceBindings.businessUnits!.withUnit('db-1', (_) async {
          bodies++;
        }),
        throwsA(waitCode('sharing_not_allowed')),
      );
      expect(bodies, 0);
      expect(activeChecks, 1);
      expect(
        native.calls.length,
        before,
        reason: 'normal shared work denied before native',
      );
    },
  );
  test(
    'changing assembled service while checking invalidates the old answer',
    () async {
      final answer = Completer<bool>();
      AuthControlSharing.bind(
        service: Object(),
        mayQueryServer: () => answer.future,
        isSharingActive: () async => false,
      );
      final check = AuthControlSharing.requirePreparation();
      AuthControlSharing.bind(
        service: Object(),
        mayQueryServer: () async => false,
        isSharingActive: () async => false,
      );
      answer.complete(true);
      await expectLater(check, throwsA(waitCode('sharing_scope_changed')));
      expect(native.calls, isEmpty);
    },
  );
}
