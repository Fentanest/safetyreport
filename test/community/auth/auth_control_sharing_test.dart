import 'dart:async';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/auth_control_adapters.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import '../../support/control_v2_native_process.dart';
import 'auth_fence_fixture.dart';

// Counting delegate to the real host: these tests assert that NO native
// traffic (or no NEW traffic) happens on gated paths. The host is real;
// the counter only observes.
class _CountingHost {
  _CountingHost(this.host);
  final ControlV2NativeProcess host;
  final calls = <String>[];
  Future<Map<Object?, Object?>?> call(
    String method,
    Map<String, Object?> args,
  ) async {
    calls.add(method);
    return host.invoke(method, args);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FenceFixture fixture;
  late ControlV2NativeProcess host;
  late _CountingHost native;
  var opens = 0, activeChecks = 0;
  setUp(() async {
    OwnershipBroker.resetEngineForTest();
    AuthControlSharing.unbind();
    AuthCommitFenceBindings.productBootstrap = null;
    AuthCommitFenceBindings.businessUnits = null;
    AuthCommitFenceBindings.sessionTransitions = null;
    fixture = FenceFixture();
    await fixture.open();
    final executable = Platform.environment['SR_CONTROL_V2_HOST'];
    if (executable == null || !File(executable).existsSync()) {
      throw StateError(
        'SR_CONTROL_V2_HOST must name the actual retained Kotlin host',
      );
    }
    host = await ControlV2NativeProcess.start(executable);
    native = _CountingHost(host);
    AuthControlWiring.invoker = native.call;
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
    await host.close();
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
      // The typed contract requires real v4 UUIDs; the shared seeded
      // fixture value is only valid for the retired v1 double.
      final uuid = controlV2NewNonce();
      await fixture.store.setMeta('db_incarnation', uuid);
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
