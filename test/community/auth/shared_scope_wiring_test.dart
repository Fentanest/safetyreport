import 'dart:async';
import 'dart:io';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/shared_scope_assessment.dart';
import 'package:safetyreport/community/auth/shared_scope_wiring.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/services/community_auth_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late CommunityStore store;
  late OwnershipBroker broker;
  late CommunityAuthService auth;
  var server = 0;
  Future<SharedLocalEvidence> local() async => const SharedLocalEvidence(
    memberId: '910001',
    ownerRevision: 'owner-revision',
    databasePath: '/personal.db',
    databaseIdentity: 'original-file',
    configurationRevision: 1,
    personalChangeState: PersonalChangeState.none,
  );
  setUp(() async {
    sqfliteFfiInit();
    directory = await Directory.systemTemp.createTemp('shared-scope-wiring-');
    store = await CommunityStore.open(scopeRoot: '${'${directory.path}/community.db'}.scope',
      path: '${directory.path}/community.db',
      factory: databaseFactoryFfi,
    );
    broker = OwnershipBroker();
    auth = CommunityAuthService();
    server = 0;
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    SharingScope.resetForTest();
  });
  tearDown(() async {
    SharingScope.resetForTest();
    await CommunityStore.closeForTest(store.path);
    await directory.delete(recursive: true);
  });
  SharingStatusService service() => SharingStatusService(
    serverCheck: () async {
      server++;
      return SharingServerDecision.allowed;
    },
  );
  SharedScopeReader reader() => assembleSharedScopeReader(
    store: store,
    readLocal: local,
    auth: auth,
    broker: broker,
  );
  test(
    'missing FLOW assembly rejects this change instead of a legacy local route',
    () {
      expect(reader, throwsA(isA<AuthFenceWait>()));
    },
  );
  test(
    'actual absent sources assemble provenAbsent without server or native transport',
    () async {
      SharingScope.install(service());
      expect((await reader().assess()).kind, SharedScopeKind.provenAbsent);
      expect(server, 0);
      expect(broker.nativeCompletionBinding, isNull);
    },
  );
  test(
    'selection is query permission only and does not fabricate a shared scope',
    () async {
      final sharing = service();
      SharingScope.install(sharing);
      await sharing.markSharingSelected();
      final assessed = await reader().assess();
      expect(assessed.mayQueryServer, isTrue);
      expect(assessed.kind, SharedScopeKind.provenAbsent);
      expect(server, 0);
    },
  );
  test(
    'strict actual malformed secure session is unavailable, not absent',
    () async {
      SharingScope.install(service());
      FlutterSecureStorage.setMockInitialValues({
        CommunityAuthService.sessionKey: '{bad',
      });
      expect((await reader().assess()).kind, SharedScopeKind.unavailable);
      expect(server, 0);
    },
  );
  test(
    'original ordinary future is stable obligation, not an identity transition wait',
    () async {
      SharingScope.install(service());
      final release = Completer<void>();
      final work = broker.runOwnedSource(() => release.future);
      try {
        expect((await reader().assess()).kind, SharedScopeKind.presentStable);
      } finally {
        release.complete();
        await work;
      }
      expect((await reader().assess()).kind, SharedScopeKind.provenAbsent);
      expect(server, 0);
    },
  );
  test(
    'original identity-source future is pending and cannot be hidden by no session',
    () async {
      SharingScope.install(service());
      final release = Completer<void>();
      final work = broker.runIdentitySource(() => release.future);
      try {
        expect((await reader().assess()).kind, SharedScopeKind.pending);
      } finally {
        release.complete();
        await work;
      }
      expect((await reader().assess()).kind, SharedScopeKind.provenAbsent);
      expect(server, 0);
    },
  );
}
