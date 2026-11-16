// D256: a secure store this phone can never decrypt is offered the user-confirmed minimum reset instead of the
// retry-only dead end — and ONLY then (review P1): the plugin's "unreadable" inspection mixes permanent states with
// transient KeyStore faults, so it counts only with deterministic evidence.
//
// The plugin is driven through its REAL method channel (`plugins.it_nomads.com/flutter_secure_storage`) with its
// actual answer shapes: `checkUpgradeStatus` maps as UpgradeInspector.java builds them (state + reason) and failures
// as `PlatformException(code: 'Exception encountered', message, details: stack)` from
// FlutterSecureStoragePlugin.handleException. The fake models the plugin's state (values that decrypt, values that do
// not, whether initialize succeeds); it never stores real credentials. `keyMaterial` stands for the native
// `secureStorageKeyMaterial` answer (gone / present / unknown).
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

/// The app's own secure-storage channel: the noBackup escape counter (MainActivity → SecureStorageRecovery).
const _native = MethodChannel('com.fentanest.mysafetyreport/secure_storage');

class _Plugin {
  _Plugin({
    Map<String, String>? readable,
    Set<String>? undecryptable,
    this.inspection = 'ok',
    this.inspectionReason = 'none',
    this.initializes = true,
    this.keyMaterial = 'present',
  }) : readable = readable ?? {},
       undecryptable = undecryptable ?? {};

  final Map<String, String> readable;
  final Set<String> undecryptable;
  String inspection, inspectionReason, keyMaterial;

  /// false = initialize fails (a KeyStore fault, transient or not): every call errors before touching a value.
  bool initializes;

  /// Initialize fails this many more times, then succeeds (the state changes between two calls).
  int initFailuresLeft = 0;
  final calls = <String>[];
  var cleared = 0;

  List<String> get names =>
      ({...readable.keys, ...undecryptable}).toList()..sort();

  Never _fail(String message, String cause) => throw PlatformException(
    code: 'Exception encountered',
    message: message,
    details:
        '$cause: $message\n\tat com.it_nomads.fluttersecurestorage.FlutterSecureStorage',
  );

  void _init() {
    if (!initializes) {
      _fail('Keystore operation failed', 'android.security.KeyStoreException');
    }
    if (initFailuresLeft > 0) {
      initFailuresLeft--;
      _fail('Keystore operation failed', 'android.security.KeyStoreException');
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
        if (undecryptable.isNotEmpty) {
          _fail('Tag mismatch', 'javax.crypto.AEADBadTagException');
        }
        return Map<String, String>.of(readable);
      case 'read':
        _init();
        if (undecryptable.contains(key)) {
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

  Iterable<String> get deletes => calls.where((c) => c.startsWith('delete'));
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

  int? nativeStarts; // null = no counter file
  setUp(() {
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.secureStorageV11Initialized: true,
      'report_setting': 'kept',
    });
    nativeStarts = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_native, (call) async {
          switch (call.method) {
            case 'noteSecureStorageUnreadableStart':
              return nativeStarts = (nativeStarts ?? 0) + 1;
            case 'clearSecureStorageUnreadableStarts':
              nativeStarts = null;
              return true;
          }
          throw MissingPluginException(call.method);
        });
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      ..setMockMethodCallHandler(_channel, null)
      ..setMockMethodCallHandler(_native, null);
  });

  Future<SecureStorageReadiness> check() => SecureStorageMigration.checkReady(
    storage: storage,
    isAndroid: true,
    keyNames: () async => plugin.names,
    keyMaterial: () async => plugin.keyMaterial,
  );
  Future<void> reset() => SecureStorageMigration.resetUndecryptable(
    storage: storage,
    keyNames: () async => plugin.names,
    keyMaterial: () async => plugin.keyMaterial,
    clearAndroidStorage: plugin.clearFiles,
  );

  group(
    'review P1: an ambiguous inspection reason alone is never "can never be read"',
    () {
      test(
        'missingKeyMaterial while the KeyStore could not be read → retry only; the plugin is not opened, nothing deleted',
        () async {
          install(
            _Plugin(
              readable: {'standalone_password': 'synthetic-pw'},
              inspection: 'legacyDataUnreadable',
              inspectionReason: 'missingKeyMaterial',
              initializes: false,
              keyMaterial: 'unknown',
            ),
          );
          expect(await check(), SecureStorageReadiness.unavailable);
          expect(
            plugin.calls,
            ['checkUpgradeStatus'],
            reason:
                'no initialize that could mint a new key and erase evidence',
          );
          await expectLater(reset(), throwsA(isA<AuthStorageWait>()));
          expect(plugin.cleared, 0);
          expect(plugin.deletes, isEmpty);
          // The KeyStore answers again: the store was fine.
          plugin
            ..inspection = 'ok'
            ..inspectionReason = 'none'
            ..initializes = true
            ..keyMaterial = 'present';
          expect(await check(), SecureStorageReadiness.ready);
          expect(plugin.readable, {'standalone_password': 'synthetic-pw'});
        },
      );

      test(
        'missingKeyMaterial with the key still present (inspector false alarm) → retry only',
        () async {
          install(
            _Plugin(
              readable: {'a': 'x'},
              inspection: 'legacyDataUnreadable',
              inspectionReason: 'missingKeyMaterial',
              keyMaterial: 'present',
            ),
          );
          expect(await check(), SecureStorageReadiness.unavailable);
          await expectLater(reset(), throwsA(isA<AuthStorageWait>()));
          expect(plugin.cleared, 0);
          expect(plugin.deletes, isEmpty);
        },
      );

      test(
        'decryptFailed while initialize fails (a KeyStore fault) → retry only, nothing deleted',
        () async {
          install(
            _Plugin(
              undecryptable: {'a', 'b'},
              inspection: 'legacyDataUnreadable',
              inspectionReason: 'decryptFailed',
              initializes: false,
            ),
          );
          expect(await check(), SecureStorageReadiness.unavailable);
          await expectLater(reset(), throwsA(isA<AuthStorageWait>()));
          expect(plugin.cleared, 0);
          expect(plugin.deletes, isEmpty);
        },
      );

      test(
        'decryptFailed but every value reads once initialized (transient trial) → retry only',
        () async {
          install(
            _Plugin(
              readable: {'a': 'x'},
              inspection: 'legacyDataUnreadable',
              inspectionReason: 'decryptFailed',
            ),
          );
          expect(await check(), SecureStorageReadiness.unavailable);
          expect(plugin.deletes, isEmpty);
        },
      );

      test(
        'the deletion re-check sees a transient reason → nothing deleted even after the screen said undecryptable',
        () async {
          install(
            _Plugin(
              undecryptable: {'a'},
              inspection: 'legacyDataUnreadable',
              inspectionReason: 'missingKeyMaterial',
              initializes: false,
              keyMaterial: 'gone',
            ),
          );
          expect(await check(), SecureStorageReadiness.undecryptable);
          plugin.keyMaterial =
              'unknown'; // the KeyStore cannot be read at the moment of deletion
          await expectLater(reset(), throwsA(isA<AuthStorageWait>()));
          expect(plugin.cleared, 0);
          expect(plugin.deletes, isEmpty);
          expect(plugin.undecryptable, {'a'});
        },
      );

      test(
        'a channel failure of the inspection itself is not undecryptable',
        () async {
          install(_Plugin(readable: {'a': 'x'}));
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(_channel, (call) async {
                if (call.method == 'checkUpgradeStatus') {
                  throw PlatformException(code: 'channel-error');
                }
                return plugin.handle(call);
              });
          expect(await check(), SecureStorageReadiness.unavailable);
        },
      );

      test(
        'readAll fails because initialize fails (transient) → retry only, nothing deleted',
        () async {
          install(_Plugin(readable: {'a': 'x', 'b': 'y'}, initializes: false));
          expect(await check(), SecureStorageReadiness.unavailable);
          await expectLater(reset(), throwsA(isA<AuthStorageWait>()));
          expect(plugin.cleared, 0);
          expect(plugin.deletes, isEmpty);
          plugin.initializes = true;
          expect(
            await check(),
            SecureStorageReadiness.ready,
            reason: 'the values were kept',
          );
        },
      );
    },
  );

  test(
    'review 4 P3-2: a missing native channel is never a cleared counter — the read is not reported ready',
    () async {
      install(_Plugin(readable: {'a': 'x'}));
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_native, null);
      expect(await check(), SecureStorageReadiness.unavailable);
    },
  );

  group('established: the user-confirmed minimum reset is offered', () {
    for (final reason in [
      'removedCipher',
      'missingAlgorithmMarkers',
      'legacyBackendPresent',
    ]) {
      test(
        'permanent reason $reason (decided from the plugin files alone) → undecryptable, plugin not opened',
        () async {
          install(
            _Plugin(
              undecryptable: {'a'},
              inspection: 'legacyDataUnreadable',
              inspectionReason: reason,
              initializes: false,
            ),
          );
          expect(await check(), SecureStorageReadiness.undecryptable);
          expect(plugin.calls, ['checkUpgradeStatus']);
          await reset();
          expect(
            plugin.cleared,
            1,
            reason:
                'the plugin cannot initialize: only its own files of this namespace',
          );
          expect(await check(), SecureStorageReadiness.ready);
        },
      );
    }

    test(
      'key material proven gone (transferred from another phone) → undecryptable; files of this namespace only',
      () async {
        install(
          _Plugin(
            undecryptable: {'community_session_v1', 'standalone_password'},
            inspection: 'legacyDataUnreadable',
            inspectionReason: 'missingKeyMaterial',
            initializes: false,
            keyMaterial: 'gone',
          ),
        );
        expect(await check(), SecureStorageReadiness.undecryptable);
        expect(plugin.calls, [
          'checkUpgradeStatus',
        ], reason: 'the plugin is not opened before the decision');
        await reset();
        expect(plugin.cleared, 1);
        expect(await check(), SecureStorageReadiness.ready);
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString('report_setting'), 'kept');
        expect(prefs.getBool(AppPrefsKeys.secureStorageV11Initialized), isTrue);
      },
    );

    test(
      'one value fails after initialize while the others read → only that key is deleted',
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
          plugin.deletes,
          isEmpty,
          reason: 'nothing deleted before consent',
        );
        await reset();
        expect(plugin.cleared, 0);
        expect(plugin.deletes, ['delete:community_session_v1']);
        expect(plugin.readable, {
          'standalone_password': 'synthetic-pw',
          'kakao_token': 'synthetic-k',
        });
        expect(await check(), SecureStorageReadiness.ready);
      },
    );

    test(
      'decryptFailed and every value fails after initialize → every value by name, key files kept',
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
          reason:
              'the cached cipher stays consistent with the wrapped key file',
        );
        expect(plugin.deletes, ['delete:a', 'delete:b']);
        expect(await check(), SecureStorageReadiness.ready);
      },
    );
  });

  group(
    'escape (orchestrator decision): the user may choose to delete only after the failure persisted',
    () {
      Future<void> userReset() =>
          SecureStorageMigration.resetUnreadableByUserChoice(
            storage: storage,
            keyNames: () async => plugin.names,
            keyMaterial: () async => plugin.keyMaterial,
            clearAndroidStorage: plugin.clearFiles,
            isAndroid: true,
          );

      test(
        'consecutive unavailable starts are counted and a ready read clears the count',
        () async {
          expect(await SecureStorageMigration.noteUnavailableStart(), 1);
          expect(await SecureStorageMigration.noteUnavailableStart(), 2);
          install(_Plugin(readable: {'a': 'x'}));
          expect(await check(), SecureStorageReadiness.ready);
          expect(nativeStarts, isNull, reason: 'a ready read ends the run');
          expect(
            SecureStorageMigration.offersUserReset(
              unavailableStarts: 1,
              failedRechecks: 5,
            ),
            isFalse,
          );
          expect(
            SecureStorageMigration.offersUserReset(
              unavailableStarts: 2,
              failedRechecks: 0,
            ),
            isFalse,
          );
          expect(
            SecureStorageMigration.offersUserReset(
              unavailableStarts: 2,
              failedRechecks: 1,
            ),
            isTrue,
          );
        },
      );

      test(
        'chosen with nothing established: only the plugin files of this namespace, app settings kept',
        () async {
          install(
            _Plugin(
              undecryptable: {'community_session_v1', 'standalone_password'},
              inspection: 'legacyDataUnreadable',
              inspectionReason: 'missingKeyMaterial',
              initializes: false,
              keyMaterial: 'unknown',
            ),
          );
          await SecureStorageMigration.noteUnavailableStart();
          expect(await check(), SecureStorageReadiness.unavailable);
          await userReset();
          expect(plugin.cleared, 1);
          expect(plugin.deletes, isEmpty);
          final prefs = await SharedPreferences.getInstance();
          expect(prefs.getString('report_setting'), 'kept');
          expect(nativeStarts, isNull);
          expect(await check(), SecureStorageReadiness.ready);
        },
      );

      test(
        'review 3 P2: chosen with nothing established but the plugin initializes now → nothing deleted',
        () async {
          install(
            _Plugin(
                undecryptable: {'a'},
                inspection: 'legacyDataUnreadable',
                inspectionReason: 'missingKeyMaterial',
                keyMaterial: 'unknown',
              )
              ..initFailuresLeft =
                  1, // readAll fails, the later containsKey initializes
          );
          await expectLater(
            userReset(),
            throwsA(
              isA<StateError>().having(
                (e) => e.message,
                'message',
                'secure_storage_state_changed',
              ),
            ),
          );
          expect(plugin.cleared, 0);
          expect(plugin.deletes, isEmpty);
          expect(plugin.undecryptable, {'a'});
        },
      );

      test('review 3 P3-4: the deletion itself refuses off Android', () async {
        install(_Plugin(undecryptable: {'a'}, initializes: false));
        await expectLater(
          SecureStorageMigration.resetUnreadableByUserChoice(
            storage: storage,
            keyNames: () async => plugin.names,
            keyMaterial: () async => plugin.keyMaterial,
            clearAndroidStorage: plugin.clearFiles,
            isAndroid: false,
          ),
          throwsA(isA<StateError>()),
        );
        expect(plugin.calls, isEmpty);
        expect(plugin.cleared, 0);
      });

      test('chosen but the store reads now: nothing is deleted', () async {
        install(_Plugin(readable: {'a': 'x'}));
        await userReset();
        expect(plugin.cleared, 0);
        expect(plugin.deletes, isEmpty);
        expect(plugin.readable, {'a': 'x'});
      });

      test(
        'chosen while a value fails after initialize: the D256 minimum (that key only)',
        () async {
          install(_Plugin(readable: {'a': 'x'}, undecryptable: {'b'}));
          await userReset();
          expect(plugin.cleared, 0);
          expect(plugin.deletes, ['delete:b']);
          expect(plugin.readable, {'a': 'x'});
        },
      );
    },
  );

  group('screen', () {
    Widget app({
      required Future<void> Function() resetUndecryptable,
      required Future<void> Function() recovered,
      Future<SecureStorageReadiness> Function()? recheck,
    }) => SecureStorageRecoveryApp(
      readiness: SecureStorageReadiness.undecryptable,
      resetUndecryptable: resetUndecryptable,
      onRecovered: recovered,
      exit: () async {},
      reset: () async => fail('the re-login reset is not this state'),
      recheck: recheck ?? () async => SecureStorageReadiness.undecryptable,
    );

    testWidgets(
      'refusing deletes nothing and stays; a recheck is offered as a way out',
      (tester) async {
        var resets = 0, recovered = 0;
        await tester.pumpWidget(
          app(
            resetUndecryptable: () async => resets++,
            recovered: () async => recovered++,
          ),
        );
        expect(find.text('저장된 로그인 정보를 이 폰에서 읽을 수 없어요'), findsOneWidget);
        expect(find.byKey(const Key('secureStorageRecheck')), findsOneWidget);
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
      },
    );

    testWidgets(
      'recheck that now reads continues the normal start without deleting',
      (tester) async {
        var resets = 0, recovered = 0;
        await tester.pumpWidget(
          app(
            resetUndecryptable: () async => resets++,
            recovered: () async => recovered++,
            recheck: () async => SecureStorageReadiness.ready,
          ),
        );
        await tester.tap(find.byKey(const Key('secureStorageRecheck')));
        await tester.pumpAndSettle();
        expect((resets, recovered), (0, 1));
      },
    );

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

    Widget unavailable({
      required int starts,
      required Future<void> Function() resetByUserChoice,
      Future<void> Function()? recovered,
      bool supported = true,
    }) => SecureStorageRecoveryApp(
      readiness: SecureStorageReadiness.unavailable,
      countThisStart: true,
      noteStart: () async => starts,
      resetByUserChoice: resetByUserChoice,
      userResetSupported: supported,
      onRecovered: recovered ?? () async {},
      exit: () async {},
      recheck: () async => SecureStorageReadiness.unavailable,
    );
    final escape = find.byKey(const Key('secureStorageResetByUserChoice'));
    final recheck = find.byKey(const Key('secureStorageRecheck'));

    testWidgets(
      'escape: not offered before the failure persisted across starts and a recheck',
      (tester) async {
        await tester.pumpWidget(
          unavailable(
            starts: 1,
            resetByUserChoice: () async => fail('not offered'),
          ),
        );
        await tester.pumpAndSettle();
        expect(escape, findsNothing);
        await tester.tap(recheck);
        await tester.pumpAndSettle();
        expect(escape, findsNothing, reason: 'only one start so far');
        await tester.pumpWidget(Container());
        await tester.pumpWidget(
          unavailable(
            starts: 2,
            resetByUserChoice: () async => fail('not offered'),
          ),
        );
        await tester.pumpAndSettle();
        expect(escape, findsNothing, reason: 'no recheck in this run yet');
      },
    );

    testWidgets(
      'escape: offered after persistence; refusing deletes nothing, confirming deletes then continues',
      (tester) async {
        final log = <String>[];
        await tester.pumpWidget(
          unavailable(
            starts: 2,
            resetByUserChoice: () async => log.add('reset'),
            recovered: () async => log.add('main'),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(recheck);
        await tester.pumpAndSettle();
        expect(escape, findsOneWidget);
        await tester.tap(escape);
        await tester.pumpAndSettle();
        expect(find.text('로그인 정보를 지우고 다시 시작할까요?'), findsOneWidget);
        await tester.tap(find.text('취소'));
        await tester.pumpAndSettle();
        expect(log, isEmpty);
        await tester.tap(escape);
        await tester.pumpAndSettle();
        await tester.tap(find.text('지우고 다시 시작'));
        await tester.pumpAndSettle();
        expect(log, ['reset', 'main']);
      },
    );

    testWidgets(
      'review 3 P3-1: a failure to record this start is shown, never swallowed, and offers nothing',
      (tester) async {
        await tester.pumpWidget(
          SecureStorageRecoveryApp(
            readiness: SecureStorageReadiness.unavailable,
            countThisStart: true,
            noteStart: () async => throw StateError('io'),
            resetByUserChoice: () async => fail('not offered'),
            userResetSupported: true,
            exit: () async {},
            recheck: () async => SecureStorageReadiness.unavailable,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('확인 기록을 남기지 못했어요. 저장된 자료는 그대로예요.'), findsOneWidget);
        expect(escape, findsNothing);
      },
    );

    testWidgets(
      'escape: never offered where the minimum scope does not exist (not Android)',
      (tester) async {
        await tester.pumpWidget(
          unavailable(
            starts: 9,
            supported: false,
            resetByUserChoice: () async => fail('no'),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(recheck);
        await tester.pumpAndSettle();
        expect(escape, findsNothing);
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
