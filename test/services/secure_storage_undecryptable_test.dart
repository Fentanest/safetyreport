// D256: a secure store this phone can never decrypt is offered the user-confirmed minimum reset instead of the
// retry-only dead end. The plugin is driven through its REAL method channel (`plugins.it_nomads.com/
// flutter_secure_storage`) with its actual answer shapes: `checkUpgradeStatus` maps as UpgradeInspector.java builds
// them and failures as `PlatformException(code: 'Exception encountered', message, details: stack)` from
// FlutterSecureStoragePlugin.handleException. The fake models the plugin's state (values that decrypt, values that
// do not, whether initialize succeeds); it never stores real credentials.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/screens/secure_storage_recovery_screen.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/secure_storage_migration.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

class _Plugin {
  _Plugin({
    Map<String, String>? readable,
    Set<String>? undecryptable,
    this.inspection = 'ok',
    this.inspectionReason = 'none',
    this.initializes = true,
    this.transient = false,
  }) : readable = readable ?? {},
       undecryptable = undecryptable ?? {};

  final Map<String, String> readable;
  final Set<String> undecryptable;
  String inspection, inspectionReason;
  bool initializes;

  /// Every decrypting call fails although the key is fine (e.g. a Keystore hiccup).
  bool transient;
  final calls = <String>[];
  var cleared = 0;

  List<String> get names =>
      ({...readable.keys, ...undecryptable}).toList()..sort();

  Never _fail(String message, String cause) => throw PlatformException(
    code: 'Exception encountered',
    message: message,
    details:
        '$cause: $message\n\tat com.it_nomads.fluttersecurestorage.FlutterSecureStorage.decodeRawValue',
  );

  void _init() {
    if (!initializes) {
      _fail(
        'Migration failed after algorithm change (Bad padding, wrong key for cipher algorithm). '
            'Enable resetOnError=true or call deleteAll().',
        'java.lang.Exception',
      );
    }
  }

  Future<Object?> handle(MethodCall call) async {
    final key = (call.arguments as Map)['key'] as String?;
    calls.add(key == null ? call.method : '${call.method}:$key');
    switch (call.method) {
      case 'checkUpgradeStatus':
        // UpgradeInspector.inspect: no stored entry → ok ("No stored data.") before any key check.
        final empty = names.isEmpty;
        return {
          'state': empty ? 'ok' : inspection,
          'reason': empty ? 'none' : inspectionReason,
          'entryCount': names.length,
          'willDiscardOnNextAccess': false,
          'details': 'synthetic',
        };
      case 'readAll':
        _init();
        if (transient || undecryptable.isNotEmpty) {
          _fail('Tag mismatch', 'javax.crypto.AEADBadTagException');
        }
        return Map<String, String>.of(readable);
      case 'read':
        _init();
        if (transient || undecryptable.contains(key)) {
          _fail('Tag mismatch', 'javax.crypto.AEADBadTagException');
        }
        return readable[key];
      case 'containsKey':
        _init();
        return names.contains(key);
      case 'delete':
        _init();
        readable.remove(key);
        undecryptable.remove(key);
        return null;
      case 'write':
        _init();
        readable[key!] = (call.arguments as Map)['value'] as String;
        return null;
    }
    throw MissingPluginException(call.method);
  }

  /// Native `resetSecureStorageForReauthentication` for this namespace: the plugin's own files.
  Future<bool> clearFiles() async {
    cleared++;
    readable.clear();
    undecryptable.clear();
    inspection = 'ok';
    inspectionReason = 'none';
    initializes = true;
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Plugin plugin;
  const storage = FlutterSecureStorage();

  void install(_Plugin p) {
    plugin = p;
    // This file never installs the in-memory test platform, so the plugin's own MethodChannel platform is used.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, p.handle);
  }

  setUp(() {
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.secureStorageV11Initialized: true,
      'report_setting': 'kept',
    });
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
  });

  Future<SecureStorageReadiness> check() => SecureStorageMigration.checkReady(
    storage: storage,
    isAndroid: true,
    keyNames: () async => plugin.names,
  );
  Future<void> reset() => SecureStorageMigration.resetUndecryptable(
    storage: storage,
    keyNames: () async => plugin.names,
    clearAndroidStorage: plugin.clearFiles,
  );

  test(
    'key material gone (transferred from another phone): undecryptable, the plugin is not even opened',
    () async {
      install(
        _Plugin(
          undecryptable: {'community_session_v1', 'standalone_password'},
          inspection: 'legacyDataUnreadable',
          inspectionReason: 'missingKeyMaterial',
          initializes: false,
        ),
      );
      expect(await check(), SecureStorageReadiness.undecryptable);
      expect(plugin.calls, [
        'checkUpgradeStatus',
      ], reason: 'the inspection is read-only and nothing else ran');

      await reset();
      expect(
        plugin.cleared,
        1,
        reason:
            'the plugin cannot initialize: only its own files of this namespace',
      );
      expect(await check(), SecureStorageReadiness.ready);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('report_setting'), 'kept');
      expect(prefs.getBool(AppPrefsKeys.secureStorageV11Initialized), isTrue);
    },
  );

  test(
    'one value cannot be decrypted while the others read: only that key is deleted',
    () async {
      install(
        _Plugin(
          readable: {
            'standalone_password': 'synthetic-pw',
            'kakao_token': 'synthetic-k',
          },
          undecryptable: {'community_session_v1'},
        ),
      );
      expect(await check(), SecureStorageReadiness.undecryptable);
      expect(
        plugin.calls,
        isNot(contains('delete:community_session_v1')),
        reason: 'nothing deleted before consent',
      );

      await reset();
      expect(plugin.cleared, 0);
      expect(plugin.calls.where((c) => c.startsWith('delete')), [
        'delete:community_session_v1',
      ]);
      expect(plugin.readable, {
        'standalone_password': 'synthetic-pw',
        'kakao_token': 'synthetic-k',
      });
      expect(await check(), SecureStorageReadiness.ready);
    },
  );

  test(
    'inspection unreadable but the plugin still initializes: every value by name, its key files kept',
    () async {
      install(
        _Plugin(
          undecryptable: {'a', 'b'},
          inspection: 'legacyDataUnreadable',
          inspectionReason: 'decryptFailed',
        ),
      );
      expect(await check(), SecureStorageReadiness.undecryptable);
      await reset();
      expect(
        plugin.cleared,
        0,
        reason: 'the cached cipher stays consistent with the wrapped key file',
      );
      expect(plugin.calls.where((c) => c.startsWith('delete')), [
        'delete:a',
        'delete:b',
      ]);
      expect(await check(), SecureStorageReadiness.ready);
    },
  );

  test(
    'a transient fault (nothing reads although the key is fine) stays retry-only and deletes nothing',
    () async {
      install(_Plugin(readable: {'a': 'x', 'b': 'y'}, transient: true));
      expect(await check(), SecureStorageReadiness.unavailable);
      await expectLater(reset(), throwsA(isA<AuthStorageWait>()));
      expect(plugin.calls.where((c) => c.startsWith('delete')), isEmpty);
      expect(plugin.cleared, 0);
      plugin.transient = false;
      expect(
        await check(),
        SecureStorageReadiness.ready,
        reason: 'the values were kept',
      );
    },
  );

  test(
    'a channel failure of the inspection itself is not undecryptable',
    () async {
      install(_Plugin(readable: {'a': 'x'}));
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_channel, (call) async {
            if (call.method == 'checkUpgradeStatus')
              throw PlatformException(code: 'channel-error');
            return plugin.handle(call);
          });
      expect(await check(), SecureStorageReadiness.unavailable);
    },
  );

  group('screen', () {
    Widget app({
      required Future<void> Function() resetUndecryptable,
      required Future<void> Function() recovered,
    }) => SecureStorageRecoveryApp(
      readiness: SecureStorageReadiness.undecryptable,
      resetUndecryptable: resetUndecryptable,
      onRecovered: recovered,
      exit: () async {},
      reset: () async => fail('the re-login reset is not this state'),
      recheck: () async => fail('rechecking cannot fix an undecryptable value'),
    );

    testWidgets('refusing deletes nothing and stays', (tester) async {
      var resets = 0, recovered = 0;
      await tester.pumpWidget(
        app(
          resetUndecryptable: () async => resets++,
          recovered: () async => recovered++,
        ),
      );
      expect(find.text('저장된 로그인 정보를 이 폰에서 읽을 수 없어요'), findsOneWidget);
      expect(find.byKey(const Key('secureStorageRecheck')), findsNothing);
      await tester.tap(
        find.byKey(const Key('secureStorageResetUndecryptable')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('취소'));
      await tester.pumpAndSettle();
      expect((resets, recovered), (0, 0));
      expect(
        find.byKey(const Key('secureStorageResetUndecryptable')),
        findsOneWidget,
      );
    });

    testWidgets(
      'confirming deletes then continues the normal start (main again → T2/T3)',
      (tester) async {
        final log = <String>[];
        await tester.pumpWidget(
          app(
            resetUndecryptable: () async => log.add('reset'),
            recovered: () async => log.add('main'),
          ),
        );
        await tester.tap(
          find.byKey(const Key('secureStorageResetUndecryptable')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('지우기'));
        await tester.pumpAndSettle();
        expect(log, ['reset', 'main']);
      },
    );

    testWidgets('a failed deletion says so and does not continue', (
      tester,
    ) async {
      var recovered = 0;
      await tester.pumpWidget(
        app(
          resetUndecryptable: () async => throw const AuthStorageWait(),
          recovered: () async => recovered++,
        ),
      );
      await tester.tap(
        find.byKey(const Key('secureStorageResetUndecryptable')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('지우기'));
      await tester.pumpAndSettle();
      expect(recovered, 0);
      expect(find.textContaining('지우지 못했어요'), findsOneWidget);
    });
  });
}
