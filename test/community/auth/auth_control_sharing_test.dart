import 'dart:async';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/auth_control_adapters.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import '../../support/auth_product_host_fixture.dart';
import 'auth_fence_fixture.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/creation_identity_reader.dart';
import 'package:safetyreport/community/auth/bootstrap_first_bind.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FenceFixture fixture;
  late String dbUuid;
  late AuthProductHostFixture control;
  final calls = <String>[];
  var opens = 0, activeChecks = 0;
  setUp(() async {
    OwnershipBroker.resetEngineForTest();
    AuthControlSharing.unbind();
    AuthCommitFenceBindings.productBootstrap = null;
    AuthCommitFenceBindings.businessUnits = null;
    AuthCommitFenceBindings.sessionTransitions = null;
    // The product's creation reader opens the store file through the global factory (the plugin's on a phone).
    databaseFactory = databaseFactoryFfi;
    fixture = FenceFixture();
    await fixture.open();
    // The store's own genesis D from its creation record (CREATION-SCOPE: D = meta.db_incarnation, written with
    // the creation receipt). FenceFixture.open overwrote meta.db_incarnation with a placeholder ('db-1'); this
    // test restores the genesis D because the product's first bind binds native to exactly that D.
    dbUuid = (await FileCreationIdentityReader(
      logicalStore: fixture.store.path,
      scopeRoot: fixture.store.creationScopeRoot,
    ).readCurrent() as CreationIdentityPresent).dbUuid;
    await fixture.store.setMeta('db_incarnation', dbUuid);
    await fixture.store.db.update('auth_authority', {
      'db_incarnation': dbUuid,
    }, where: 'id=1');
    control = await AuthProductHostFixture.createUnbound();
    calls.clear();
    control.beforeCall = (method, args) => calls.add(method);
    AuthControlWiring.invoker = control.invoke;
    opens = 0;
    activeChecks = 0;
    registerM1fAuthProduct(
      openStore: () async {
        opens++;
        return fixture.store;
      },
    );
  });
  // 원래 순서(아래 정리 → fixture 검증·DB 닫기 → 폴더 삭제)를 지키고, 아래 정리가
  // 던져도 fixture를 닫고 폴더를 지운다.
  tearDown(
    () => closeFenceAfter(() => fixture, () async {
      AuthControlSharing.unbind();
      AuthControlWiring.invoker = null;
      AuthCommitFenceBindings.productBootstrap = null;
      AuthCommitFenceBindings.businessUnits = null;
      AuthCommitFenceBindings.sessionTransitions = null;
      await control.dispose();
    }),
  );

  test('unassembled service cannot open DB or create a native root', () async {
    await expectLater(
      AuthProductLifecycle.ensureInstalled(),
      throwsA(waitCode('sharing_status_unavailable')),
    );
    expect(opens, 0);
    expect(calls, isEmpty);
    expect(
      File('${control.host.directory.path}/android-control.db').existsSync(),
      isFalse,
    );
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
    expect(calls, isEmpty);
    expect(
      File('${control.host.directory.path}/android-control.db').existsSync(),
      isFalse,
    );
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
      final before = calls.length;
      var bodies = 0;
      await expectLater(
        AuthCommitFenceBindings.businessUnits!.withUnit(
          dbUuid,
          (_) async {
            bodies++;
          },
        ),
        throwsA(waitCode('sharing_not_allowed')),
      );
      expect(bodies, 0);
      expect(activeChecks, 1);
      expect(
        calls.length,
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
      expect(calls, isEmpty);
    },
  );
}
