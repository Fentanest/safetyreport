import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/background_upload_authority.dart';
import 'package:safetyreport/community/auth/bootstrap_first_bind.dart'
    show CreationIdentityPresent;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/creation_identity_reader.dart';
import 'package:safetyreport/community/gate/access_evidence.dart';
import 'package:safetyreport/community/gate/gate_state.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/upload/upload_background.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/background_login_check.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'auth/auth_fence_fixture.dart';
import 'fake_account.dart';
import 'sharing_fixture.dart';

class _Auth extends BoundWriterAuthFixture {
  Future<void> Function()? beforeWriterRead;

  @override
  Future<({String connection, String dataset, int epoch, String digest})?>
  readBackgroundWriter() async {
    final publish = beforeWriterRead;
    beforeWriterRead = null;
    await publish?.call();
    return super.readBackgroundWriter();
  }
}

class _Units implements AuthBusinessUnitProvider {
  _Units(this.verify, this.port);

  final Future<void> Function() verify;
  final WritePort port;

  @override
  Future<T> withUnit<T>(
    String dbUuid,
    Future<T> Function(AuthExecutionContext) body,
  ) async {
    await verify();
    return AuthExecutionContext.run(port, (execution) async {
      await verify();
      return body(execution);
    });
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const official = 'fixture';
  const connection = 'fixture-connection';
  final dataset = datasetKeyForOfficialId(official);
  late FenceFixture fixture;
  late CommunityStore store;
  late _Auth auth;
  late SharedPreferences prefs;
  late AccessEvidence engineA, engineB;
  late DateTime now;
  late SharingStatusService sharing;
  late BackgroundUploadAuthority authority;
  late String dbUuid;

  Future<void> confirm() async {
    final binding = await AccessBinding.current(
      store,
      prefs,
      namespace: projectNamespace(auth.config.supabaseUrl),
    );
    expect(binding, isNotNull);
    expect(
      await engineB.confirm(
        binding!,
        await engineB.begin(),
        now,
        current: () async => true,
        uploadVerified: true,
        liveStatus: true,
      ),
      isTrue,
    );
  }

  Future<String> enter() => AuthCommitFenceBindings.businessUnits!.withUnit(
    dbUuid,
    (_) async => 'entered',
  );

  setUp(() async {
    databaseFactory = databaseFactoryFfi;
    final previousAuth = CommunityAuthService.instance;
    final previousPath = await databaseFactory.getDatabasesPath();
    fixture = FenceFixture();
    await fixture.open(seed: false);
    store = fixture.store;
    addTearDown(() async {
      SharingScope.resetForTest();
      CommunityAuthService.instance = previousAuth;
      await LocalDbService.closeDb();
      await databaseFactory.setDatabasesPath(previousPath);
      await fixture.close();
    });
    dbUuid =
        (await FileCreationIdentityReader(
                  logicalStore: store.path,
                  scopeRoot: store.creationScopeRoot,
                ).readCurrent()
                as CreationIdentityPresent)
            .dbUuid;
    fixture.native.uuid = dbUuid;
    await store.setMeta('db_incarnation', dbUuid);
    await seedBoundWriterAuthority(store);
    await LocalDbService.closeDb();
    await databaseFactory.setDatabasesPath(fixture.dir.path);
    auth = _Auth();
    CommunityAuthService.instance = auth;
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: official,
      AppPrefsKeys.sharingSelected: true,
    });
    await LocalDbService.setMeta(
      LocalDbService.kakaoMemberMetaKey,
      auth.kakaoId!,
    );
    FlutterSecureStorage.setMockInitialValues({
      'community_connection_v1': jsonEncode({
        'connection_id': connection,
        'dataset_key': dataset,
        'writer_epoch': 1,
      }),
    });
    await store.setContext({
      'contributor_fingerprint': auth.fingerprint,
      'connection_id': connection,
      'dataset_key': dataset,
      'writer_epoch': 1,
      'consent_grant_id': 'fixture-grant',
    });
    prefs = await SharedPreferences.getInstance();
    engineA = AccessEvidence(store, prefs);
    engineB = AccessEvidence(CommunityStore.attached(store.db), prefs);
    now = DateTime.now();
    await confirm();
    expect(await engineA.readUploadStatus(now), isNotNull);
    expect(
      await installBackgroundSharing(
        store,
        prefs,
        verified: HeadlessGate.ok,
        clock: () => now,
      ),
      HeadlessSharingOutcome.installedActive,
    );
    sharing = SharingScope.service!;
    authority = BackgroundUploadAuthority(
      store: store,
      prefs: prefs,
      sharing: sharing,
      clock: () => now,
      prepareUnits:
          ({required store, required dbUuid, required verifyCurrent}) async {
            await verifyCurrent();
            return _Units(verifyCurrent, fixture.native);
          },
    );
  });

  test(
    'new same-scope success keeps upload freshness with and without a unit',
    () async {
      final previous = await engineA.begin();
      now = now.add(const Duration(seconds: 1));
      await confirm();
      final current = await engineA.begin();
      expect(current.statusGeneration, startsWith('confirmed:'));
      expect(current.statusGeneration, isNot(previous.statusGeneration));
      // Approval writers still see the old attempt as stale.
      expect(await engineA.attemptCurrent(previous), isFalse);
      expect(
        await sharing.uploadFreshness!(communityGateFreshMaxAge, false),
        SharingServerDecision.allowed,
      );

      await SharingStatusService.withUploadLease(() async {
        // The old proof exceeds the checkpoint's 45-second limit, while
        // the live replacement arrives within the hard 60-second window.
        now = now.add(const Duration(seconds: 50));
        await confirm();
        await sharing.checkpointUpload();
        expect(
          await sharing.uploadFreshness!(communityGateFreshMaxAge, false),
          SharingServerDecision.allowed,
        );
      });
    },
  );

  test(
    'a success during authority read keeps the original dispatch usable',
    () async {
      await authority.run(() async {
        expect(await enter(), 'entered');
        now = now.add(const Duration(seconds: 1));
        // The authority's first attempt read has already pinned the old UUID
        // when the other engine publishes during its secure writer read.
        auth.beforeWriterRead = confirm;
        expect(await enter(), 'entered');
        expect(auth.beforeWriterRead, isNull);
        now = now.add(const Duration(seconds: 1));
        await confirm();
        expect(await enter(), 'entered');
      });
    },
  );

  for (final change in [
    'reject',
    'revoke_pending',
    'pending',
    'probe-wait',
    'work',
    'context',
    'configuration',
    'username',
    'writer',
    'authority',
    'expiry',
  ]) {
    test('$change still closes the active dispatch', () async {
      await authority.run(() async {
        expect(await enter(), 'entered');
        switch (change) {
          case 'reject':
            await engineB.reject('consent_revoked');
          case 'revoke_pending':
            await store.setMeta('revoke_pending', '1');
          case 'pending' || 'probe-wait':
            final marked = await engineB.markStatusUnknown(
              await engineB.begin(),
              probeWait: change == 'probe-wait',
            );
            expect(marked?.statusGeneration, startsWith('$change:'));
          case 'work':
            await store.setMeta('work_generation', '1');
            await confirm();
          case 'context':
            await store.db.update('context', {'consent_grant_id': 'new-grant'});
            await confirm();
          case 'configuration':
            await prefs.setInt('native_config_generation', 1);
            await confirm();
          case 'username':
            await prefs.setString(AppPrefsKeys.standaloneUsername, 'different');
          case 'writer':
            await const FlutterSecureStorage().write(
              key: 'community_connection_v1',
              value: jsonEncode({
                'connection_id': connection,
                'dataset_key': dataset,
                'writer_epoch': 1,
                'secret': 'replaced',
              }),
            );
            await confirm();
          case 'authority':
            await store.db.update('auth_authority', {'auth_generation': 2});
            await confirm();
          case 'expiry':
            now = now.add(
              communityGateFreshMaxAge + const Duration(seconds: 1),
            );
            await confirm();
        }
        await expectLater(
          sharing.uploadFreshness!(communityGateFreshMaxAge, false),
          completion(isNot(SharingServerDecision.allowed)),
        );
        if ([
          'work',
          'context',
          'configuration',
          'writer',
          'authority',
        ].contains(change)) {
          await expectLater(
            sharing.uploadFreshness!(communityGateFreshMaxAge, true),
            completion(isNot(SharingServerDecision.allowed)),
          );
        }
        await SharingStatusService.withUploadLease(
          () => expectLater(
            sharing.checkpointUpload(),
            throwsA(isA<AuthFreshSharingRequired>()),
          ),
        );
        await expectLater(enter(), throwsA(isA<AuthFenceWait>()));
      });
    });
  }
}
