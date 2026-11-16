import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/auth_control_adapters.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/v3/product_authority.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import '../../support/control_v2_native_process.dart';
import '../../support/fixture_first_bind.dart';

const _db = '30000000-0000-4000-8000-000000000041';
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late CommunityStore store;
  late ControlV2NativeProcess host;
  late CampaignControlClient client;
  late SharingStatusService sharing;
  final methods = <String>[];
  var opens = 0, activeChecks = 0;
  var active = false;
  String? physicalSessionOwner;
  var session = const ExternalAuthSession(
    ownerId: 'A',
    loginInstance: 'A-1',
    usable: true,
  );
  setUp(() async {
    final path = Platform.environment['SR_CONTROL_V2_HOST'];
    if (path == null || !File(path).existsSync()) {
      throw StateError('actual_native_host_required');
    }
    sqfliteFfiInit();
    SharedPreferences.setMockInitialValues({});
    OwnershipBroker.resetEngineForTest();
    AuthCommitFenceBindings.sessionTransitions = null;
    AuthCommitFenceBindings.businessUnits = null;
    AuthCommitFenceBindings.productBootstrap = null;
    AuthControlSharing.unbind();
    directory = await Directory.systemTemp.createTemp('auth-recovery-safety-');
    store = await CommunityStore.open(scopeRoot: '${'${directory.path}/community.db'}.scope',
      path: '${directory.path}/community.db',
      factory: databaseFactoryFfi,
    );
    await store.setMeta('db_incarnation', _db);
    await store.db.execute('CREATE TABLE personal_probe(value TEXT)');
    host = await ControlV2NativeProcess.start(path);
    methods.clear();
    opens = activeChecks = 0;
    active = false;
    physicalSessionOwner = null;
    session = const ExternalAuthSession(
      ownerId: 'A',
      loginInstance: 'A-1',
      usable: true,
    );
    sharing = SharingStatusService(
      serverCheck: () async {
        activeChecks++;
        return active
            ? SharingServerDecision.allowed
            : SharingServerDecision.unknown;
      },
    );
    AuthControlSharing.bind(
      service: sharing,
      mayQueryServer: sharing.mayQueryServer,
      isSharingActive: sharing.isSharingActive,
    );
    AuthControlWiring.invoker = (method, args) {
      methods.add(method);
      return host.invoke(method, args);
    };
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AuthSessionWriterLatch.channel, (call) async {
          final id = (call.arguments as Map)['lease_id'] as String;
          if (call.method == 'authLockSessionAcquire') {
            if (physicalSessionOwner != null && physicalSessionOwner != id) {
              return false;
            }
            physicalSessionOwner = id;
            return true;
          }
          if (call.method == 'authLockSessionRelease') {
            expect(physicalSessionOwner, id);
            physicalSessionOwner = null;
            return null;
          }
          throw MissingPluginException();
        });
    client = CampaignControlClient(
      AuthControlWiring.invoker!,
      newRequestId: controlV2NewNonce,
    );
    registerM1fAuthProduct(
      openStore: () async {
        opens++;
        return store;
      },
    );
  });
  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AuthSessionWriterLatch.channel, null);
    AuthControlSharing.unbind();
    AuthControlWiring.invoker = null;
    AuthCommitFenceBindings.sessionTransitions = null;
    AuthCommitFenceBindings.businessUnits = null;
    AuthCommitFenceBindings.productBootstrap = null;
    await host.close();
    await CommunityStore.closeForTest(store.path);
    await directory.delete(recursive: true);
  });
  Future<void> seedExistingVerifiedDb() async {
    await sharing.markSharingSelected();
    final boot = await AuthControlBootstrap(
      firstBind: FixtureFirstBind(),
      client: client,
      bootstrapDb: () async => _db,
      newId: controlV2NewNonce,
    ).run(endCapabilityOnFailure: true);
    expect(boot.status, ControlBootstrapStatus.ran);
    await store.db.execute(AuthCommitFence.schema);
    await store.db.insert('auth_authority', {
      'id': 1,
      'format_version': 1,
      'db_incarnation': _db,
      'auth_generation': 1,
      'phase': 'stable',
      'owner_id': 'A',
      'login_instance': 'A-1',
    });
    await AuthProductLifecycle.ensureInstalled();
    expect(
      activeChecks,
      0,
      reason: 'preparation cannot await the active gate it restores',
    );
  }

  Future<AuthAuthoritySnapshot> makeRealPreparedPending() async {
    await store.db.execute(
      "CREATE TRIGGER fail_finish BEFORE UPDATE ON auth_authority WHEN NEW.phase!='transitioning' BEGIN SELECT RAISE(ABORT,'fixture finish cut'); END",
    );
    await expectLater(
      AuthCommitFenceBindings.sessionTransitions!.apply(
        AuthSessionChange(AuthTransitionTarget.login('B', 'B-1')),
        effect: () async {
          session = const ExternalAuthSession(
            ownerId: 'B',
            loginInstance: 'B-1',
            usable: true,
          );
        },
        readSession: () async => session,
      ),
      throwsA(isA<AuthStorageWait>()),
    );
    final row = (await AuthCommitFence(
      store: store,
      dbUuid: _db,
    ).readAuthority())!;
    expect(row.phase, AuthPhase.transitioning);
    expect(await store.db.query('auth_transition_preparation'), hasLength(1));
    await store.db.execute('DROP TRIGGER fail_finish');
    return row;
  }

  test(
    'case41 Ready DB recovers exact original auth pending without active admission',
    () async {
      await seedExistingVerifiedDb();
      final pending = await makeRealPreparedPending();
      final originalDescriptor = pending.row['target_descriptor'];
      final before = methods.length;
      active = true;
      var bodies = 0;
      await expectLater(
        NormalProductAuthority.run(
          store: store,
          owner: 'B',
          readSession: () async => session,
          isSharingActive: sharing.isSharingActive,
          body: (_) async {
            bodies++;
          },
        ),
        throwsA(isA<AuthFenceWait>()),
      );
      expect(bodies, 0);
      expect(
        methods.length,
        before,
        reason: 'pending normal upload fails before native admission',
      );
      active = false;
      activeChecks = 0;
      AuthCommitFenceBindings.sessionTransitions = null;
      AuthCommitFenceBindings.businessUnits = null;
      expect(
        await AuthProductLifecycle.start(readSession: () async => session),
        AuthStartupRecovery.completed,
      );
      final after = (await AuthCommitFence(
        store: store,
        dbUuid: _db,
      ).readAuthority())!;
      expect(after.phase, AuthPhase.stable);
      expect(after.generation, pending.generation);
      expect(after.row['last_completed_op_id'], pending.pendingOpId);
      expect(after.row['last_completed_descriptor'], originalDescriptor);
      expect(after.ownerId, 'B');
      expect(activeChecks, 0);
      expect(OwnershipBroker.engine.pendingCleanups, isEmpty);
      expect(client.transport.pendingCount, 0);
    },
  );
  test(
    'case41 missing original preparation never invents stable or a new account effect',
    () async {
      await seedExistingVerifiedDb();
      final pending = await makeRealPreparedPending();
      await store.db.delete('auth_transition_preparation');
      AuthCommitFenceBindings.sessionTransitions = null;
      AuthCommitFenceBindings.businessUnits = null;
      expect(
        await AuthProductLifecycle.start(readSession: () async => session),
        AuthStartupRecovery.pending,
      );
      final after = (await AuthCommitFence(
        store: store,
        dbUuid: _db,
      ).readAuthority())!;
      expect(after.stamp, pending.stamp);
      expect(after.pendingOpId, pending.pendingOpId);
      expect(activeChecks, 0);
    },
  );
  test(
    'case43 unselected actual corrupt control bytes are untouched and personal SQL continues',
    () async {
      final control = File('${host.directory.path}/android-control.db');
      final bytes = [0x53, 0x52, 0, 0xff, 0x41];
      await control.writeAsBytes(bytes, flush: true);
      await expectLater(
        AuthProductLifecycle.start(readSession: () async => session),
        throwsA(isA<AuthFenceWait>().having((e) => e.code, 'code', 'sharing_not_allowed')),
      );
      expect(methods, isEmpty);
      expect(opens, 0);
      await SyncOperationAdmission.runPersonal(
        () => store.db.insert('personal_probe', {'value': 'saved'}),
        -1,
        openStore: () async => store,
      );
      expect(await store.db.query('personal_probe'), [
        {'value': 'saved'},
      ]);
      expect(await control.readAsBytes(), bytes);
      expect(methods, isEmpty);
    },
  );
  test(
    'case43 selected native Fault never becomes personal admission failure',
    () async {
      final control = File('${host.directory.path}/android-control.db');
      final bytes = [0x53, 0x52, 0, 0xff, 0x43];
      await control.writeAsBytes(bytes, flush: true);
      await sharing.markSharingSelected();
      await expectLater(
        AuthProductLifecycle.start(readSession: () async => session),
        throwsA(isA<AuthControlInstallationWait>().having((e) => e.code, 'code', 'native_Fault')),
      );
      expect(methods, isNotEmpty);
      expect(AuthCommitFenceBindings.sessionTransitions, isNull);
      await SyncOperationAdmission.runPersonal(
        () => store.db.insert('personal_probe', {'value': 'saved-after-fault'}),
        -1,
        openStore: () async => store,
      );
      expect(await store.db.query('personal_probe'), [
        {'value': 'saved-after-fault'},
      ]);
      expect(await control.readAsBytes(), bytes);
    },
  );
}
