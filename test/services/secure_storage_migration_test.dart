import '../support/auth_protocol_adapter.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/screens/secure_storage_recovery_screen.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/background_login_check.dart';
import 'package:safetyreport/services/secure_storage_migration.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Probe extends FlutterSecureStorage {
  _Probe({this.fail = false});
  final bool fail;
  int reads = 0;
  @override
  Future<Map<String, String>> readAll({
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    reads++;
    if (fail) throw Exception('keystore');
    return {
      'community_session_v1': 'synthetic-session',
      'community_connection_v1': 'synthetic-connection',
    };
  }
}

class _UndecryptableProbe extends FlutterSecureStorage {
  _UndecryptableProbe({
    Map<String, String>? readable,
    Set<String>? undecryptable,
    this.upgradeState = SecureStorageUpgradeState.ok,
    this.upgradeReason = SecureStorageUpgradeReason.none,
    this.initializes = true,
  }) : readable = Map<String, String>.from(readable ?? const {}),
       undecryptable = Set<String>.from(undecryptable ?? const {});

  final Map<String, String> readable;
  final Set<String> undecryptable;
  SecureStorageUpgradeState upgradeState;
  SecureStorageUpgradeReason upgradeReason;
  bool initializes;
  final deletedKeys = <String>[];

  List<String> get keyNames =>
      ({...readable.keys, ...undecryptable}).toList()..sort();

  Never _fail(String message) => throw PlatformException(
    code: 'Exception encountered',
    message: message,
  );

  @override
  Future<SecureStorageUpgradeStatus> checkUpgradeStatus({
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => SecureStorageUpgradeStatus(
    state: keyNames.isEmpty ? SecureStorageUpgradeState.ok : upgradeState,
    reason: keyNames.isEmpty ? SecureStorageUpgradeReason.none : upgradeReason,
    entryCount: keyNames.length,
    willDiscardOnNextAccess: false,
  );

  @override
  Future<Map<String, String>> readAll({
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (!initializes) _fail('Keystore operation failed');
    if (undecryptable.isNotEmpty) _fail('AEADBadTagException');
    return Map<String, String>.of(readable);
  }

  @override
  Future<bool> containsKey({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (!initializes) _fail('Keystore operation failed');
    return readable.containsKey(key) || undecryptable.contains(key);
  }

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (!initializes) _fail('Keystore operation failed');
    if (undecryptable.contains(key)) _fail('AEADBadTagException');
    return readable[key];
  }

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (!initializes) _fail('Keystore operation failed');
    deletedKeys.add(key);
    readable.remove(key);
    undecryptable.remove(key);
  }

  Future<bool> clearAll() async {
    readable.clear();
    undecryptable.clear();
    upgradeState = SecureStorageUpgradeState.ok;
    upgradeReason = SecureStorageUpgradeReason.none;
    initializes = true;
    return true;
  }
}

void main() {
  setUp(installAuthProtocolAdapter);
  tearDown(clearAuthProtocolAdapter);
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));
  // MainActivity's secure-storage channel: a ready read clears the noBackup escape counter (D256).
  const nativeChannel = MethodChannel(
    'com.fentanest.mysafetyreport/secure_storage',
  );
  setUp(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(nativeChannel, (call) async {
          if (call.method == 'clearSecureStorageUnreadableStarts') return true;
          throw MissingPluginException(call.method);
        }),
  );
  tearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(nativeChannel, null),
  );

  test(
    'v10 marker preserves credentials and marker without a migration or native probe',
    () async {
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.secureStorageV10Migrated: true,
      });
      FlutterSecureStorage.setMockInitialValues({
        AppPrefsKeys.communitySession: 'synthetic',
        AppPrefsKeys.standalonePassword: 'synthetic-password',
      });
      expect(
        await SecureStorageMigration.checkReady(
          isAndroid: true,
          storedEntries: () async =>
              throw StateError('must not inspect migrated storage'),
        ),
        SecureStorageReadiness.ready,
      );
      expect(await const FlutterSecureStorage().readAll(), {
        AppPrefsKeys.communitySession: 'synthetic',
        AppPrefsKeys.standalonePassword: 'synthetic-password',
      });
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(AppPrefsKeys.secureStorageV10Migrated), isTrue);
      expect(
        prefs.containsKey(AppPrefsKeys.secureStorageV11Initialized),
        isFalse,
      );
    },
  );

  test(
    'v9 ESP or default storage without marker never opens or deletes storage',
    () async {
      final storage = _Probe();
      expect(
        await SecureStorageMigration.checkReady(
          storage: storage,
          isAndroid: true,
          storedEntries: () async => 3,
        ),
        SecureStorageReadiness.reauthenticationRequired,
      );
      expect(storage.reads, 0);
      expect(await SecureStorageMigration.isDone(), isFalse);
    },
  );

  test(
    'existing preferences with empty ciphertext still require explicit guidance',
    () async {
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.appMode: 'standalone',
      });
      final storage = _Probe();
      expect(
        await SecureStorageMigration.checkReady(
          storage: storage,
          isAndroid: true,
          storedEntries: () async => 0,
        ),
        SecureStorageReadiness.reauthenticationRequired,
      );
      expect(storage.reads, 0);
    },
  );

  test(
    'fresh install records only v11 marker after successful inspection',
    () async {
      expect(
        await SecureStorageMigration.checkReady(
          storage: _Probe(),
          isAndroid: true,
          storedEntries: () async => 0,
        ),
        SecureStorageReadiness.ready,
      );
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(AppPrefsKeys.secureStorageV11Initialized), isTrue);
      expect(prefs.containsKey(AppPrefsKeys.secureStorageV10Migrated), isFalse);
      expect(await SecureStorageMigration.isDone(), isTrue);
    },
  );

  test(
    'failed inspection and failed reads are errors, never empty-account success',
    () async {
      final storage = _Probe();
      expect(
        await SecureStorageMigration.checkReady(
          storage: storage,
          isAndroid: true,
          storedEntries: () async => -1,
        ),
        SecureStorageReadiness.unavailable,
      );
      expect(storage.reads, 0);
      expect(await SecureStorageMigration.isDone(), isFalse);
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.secureStorageV10Migrated: true,
      });
      expect(
        await SecureStorageMigration.checkReady(storage: _Probe(fail: true)),
        SecureStorageReadiness.unavailable,
      );
      expect(
        (await SharedPreferences.getInstance()).getBool(
          AppPrefsKeys.secureStorageV10Migrated,
        ),
        isTrue,
      );
    },
  );

  test(
    'iOS checks the unchanged Keychain and never claims v10 Android migration',
    () async {
      expect(
        await SecureStorageMigration.checkReady(
          storage: _Probe(),
          isAndroid: false,
        ),
        SecureStorageReadiness.ready,
      );
      expect(
        (await SharedPreferences.getInstance()).containsKey(
          AppPrefsKeys.secureStorageV10Migrated,
        ),
        isFalse,
      );
    },
  );

  testWidgets(
    'missing marker explains reauthentication and allows exit without automatic reset',
    (tester) async {
      var exits = 0;
      await tester.pumpWidget(
        SecureStorageRecoveryApp(
          readiness: SecureStorageReadiness.reauthenticationRequired,
          exit: () async => exits++,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('다시 로그인하고 커뮤니티를 다시 연결해야 해요'), findsOneWidget);
      expect(find.textContaining('지우고 계속'), findsNothing);
      await tester.tap(find.text('앱 종료'));
      expect(exits, 1);
    },
  );

  testWidgets('복구 초기화는 명시적 확인 전에는 실행되지 않는다', (tester) async {
    FlutterSecureStorage.setMockInitialValues({
      'standalone_password': 'fixture',
    });
    await tester.pumpWidget(
      const SecureStorageRecoveryApp(
        readiness: SecureStorageReadiness.reauthenticationRequired,
      ),
    );
    await tester.tap(find.text('저장된 로그인 정보 초기화하고 다시 로그인'));
    await tester.pumpAndSettle();
    expect(find.textContaining('신고 내용'), findsWidgets);
    await tester.tap(find.text('취소'));
    await tester.pumpAndSettle();
    expect(
      await const FlutterSecureStorage().read(key: 'standalone_password'),
      'fixture',
    );
  });

  test('Android 초기화 채널 성공 뒤에만 v11 표시를 남기고 앱 설정은 보존한다', () async {
    SharedPreferences.setMockInitialValues({
      'appMode': 'standalone',
      'themeMode': 'dark',
      'standaloneToken': 'fixture',
    });
    FlutterSecureStorage.setMockInitialValues({
      'standalone_password': 'fixture',
    });
    const channel = MethodChannel(
      'com.fentanest.mysafetyreport/secure_storage',
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'clearSecureStorageUnreadableStarts') return true;
          expect(call.method, 'resetSecureStorageForReauthentication');
          FlutterSecureStorage.setMockInitialValues({});
          return true;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null),
    );
    await SecureStorageMigration.resetForReauthentication(isAndroid: true);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('themeMode'), 'dark');
    expect(prefs.getString('appMode'), 'standalone');
    expect(prefs.getString('standaloneToken'), 'fixture');
    expect(prefs.getBool(AppPrefsKeys.secureStorageV11Initialized), isTrue);
    expect(prefs.containsKey(AppPrefsKeys.secureStorageV10Migrated), isFalse);
    expect(
      await SecureStorageMigration.checkReady(isAndroid: true),
      SecureStorageReadiness.ready,
    );
  });

  test('초기화 실패 또는 잔여 항목은 준비 표시를 만들지 않는다', () async {
    FlutterSecureStorage.setMockInitialValues({
      'standalone_password': 'fixture',
    });
    for (final cleared in [false, true]) {
      await expectLater(
        SecureStorageMigration.resetForReauthentication(
          isAndroid: true,
          clearAndroidStorage: () async => cleared,
        ),
        throwsStateError,
      );
      expect(await SecureStorageMigration.isDone(), isFalse);
    }
  });

  for (final fails in [false, true]) {
    testWidgets('초기화 확인 뒤 성공할 때만 정상 시작 흐름에 복귀: fails=$fails', (tester) async {
      var resets = 0;
      var restarts = 0;
      await tester.pumpWidget(
        SecureStorageRecoveryApp(
          readiness: SecureStorageReadiness.reauthenticationRequired,
          reset: () async {
            resets++;
            if (fails) throw StateError('fixture');
          },
          onRecovered: () async {
            restarts++;
          },
        ),
      );
      expect(resets, 0);
      await tester.tap(find.text('저장된 로그인 정보 초기화하고 다시 로그인'));
      await tester.pumpAndSettle();
      expect(resets, 0);
      await tester.tap(find.text('초기화하고 다시 로그인'));
      await tester.pumpAndSettle();
      expect(resets, 1);
      expect(restarts, fails ? 0 : 1);
      if (fails) expect(find.textContaining('초기화하지 못했어요'), findsOneWidget);
    });
  }

  testWidgets('recovery guidance scrolls at narrow width and large text', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(2)),
          child: SecureStorageRecoveryScreen(
            readiness: SecureStorageReadiness.reauthenticationRequired,
            exit: () async {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('앱 종료').hitTestable(), findsOneWidget);
    await tester.tap(find.text('저장된 로그인 정보 초기화하고 다시 로그인'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('취소').hitTestable(), findsOneWidget);
    expect(find.text('초기화하고 다시 로그인').hitTestable(), findsOneWidget);
  });

  test(
    'background tasks do not open either storage before readiness marker',
    () async {
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.appMode: AppMode.standalone.name,
      });
      var opened = false;
      expect(
        await runCommunityUploadTask(
          'community-upload-periodic',
          openStore: () async {
            opened = true;
            return null;
          },
        ),
        isTrue,
      );
      expect(opened, isFalse);
      expect(await BackgroundLoginCheck.run(), isFalse);
    },
  );

  group('reset without session transitions (unlinked phone, local-only)', () {
    setUp(() {
      AuthCommitFenceBindings.sessionTransitions = null;
    });
    tearDown(() {
      installAuthProtocolAdapter();
    });

    test('v9 read failure waits instead of wiping or marking', () async {
      await expectLater(
        SecureStorageMigration.resetForReauthentication(
          storage: _Probe(fail: true),
          isAndroid: false,
        ),
        throwsA(isA<AuthStorageWait>()),
      );
      expect(await SecureStorageMigration.isDone(), isFalse);
    });

    test('new empty storage only marks v11', () async {
      FlutterSecureStorage.setMockInitialValues({});
      await SecureStorageMigration.resetForReauthentication(isAndroid: false);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(AppPrefsKeys.secureStorageV11Initialized), isTrue);
      expect(await SecureStorageMigration.isDone(), isTrue);
      expect(AuthCommitFenceBindings.sessionTransitions, isNull);
    });

    test('remaining community session refuses without wiping', () async {
      FlutterSecureStorage.setMockInitialValues({
        AppPrefsKeys.communitySession: 'synthetic-session',
        AppPrefsKeys.standalonePassword: 'synthetic-password',
      });
      await expectLater(
        SecureStorageMigration.resetForReauthentication(isAndroid: false),
        throwsA(
          isA<AuthFenceWait>().having(
            (e) => e.code,
            'code',
            'secure_reset_session_remaining',
          ),
        ),
      );
      expect(
        await const FlutterSecureStorage().read(
          key: AppPrefsKeys.communitySession,
        ),
        'synthetic-session',
      );
      expect(await SecureStorageMigration.isDone(), isFalse);
    });

    test('local-only reset clears credentials, keeps app settings', () async {
      SharedPreferences.setMockInitialValues({
        'themeMode': 'dark',
        'standaloneToken': 'fixture',
      });
      FlutterSecureStorage.setMockInitialValues({
        AppPrefsKeys.standalonePassword: 'synthetic-password',
      });
      await SecureStorageMigration.resetForReauthentication(
        isAndroid: true,
        clearAndroidStorage: () async {
          FlutterSecureStorage.setMockInitialValues({});
          return true;
        },
      );
      expect(await const FlutterSecureStorage().readAll(), isEmpty);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(AppPrefsKeys.secureStorageV11Initialized), isTrue);
      expect(prefs.getString('themeMode'), 'dark');
      expect(prefs.getString('standaloneToken'), 'fixture');
      expect(AuthCommitFenceBindings.sessionTransitions, isNull);
    });

    test('clear failure leaves no ready marker', () async {
      FlutterSecureStorage.setMockInitialValues({
        AppPrefsKeys.standalonePassword: 'synthetic-password',
      });
      await expectLater(
        SecureStorageMigration.resetForReauthentication(
          isAndroid: true,
          clearAndroidStorage: () async => false,
        ),
        throwsStateError,
      );
      expect(await SecureStorageMigration.isDone(), isFalse);
      await expectLater(
        SecureStorageMigration.resetForReauthentication(
          isAndroid: true,
          clearAndroidStorage: () async => true,
        ),
        throwsStateError,
      );
      expect(await SecureStorageMigration.isDone(), isFalse);
    });

    test(
      'Android transient KeyStore fault without deterministic evidence waits without wiping',
      () async {
        for (final (label, probe, material) in [
          (
            'missingKeyMaterial + unknown',
            _UndecryptableProbe(
              undecryptable: {AppPrefsKeys.standalonePassword},
              upgradeState: SecureStorageUpgradeState.legacyDataUnreadable,
              upgradeReason: SecureStorageUpgradeReason.missingKeyMaterial,
              initializes: false,
            ),
            'unknown',
          ),
          (
            'missingKeyMaterial + present',
            _UndecryptableProbe(
              undecryptable: {AppPrefsKeys.standalonePassword},
              upgradeState: SecureStorageUpgradeState.legacyDataUnreadable,
              upgradeReason: SecureStorageUpgradeReason.missingKeyMaterial,
              initializes: false,
            ),
            'present',
          ),
          (
            'decryptFailed while initialize fails',
            _UndecryptableProbe(
              undecryptable: {AppPrefsKeys.standalonePassword},
              upgradeState: SecureStorageUpgradeState.legacyDataUnreadable,
              upgradeReason: SecureStorageUpgradeReason.decryptFailed,
              initializes: false,
            ),
            'present',
          ),
        ]) {
          var cleared = 0;
          await expectLater(
            SecureStorageMigration.resetForReauthentication(
              storage: probe,
              isAndroid: true,
              keyNames: () async => probe.keyNames,
              keyMaterial: () async => material,
              clearAndroidStorage: () async {
                cleared++;
                return probe.clearAll();
              },
            ),
            throwsA(isA<AuthStorageWait>()),
            reason: label,
          );
          expect(cleared, 0, reason: label);
          expect(probe.deletedKeys, isEmpty, reason: label);
          expect(
            probe.undecryptable,
            {AppPrefsKeys.standalonePassword},
            reason: label,
          );
          expect(await SecureStorageMigration.isDone(), isFalse, reason: label);
        }
      },
    );

    test(
      'Android partial undecryptable preserves readable community_session_v1 with secure_reset_session_remaining',
      () async {
        final probe = _UndecryptableProbe(
          readable: {AppPrefsKeys.communitySession: 'synthetic-session'},
          undecryptable: {AppPrefsKeys.standalonePassword},
          upgradeState: SecureStorageUpgradeState.ok,
          upgradeReason: SecureStorageUpgradeReason.none,
          initializes: true,
        );
        var cleared = 0;
        await expectLater(
          SecureStorageMigration.resetForReauthentication(
            storage: probe,
            isAndroid: true,
            keyNames: () async => probe.keyNames,
            keyMaterial: () async => 'present',
            clearAndroidStorage: () async {
              cleared++;
              return probe.clearAll();
            },
          ),
          throwsA(
            isA<AuthFenceWait>().having(
              (e) => e.code,
              'code',
              'secure_reset_session_remaining',
            ),
          ),
        );
        expect(cleared, 0);
        expect(probe.deletedKeys, [AppPrefsKeys.standalonePassword]);
        expect(probe.readable[AppPrefsKeys.communitySession], 'synthetic-session');
        expect(await SecureStorageMigration.isDone(), isFalse);
      },
    );

    test(
      'Android deterministic undecryptable without community session clears and marks v11',
      () async {
        final probe = _UndecryptableProbe(
          undecryptable: {AppPrefsKeys.standalonePassword},
          upgradeState: SecureStorageUpgradeState.legacyDataUnreadable,
          upgradeReason: SecureStorageUpgradeReason.missingKeyMaterial,
          initializes: false,
        );
        var cleared = 0;
        await SecureStorageMigration.resetForReauthentication(
          storage: probe,
          isAndroid: true,
          keyNames: () async => probe.keyNames,
          keyMaterial: () async => 'gone',
          clearAndroidStorage: () async {
            cleared++;
            return probe.clearAll();
          },
        );
        expect(cleared, 1);
        expect(await probe.readAll(), isEmpty);
        expect(await SecureStorageMigration.isDone(), isTrue);
      },
    );

    test(
      'Android deterministic WholeStore reset failure propagates StateError (not swallowed as AuthStorageWait) and records no marker',
      () async {
        final probe = _UndecryptableProbe(
          undecryptable: {AppPrefsKeys.standalonePassword},
          upgradeState: SecureStorageUpgradeState.legacyDataUnreadable,
          upgradeReason: SecureStorageUpgradeReason.removedCipher,
          initializes: false,
        );
        var cleared = 0;
        await expectLater(
          SecureStorageMigration.resetForReauthentication(
            storage: probe,
            isAndroid: true,
            keyNames: () async => probe.keyNames,
            keyMaterial: () async => 'unknown',
            clearAndroidStorage: () async {
              cleared++;
              return false;
            },
          ),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              'secure_storage_reset_failed',
            ),
          ),
        );
        expect(cleared, 1);
        expect(probe.deletedKeys, isEmpty);
        expect(
          probe.undecryptable,
          {AppPrefsKeys.standalonePassword},
        );
        expect(await SecureStorageMigration.isDone(), isFalse);
      },
    );

    test(
      'non-Android PlatformException still waits without wiping or marking',
      () async {
        final probe = _UndecryptableProbe(
          undecryptable: {AppPrefsKeys.standalonePassword},
          upgradeState: SecureStorageUpgradeState.legacyDataUnreadable,
          upgradeReason: SecureStorageUpgradeReason.missingKeyMaterial,
          initializes: false,
        );
        var cleared = 0;
        await expectLater(
          SecureStorageMigration.resetForReauthentication(
            storage: probe,
            isAndroid: false,
            keyNames: () async => probe.keyNames,
            keyMaterial: () async => 'gone',
            clearAndroidStorage: () async {
              cleared++;
              return probe.clearAll();
            },
          ),
          throwsA(isA<AuthStorageWait>()),
        );
        expect(cleared, 0);
        expect(probe.deletedKeys, isEmpty);
        expect(await SecureStorageMigration.isDone(), isFalse);
      },
    );
  });
}
