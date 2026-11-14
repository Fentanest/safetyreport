// P2-8: 앱 안 철회(recordLocalRevocation)는 capture origin의 철회 revision을
// 올린다. 값으로 단언한다. 실제 DB를 쓴다(일반 async 시험).
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/soft_reset.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fake_account.dart';

ShareUploadScope _scope() => ShareUploadScope(
  projectNamespace: 'ns-test',
  ownerId: 'user-uuid-1',
  datasetKey: 'dataset-1',
  localDatasetId: 'local-1',
  consentGrantId: 'grant-1',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory dir;
  late CommunityStore store;
  late StubAuthService auth;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('revoke-origin-');
    store = await CommunityStore.open(
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
  });

  tearDown(() async {
    CommunityReset.pauseForegroundRetry();
    CommunityReset.resetForTest();
    try {
      await CommunityStore.closeForTest('${dir.path}/community.db');
    } catch (_) {}
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  CommunityGate gate(FakeAccountServer server) {
    final g = CommunityGate(
      config: testAuthConfig(),
      auth: auth,
      store: store,
      accountClient: server.accountClient(),
      configStatus: () => 'ok',
      appMode: () => 'standalone',
      officialAccountId: () async => 'user1',
    );
    addTearDown(g.dispose);
    return g;
  }

  test('local revocation clears the origin and raises the revision', () async {
    await recordLocalCaptureOrigin(
      store: store,
      scope: _scope(),
      contributorFingerprint: 'fp-32hex',
    );
    var origin = await SharingStatusService(
      store: store,
    ).readLocalCaptureOrigin();
    expect(origin.isKnownGrant, isTrue);

    await gate(FakeAccountServer()).recordLocalRevocation();

    origin = await SharingStatusService(store: store).readLocalCaptureOrigin();
    expect(origin, const LocalCaptureOrigin.none());
    expect(
      await readStoredRevocationRevision(store.db),
      greaterThanOrEqualTo(1),
    );
  });
}
