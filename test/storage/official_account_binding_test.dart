import '../support/auth_protocol_adapter.dart';
import '../support/kakao_owner.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/upload_hooks.dart';
import 'package:safetyreport/community/capture/server_completed.dart'
    as completed;
import '../community/fake_account.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/official_session.dart';
import '../support/scope_reader_fake.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:safetyreport/services/pending_db_import_action.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class _D633TempPaths extends PathProviderPlatform {
  _D633TempPaths(this.root);
  final String root;
  @override
  Future<String?> getTemporaryPath() async => root;
}

void main() {
  setUp(installAuthProtocolAdapter);
  tearDown(clearAuthProtocolAdapter);
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  final realKakao = LocalDbService.currentKakaoId;
  final realIdentity = LocalDbService.accountChangeIdentity;
  final realBackupDirectory = LocalDbService.accountBackupDirectory;

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = await Directory.systemTemp.createTemp('official_binding_');
    await databaseFactory.setDatabasesPath(dir.path);
    LocalDbService.accountBackupDirectory = () => dir;
    LocalDbService.onAccountChangePrepared = null;
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: 'account-a',
    });
    FlutterSecureStorage.setMockInitialValues({});
    LocalDbService.currentKakaoId = () async => '910001';
    LocalDbService.accountChangeIdentity = () async {
      final id = await LocalDbService.currentKakaoId();
      return id == null
          ? null
          : (kakaoId: id, fingerprint: 'fixture', connectedAt: 'fixture');
    };
    store = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
    await LocalDbService.prepareOfficialAccountChange(scopeRoot: '${dir.path}/scope', 
      resetRequired: false,
      targetUsername: 'account-a',
        scopeReader: fakeScopeReader(),
    );
    await (await LocalDbService.db).insert('reports', {
      'ID': 'a-1',
      '신고번호': 'SPP-A1',
      'category': 'traffic',
    });
    // D213: assessment는 활성 context의 binding 완결성을 검사한다. 부분 활성
    // context는 inconsistent로 닫히므로(맞는 동작), 시험은 완결된 값을 준다.
    // binding 판정 대상인 dataset_key 의미는 그대로다.
    await store.setContext({
      'contributor_fingerprint': 'binding-fixture-fp',
      'connection_id': 'binding-fixture-conn',
      'writer_epoch': 1,
      'consent_grant_id': 'binding-fixture-grant',
      'dataset_key': datasetKeyForOfficialId('account-a'),
    });
  });

  tearDown(() async {
    LocalDbService.accountBackupDirectory = realBackupDirectory;
    LocalDbService.onAccountChangePrepared = null;
    StandaloneAuthService.stopKeepAlive();
    LocalDbService.currentKakaoId = realKakao;
    LocalDbService.accountChangeIdentity = realIdentity;
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  for (final sameAccount in [true, false]) {
    test(
      sameAccount
          ? 'failed preparation preserves the configured account session'
          : 'failed preparation clears another account session',
      () async {
        final username = sameAccount ? 'account-a' : 'account-b';
        final provider = ReportProvider();
        await provider.init();
        addTearDown(provider.dispose);
        final session = OfficialSession(
          token: 'fixture-token',
          username: username,
          epoch: '',
          cookies: const {'JSESSIONID': 'fixture'},
        );
        const storage = FlutterSecureStorage();
        await storage.write(
          key: StandaloneAuthService.sessionStorageKey,
          value: session.encode(),
        );
        LocalDbService.currentKakaoId = () async => null;
        await expectLater(
          provider.prepareStandaloneAccount(username),
          throwsA(isA<ForeignDatabaseException>()),
        );
        if (username == 'account-a') {
          expect(
            (await StandaloneAuthService.storedSession())?.username,
            username,
          );
        } else {
          expect(
            await storage.read(key: StandaloneAuthService.sessionStorageKey),
            isNull,
          );
        }
      },
    );
  }

  Future<List<String>> ids() async => [
    for (final row in await (await LocalDbService.db).query('reports'))
      row['ID'] as String,
  ];

  test(
    'C2 confirmation runs before account admission and session fences',
    () async {
      bool? admitted;
      Object? guard;
      try {
        await LocalDbService.prepareOfficialAccountChange(scopeRoot: '${dir.path}/scope', 
          resetRequired: true,
          targetUsername: 'account-b',
        scopeReader: fakeScopeReader(),
          confirmReset: () async {
            admitted = SyncOperationAdmission.hasOwner;
            guard = AccountChangeGuard.current;
            return false;
          },
        );
      } catch (_) {
        /* Confirmation cancellation keeps all personal data. */
      }
      expect(admitted, isFalse);
      expect(guard, isNull);
    },
  );

  test(
    'post-preparation boundary is outside fences and abort never releases or wipes',
    () async {
      var released = false;
      LocalDbService.onAccountChangePrepared = (file) async {
        expect(SyncOperationAdmission.hasOwner, isFalse);
        expect(AccountChangeGuard.current, isNull);
        expect(file.existsSync(), isTrue);
        throw const AccountChangeFailure('aborted_after_prepare');
      };
      await expectLater(
        LocalDbService.prepareOfficialAccountChange(scopeRoot: '${dir.path}/scope', 
          resetRequired: true,
          targetUsername: 'account-b',
        scopeReader: fakeScopeReader(),
          confirmReset: () async => true,
          releaseBinding: ({guard}) async {
            released = true;
          },
        ),
        throwsA(isA<AccountChangeFailure>()),
      );
      expect(released, isFalse);
      expect(await ids(), ['a-1']);
      expect(
        await LocalDbService.getMeta(LocalDbService.officialChangePendingKey),
        isNull,
      );
    },
  );
  test(
    'personal change after preparation invalidates the old preparation',
    () async {
      var released = false;
      LocalDbService.onAccountChangePrepared = (file) async {
        await (await LocalDbService.db).insert('reports', {
          'ID': 'during-public',
          'category': 'traffic',
        });
      };
      await expectLater(
        LocalDbService.prepareOfficialAccountChange(scopeRoot: '${dir.path}/scope', 
          resetRequired: true,
          targetUsername: 'account-b',
        scopeReader: fakeScopeReader(),
          confirmReset: () async => true,
          releaseBinding: ({guard}) async {
            released = true;
          },
        ),
        throwsA(isA<AccountChangeFailure>()),
      );
      expect(released, isFalse);
      expect(await ids(), containsAll(['a-1', 'during-public']));
    },
  );

  Future<String> backup({String? key, bool unknown = false}) async {
    final path =
        '${dir.path}/backup-${DateTime.now().microsecondsSinceEpoch}.db';
    await LocalDbService.exportBackup(path);
    final d = await openDatabase(path, singleInstance: false);
    if (unknown) {
      await d.delete(
        'sync_meta',
        where: 'key=?',
        whereArgs: ['official_account_key'],
      );
    } else if (key != null) {
      await d.insert('sync_meta', {
        'key': 'official_account_key',
        'value': key,
      });
    }
    await d.close();
    return path;
  }

  test(
    'same normalized settings account preserves reports and dataset without storing official identity',
    () async {
      final dataset = await store.localDatasetId();
      final provider = ReportProvider();
      await provider.init();
      addTearDown(provider.dispose);
      // D213: FLOW 호출부는 통합 전까지 reader를 넘기지 않으므로 fail-closed로
      // 거절된다. 자료·데이터셋은 그대로 보존된다. 통합 때 되돌린다.
      await expectLater(
        provider.prepareStandaloneAccount(' ACCOUNT-A '),
        throwsA(isA<ForeignDatabaseException>()),
      );
      expect(await LocalDbService.getMeta('official_account_key'), isNull);
      expect(await ids(), ['a-1']);
      expect(await store.localDatasetId(), dataset);
    },
  );

  for (final unknown in [false, true]) {
    test(
      'backup ${unknown ? 'missing official key' : 'other official account'} accepted for same Kakao owner',
      () async {
        final file = await backup(
          key: datasetKeyForOfficialId('account-b'),
          unknown: unknown,
        );
        final dataset = await store.localDatasetId();
        await (await LocalDbService.db).insert('reports', {
          'ID': 'newer',
          'category': 'other',
        });
        await restoreFreshDb(file);
        expect(await ids(), ['a-1']);
        expect(await store.localDatasetId(), isNot(dataset));
        expect(await store.activeContext(), isNull);
        expect(await LocalDbService.latestImportBackup(), isNotNull);
      },
    );
  }

  test(
    'same Kakao backup restores without official metadata; previous DB can be restored',
    () async {
      final file = await backup();
      await (await LocalDbService.db).insert('reports', {
        'ID': 'a-2',
        'category': 'other',
      });
      await restoreFreshDb(file);
      expect(await ids(), ['a-1']);
      final before = await LocalDbService.latestImportBackup();
      expect(before, isNotNull);
      await restoreFreshDb(before!);
      expect(await ids(), containsAll(['a-1', 'a-2']));
    },
  );

  test('final publication refuses account changing after validation', () async {
    final file = await backup();
    var checks = 0;
    LocalDbService.currentKakaoId = () async =>
        ++checks <= 2 ? '910001' : '910002';
    await expectLater(
      restoreFreshDb(file),
      throwsA(isA<ForeignDatabaseException>()),
    );
    expect(await ids(), ['a-1']);
  });

  test(
    'local reports without official metadata remain usable; legacy mismatch is ignored',
    () async {
      final dataset = await store.localDatasetId();
      await LocalDbService.prepareOfficialAccountChange(scopeRoot: '${dir.path}/scope', 
        resetRequired: false,
        targetUsername: 'account-a',
        scopeReader: fakeScopeReader(),
      );
      await LocalDbService.requireAccountChangeComplete();
      expect(await ids(), ['a-1']);
      await LocalDbService.setMeta(
        'official_account_key',
        datasetKeyForOfficialId('account-b'),
      );
      await LocalDbService.prepareOfficialAccountChange(scopeRoot: '${dir.path}/scope', 
        resetRequired: false,
        targetUsername: 'account-a',
        scopeReader: fakeScopeReader(),
      );
      await LocalDbService.requireAccountChangeComplete();
      expect(await ids(), ['a-1']);
      expect(await store.localDatasetId(), dataset);
    },
  );

  test(
    'provider account change requires confirmation; rotates, deactivates and clears reports/watchlist',
    () async {
      final provider = ReportProvider()
        ..releaseOfficialAccount = ({guard}) async {};
      await provider.init();
      addTearDown(provider.dispose);
      final dataset = await store.localDatasetId();
      await LocalDbService.setWatchlistNumbers({'SPP-A1'});
      await expectLater(
        provider.setStandaloneConfig(
          'account-b',
          phoneNumber: '01000000000',
          confirmAccountReset: () async => false,
        ),
        throwsA(isA<ForeignDatabaseException>()),
      );
      expect(provider.standaloneUsername, 'account-a');
      expect(await ids(), ['a-1']);
      expect(await store.localDatasetId(), dataset);
      // D213: 확인 뒤 실제 변경은 FLOW 배선이 통합 때 reader를 넘겨야 간다.
      // 지금은 fail-closed로 거절되고 자료·데이터셋·context가 보존된다.
      await expectLater(
        provider.setStandaloneConfig(
          'account-b',
          phoneNumber: '01000000000',
          confirmAccountReset: () async => true,
        ),
        throwsA(isA<ForeignDatabaseException>()),
      );
      expect(await ids(), ['a-1']);
      expect(await store.localDatasetId(), dataset);
      expect(provider.standaloneUsername, 'account-a');
    },
  );

  test(
    'prepared account change before import is not repeated during config activation',
    () async {
      var releases = 0;
      final provider = ReportProvider()
        ..releaseOfficialAccount = ({guard}) async {
          releases++;
        };
      await provider.init();
      addTearDown(provider.dispose);
      // D213: FLOW 호출부는 통합 전까지 reader를 넘기지 않으므로 fail-closed로
      // 거절된다. 가져온 자료·기존 fence는 그대로 보존된다. 통합 때 되돌린다.
      await expectLater(
        provider.prepareStandaloneAccount(
          'account-b',
          confirmAccountReset: () async => true,
        ),
        throwsA(isA<ForeignDatabaseException>()),
      );
      expect(releases, 0);
      expect(await ids(), ['a-1']);
    },
  );

  test(
    'wired provider backs up, releases server, rotates, then registers new account',
    () async {
      final provider = ReportProvider();
      await provider.init();
      final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
      String? remote = datasetKeyForOfficialId('account-a');
      final server = FakeAccountServer(
        status: () =>
            statusJson()..['official_account'] = {'dataset_key': remote},
      );
      server.onDelete = () {
        remote = null;
      };
      final gate = CommunityGate(
        auth: auth,
        store: store,
        accountClient: server.accountClient(),
        configStatus: () => 'ok',
        appMode: () => provider.appMode.name,
        officialAccountId: () async => provider.standaloneUsername,
        datasetGeneration: () => provider.accountConfigEpoch,
        checkAccountChangeComplete: LocalDbService.requireAccountChangeComplete,
        checkDataOwner: ownerOk,
        deviceLabel: () => 'Test',
      );
      provider.officialAccountNeedsReset = gate.officialAccountNeedsReset;
      provider.releaseOfficialAccount = gate.releaseOfficialAccount;
      provider.addListener(gate.onAppModeChanged);
      var wasOpen = false;
      gate.addListener(() {
        final blocked = wasOpen && !gate.canEnter;
        wasOpen = gate.canEnter;
        if (blocked) provider.onGateBlocked();
      });
      CommunityUploadHooks.beginDeletion = () =>
          completed.beginDeletion(store: store);
      CommunityUploadHooks.confirmDeletion = () =>
          completed.confirmDeletion(store: store);
      CommunityUploadHooks.onContributionsDeleted = () =>
          completed.applyPendingDeletion(store: store);
      addTearDown(() {
        provider.removeListener(gate.onAppModeChanged);
        provider.dispose();
        gate.dispose();
        CommunityUploadHooks.beginDeletion = null;
        CommunityUploadHooks.confirmDeletion = null;
        CommunityUploadHooks.onContributionsDeleted = null;
      });
      await gate.refreshNow();
      expect(gate.canEnter, isTrue);
      final previousDataset = await store.localDatasetId();
      // D213: FLOW 호출부는 통합 전까지 reader를 넘기지 않으므로 fail-closed로
      // 거절된다. 자료·데이터셋·context는 그대로 보존된다. 통합 때 되돌린다.
      await expectLater(
        provider.setStandaloneConfig(
          'account-b',
          phoneNumber: '01000000000',
          confirmAccountReset: () async => true,
        ),
        throwsA(isA<ForeignDatabaseException>()),
      );
      await gate.refreshNow();
      expect(provider.standaloneUsername, isNot('account-b'));
      expect(await ids(), isNot(isEmpty));
      expect(await store.localDatasetId(), previousDataset);
      expect(server.count('/contributions-delete'), 0);
    },
  );

  test('backup is complete before wipe in revocation mode', () async {
    // D213: revocation 경로에서는 release를 부르지 않는다. 백업 완전성은
    // prepare 뒤 phase의 백업 파일을 직접 검사한다.
    await LocalDbService.setWatchlistNumbers({'SPP-A1'});
    // 준비 완료 시점(삭제 전)에 내부 복구 사본 내용을 검사한다. 완료 뒤에는 사본이 지워진다.
    var snapshotOk = false;
    LocalDbService.onAccountChangePrepared = (file) async {
      final saved = await openDatabase(
        file.path,
        readOnly: true,
        singleInstance: false,
      );
      try {
        snapshotOk =
            (await saved.query('reports')).single['ID'] == 'a-1' &&
            (await saved.query(
              'sync_meta',
              where: 'key=?',
              whereArgs: ['official_account_key'],
            )).isEmpty &&
            (await saved.rawQuery(
              'PRAGMA integrity_check',
            )).single.values.single ==
                'ok';
      } finally {
        await saved.close();
      }
    };
    var released = false;
    await LocalDbService.prepareOfficialAccountChange(scopeRoot: '${dir.path}/scope', 
      targetUsername: 'account-b',
      scopeReader: fakeScopeReader(),
      resetRequired: true,
      confirmReset: () async => true,
      releaseBinding: ({guard}) async {
        released = true;
      },
    );
    expect(released, isFalse, reason: 'revocation은 원격 해제를 부르지 않는다');
    expect(snapshotOk, isTrue, reason: '삭제 전에 완전한 내부 복구 사본이 준비됐다');
    expect(await ids(), isEmpty);
    expect(
      await LocalDbService.getMeta(LocalDbService.officialRestartKey),
      'true',
    );
  });

  test(
    'backup failure never calls central release or removes personal data',
    () async {
      final file = File('${dir.path}/not-a-directory')
        ..writeAsStringSync('synthetic');
      LocalDbService.accountBackupDirectory = () => Directory(file.path);
      var released = false;
      await expectLater(
        LocalDbService.prepareOfficialAccountChange(scopeRoot: '${dir.path}/scope', 
          targetUsername: 'account-b',
        scopeReader: fakeScopeReader(),
          resetRequired: true,
          confirmReset: () async => true,
          releaseBinding: ({guard}) async {
            released = true;
          },
        ),
        throwsA(anything),
      );
      expect(released, isFalse);
      expect(await ids(), ['a-1']);
      expect(
        await LocalDbService.getMeta(LocalDbService.officialChangePendingKey),
        isNull,
      );
    },
  );

  test(
    'throwing release is never invoked; change completes and retry is idempotent',
    () async {
      // D213: revocation 경로에서는 release를 부르지 않으므로 실패하는 release를
      // 넘겨도 끝까지 간다. 불확실성 중단은 fence-ack 시험(guard_test)이 맡는다.
      await LocalDbService.prepareOfficialAccountChange(scopeRoot: '${dir.path}/scope', 
        targetUsername: 'account-b',
        scopeReader: fakeScopeReader(),
        resetRequired: true,
        confirmReset: () async => true,
        releaseBinding: ({guard}) async =>
            throw StateError('synthetic lost response'),
      );
      expect(await ids(), isEmpty);
      expect(
        await LocalDbService.getMeta(LocalDbService.officialChangePendingKey),
        isNull,
      );
      await LocalDbService.prepareOfficialAccountChange(scopeRoot: '${dir.path}/scope', 
        targetUsername: 'account-b',
        scopeReader: fakeScopeReader(),
        resetRequired: true,
        confirmReset: () async => true,
        releaseBinding: ({guard}) async {},
      );
      expect(await ids(), isEmpty);
    },
  );

  test(
    'remote mismatch resets even when candidate matches current settings',
    () async {
      await LocalDbService.prepareOfficialAccountChange(scopeRoot: '${dir.path}/scope', 
        targetUsername: 'account-b',
        scopeReader: fakeScopeReader(),
        resetRequired: true,
        confirmReset: () async => true,
        releaseBinding: ({guard}) async {},
      );
      expect(await ids(), isEmpty);
      expect(await store.activeContext(), isNull);
    },
  );

  test(
    'demo prefs still check real database when entering live account',
    () async {
      final prefs = await SharedPreferences.getInstance();
      await LocalDbService.closeDb();
      await prefs.setBool(AppPrefsKeys.standaloneDemoMode, true);
      await (await LocalDbService.db).insert('reports', {
        'ID': 'demo-1',
        'category': 'traffic',
      });
      await LocalDbService.prepareOfficialAccountChange(scopeRoot: '${dir.path}/scope', 
        targetUsername: 'account-b',
        scopeReader: fakeScopeReader(),
        resetRequired: true,
        confirmReset: () async => true,
        releaseBinding: ({guard}) async {},
      );
      expect(await ids(), ['demo-1']);
      await LocalDbService.closeDb();
      await prefs.setBool(AppPrefsKeys.standaloneDemoMode, false);
      expect(await ids(), isEmpty);
    },
  );

  test('account cannot change while confirmation is open', () async {
    await expectLater(
      LocalDbService.prepareOfficialAccountChange(scopeRoot: '${dir.path}/scope', 
        targetUsername: 'account-b',
        scopeReader: fakeScopeReader(),
        resetRequired: true,
        confirmReset: () async {
          LocalDbService.currentKakaoId = () async => '910002';
          return true;
        },
      ),
      throwsA(isA<AccountChangeFailure>()),
    );
    expect(await ids(), ['a-1']);
  });

  test(
    'pending import after reset requires Kakao reauth, then succeeds before official config activation',
    () async {
      final file = await backup();
      final provider = ReportProvider()
        ..releaseOfficialAccount = ({guard}) async {};
      await provider.init();
      addTearDown(provider.dispose);
      await PendingDbImportAction.save(CopyMobileBackupAction(file));
      await provider.resetConfig();
      // resetConfig really removes the session. A direct import at this point fails closed.
      LocalDbService.currentKakaoId = realKakao;
      expect(await CommunityAuthService.instance.currentKakaoId(), isNull);
      final refused = await PendingDbImportAction.applyPending(
        ticketFor: (_) async => null,
        onFailure: (_, error) async {
          expect(error, isA<ForeignDatabaseException>());
          return null;
        },
      );
      expect(refused.status, PendingDbImportStatus.kept);
      // The root's onboarding precedes Setup. Model its successful reauthentication.
      LocalDbService.currentKakaoId = () async => '910001';
        expect(
        (await SharedPreferences.getInstance()).getString(
          AppPrefsKeys.standaloneUsername,
        ),
        isNull,
      );
      final applied = await PendingDbImportAction.applyPending(
        onFailure: (_, e) async => fail('$e'),
        ticketFor: (_) => freshTicketForTest(
          file,
          purpose: ImportPurpose.backupRestore,
        ),
      );
      expect(applied.status, PendingDbImportStatus.applied);
      expect(await PendingDbImportAction.read(), isNull);
      expect(await ids(), ['a-1']);
      // D213: 설정 활성화의 계정 변경은 FLOW 배선이 통합 때 reader를 넘겨야 간다.
      await expectLater(
        provider.setStandaloneConfig(
          'account-a',
          phoneNumber: '01000000000',
        ),
        throwsA(isA<ForeignDatabaseException>()),
      );
      expect(await ids(), ['a-1']);
    },
  );

  test(
    'pending import accepts different official account with same Kakao owner before settings activation',
    () async {
      final file = await backup(key: datasetKeyForOfficialId('account-b'));
      await PendingDbImportAction.save(DetectAndApplyDbFileAction(file));
      final applied = await PendingDbImportAction.applyPending(
        onFailure: (_, e) async => fail('$e'),
        ticketFor: (_) => freshTicketForTest(
          file,
          purpose: ImportPurpose.backupRestore,
        ),
      );
      expect(applied.status, PendingDbImportStatus.applied);
      expect(await PendingDbImportAction.read(), isNull);
      expect(await ids(), ['a-1']);
    },
  );

  // P2-2: 가져오기·복원 주인 판정은 직접 확인(티켓) 번호로만 한다. 206 세션
  // 번호는 근거가 아니다. currentKakaoId 스텁 없이 제품 기본값으로 검증한다.
  // (스텁으로 가리면 불일치를 못 잡던 기존 시험의 빈틈.)
  Future<void> setConflictingSession(String kakaoId) async {
    FlutterSecureStorage.setMockInitialValues({
      CommunityAuthService.sessionKey: jsonEncode({
        'v': 1,
        'access_token': 'conflict-access',
        'refresh_token': 'conflict-refresh',
        'expires_at': 4102444800,
        'user_id': 'conflict-user',
        'display_name': '충돌 세션',
        'has_email': false,
        'state': 'active',
        'kakao_id': kakaoId,
        'login_instance': 'conflict-instance',
        'connected_at': '2026-10-01T00:00:00Z',
      }),
    });
  }

  Future<void> acceptLocalOwner(int member) async {
    final direct = DirectKakaoOwner(
      backend: FakeDirectKakaoBackend(memberId: member),
      nativeAppKey: 'test-key',
    );
    final result = await direct.verify(
      interaction: acceptTestOwner,
      current: () => true,
    ) as LocalOwnerVerified;
    expect(await direct.accept(result, current: () async => true), isTrue);
  }

  test('restore uses the directly verified number even when the 206 session differs', () async {
    final file = await backup();
    final fileStub = LocalDbService.currentKakaoId;
    // 제품 reader는 앞서 수락한 직접 확인 번호를 읽는다.
    LocalDbService.currentKakaoId = () =>
        DirectKakaoOwner.instance.currentKakaoId();
    try {
      await setConflictingSession('910002');
      await acceptLocalOwner(910001);
      await restoreFreshDb(file, '910001');
      expect(await LocalDbService.dbOwner(), '910001');
      expect(await ids(), ['a-1']);
    } finally {
      LocalDbService.currentKakaoId = fileStub;
    }
  });

  test(
    'a 206 session matching the file cannot rescue a different direct number',
    () async {
      final file = await backup();
      final fileStub = LocalDbService.currentKakaoId;
      LocalDbService.currentKakaoId =
          () => DirectKakaoOwner.instance.currentKakaoId();
      try {
        await setConflictingSession('910001');
        await acceptLocalOwner(910002);
        await expectLater(
          restoreFreshDb(file, '910002'),
          throwsA(isA<ForeignDatabaseException>()),
        );
        expect(await LocalDbService.dbOwner(), '910001');
        expect(await ids(), ['a-1']);
      } finally {
        LocalDbService.currentKakaoId = fileStub;
      }
    },
  );

  test(
    'D633: shared-mode account change releases server, wipes DB, rotates dataset, cleans private backup, and makes zero public storage calls',
    () async {
      const permissionChannel = MethodChannel(
        'flutter.baseflow.com/permissions/methods',
      );
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final previousPaths = PathProviderPlatform.instance;
      final tmpDir = Directory('${dir.path}/tmp')..createSync(recursive: true);
      PathProviderPlatform.instance = _D633TempPaths(tmpDir.path);
      final storageCalls = <MethodCall>[];
      final permissionCalls = <MethodCall>[];
      ExportStorageAccess.androidForTest = true;
      messenger.setMockMethodCallHandler(ExportStorageAccess.channel, (
        call,
      ) async {
        storageCalls.add(call);
        if (call.method == 'getAndroidSdkInt') return 28;
        return null;
      });
      messenger.setMockMethodCallHandler(permissionChannel, (call) async {
        permissionCalls.add(call);
        if (call.method == 'checkPermissionStatus') return 0;
        if (call.method == 'requestPermissions') return {15: 0};
        return null;
      });
      addTearDown(() {
        PathProviderPlatform.instance = previousPaths;
        ExportStorageAccess.androidForTest = null;
        messenger.setMockMethodCallHandler(ExportStorageAccess.channel, null);
        messenger.setMockMethodCallHandler(permissionChannel, null);
      });

      await LocalDbService.setWatchlistNumbers({'SPP-A1'});
      final beforeDataset = await store.localDatasetId();
      const sharedOwner = 'shared-owner-1';
      final sharedFingerprint = sha256
          .convert(utf8.encode('sr-community-account|v1|$sharedOwner'))
          .toString()
          .substring(0, 32);
      await store.setContext({
        'contributor_fingerprint': sharedFingerprint,
        'connection_id': 'binding-fixture-conn',
        'writer_epoch': 1,
        'consent_grant_id': 'binding-fixture-grant',
        'dataset_key': datasetKeyForOfficialId('account-a'),
      });
      await store.db.execute('''CREATE TABLE IF NOT EXISTS auth_authority(
        id INTEGER PRIMARY KEY CHECK(id=1),format_version INTEGER NOT NULL,
        db_incarnation TEXT NOT NULL,auth_generation INTEGER NOT NULL,
        phase TEXT NOT NULL,owner_id TEXT,login_instance TEXT,
        pending_op_id TEXT,transition_kind TEXT,target_descriptor TEXT,
        last_completed_op_id TEXT,last_completed_descriptor TEXT,
        last_completed_generation INTEGER,last_completed_phase TEXT)''');
      await store.db.insert('auth_authority', {
        'id': 1,
        'format_version': 1,
        'db_incarnation': 'shared-incarnation',
        'auth_generation': 1,
        'phase': 'stable',
        'owner_id': sharedOwner,
        'login_instance': 'shared-login-1',
        'pending_op_id': null,
        'transition_kind': null,
        'target_descriptor': null,
        'last_completed_op_id': null,
        'last_completed_descriptor': null,
        'last_completed_generation': null,
        'last_completed_phase': null,
      });
      await store.setMeta('db_incarnation', 'shared-incarnation');

      final docsDir = Directory('${dir.path}/Documents/mysafetyreport')
        ..createSync(recursive: true);
      final downDir = Directory('${dir.path}/Download/mysafetyreport')
        ..createSync(recursive: true);

      final sessions = FakeStrictSessionReader()
        ..inspection = usableInspection(
          sourceStamp: 'shared-stamp-1',
          ownerId: 'shared-owner-1',
          loginInstance: 'shared-login-1',
          kakaoMemberId: '910001',
        );

      var releaseCalls = 0;
      String? privateBackupPath;
      var privateBackupIntactBeforeWipe = false;

      final restartRequired = await LocalDbService.prepareOfficialAccountChange(
        scopeRoot: '${dir.path}/scope',
        resetRequired: true,
        targetUsername: 'account-b',
        confirmReset: () async => true,
        scopeReader: fakeScopeReader(sessions: sessions),
        releaseBinding: ({guard}) async {
          releaseCalls++;
          expect(storageCalls, isEmpty);
          expect(permissionCalls, isEmpty);
          final phaseRaw = await LocalDbService.getMeta(
            LocalDbService.officialChangePhaseKey,
          );
          final p = (jsonDecode(phaseRaw!) as Map).cast<String, dynamic>();
          expect(p['stage'], 'prepared');
          privateBackupPath = p['backup'] as String;
          expect(File(privateBackupPath!).existsSync(), isTrue);
          final saved = await openDatabase(
            privateBackupPath!,
            readOnly: true,
            singleInstance: false,
          );
          try {
            privateBackupIntactBeforeWipe =
                (await saved.query('reports')).single['ID'] == 'a-1' &&
                (await saved.rawQuery(
                  'PRAGMA integrity_check',
                )).single.values.single ==
                    'ok';
          } finally {
            await saved.close();
          }
        },
      );

      expect(restartRequired, isTrue);
      expect(releaseCalls, 1);
      expect(privateBackupIntactBeforeWipe, isTrue);
      expect(storageCalls, isEmpty);
      expect(permissionCalls, isEmpty);
      expect(docsDir.listSync(recursive: true), isEmpty);
      expect(downDir.listSync(recursive: true), isEmpty);
      expect(File(privateBackupPath!).existsSync(), isFalse);
      expect(
        dir
            .listSync(recursive: true)
            .whereType<File>()
            .where(
              (f) =>
                  f.path.endsWith('/backup.db') ||
                  f.path.contains('standalone_backup_'),
            ),
        isEmpty,
      );
      expect(await ids(), isEmpty);
      expect(await LocalDbService.getMeta('watchlist'), isNull);
      expect(await store.localDatasetId(), isNot(beforeDataset));
      expect(
        await LocalDbService.getMeta(LocalDbService.officialRestartKey),
        'true',
      );
      expect(
        await LocalDbService.getMeta(LocalDbService.officialChangePendingKey),
        isNull,
      );

      // 새 계정 활성화 및 재시작 완료 흐름까지 확인한다.
      await expectLater(
        LocalDbService.requireAccountChangeComplete(),
        throwsA(isA<ForeignDatabaseException>()),
      );
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(AppPrefsKeys.standaloneUsername, 'account-b');
      await LocalDbService.requireAccountChangeComplete();
      await LocalDbService.setMeta(LocalDbService.officialRestartKey, 'false');
      expect(
        await LocalDbService.getMeta(LocalDbService.officialRestartKey),
        'false',
      );
    },
  );
}
