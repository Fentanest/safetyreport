import '../support/pump_until.dart';
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/client_retirement_screen.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/server_connection_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
}

class _PausedPrefs extends SharedPreferencesStorePlatform {
  _PausedPrefs(this.delegate);
  final SharedPreferencesStorePlatform delegate;
  final saving = Completer<void>();
  final resume = Completer<void>();
  @override
  Future<Map<String, Object>> getAll() => delegate.getAll();
  @override
  Future<bool> clear() => delegate.clear();
  @override
  Future<bool> remove(String key) => delegate.remove(key);
  @override
  Future<bool> setValue(String type, String key, Object value) async {
    if (key.endsWith(AppPrefsKeys.pendingDbImport)) {
      saving.complete();
      await resume.future;
    }
    return delegate.setValue(type, key, value);
  }
}

class _Provider extends ReportProvider {
  int resets = 0;
  final reset = Completer<void>();
  @override
  String get baseUrl => 'http://fixture.test';
  @override
  String get apiKey => 'fixture';
  @override
  Future<void> resetConfig() async {
    resets++;
    await reset.future;
  }
}

void main() {
  late Directory dir;
  late PathProviderPlatform previousPaths;
  late _Provider provider;
  late Map<String, Object> original;
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('sr-retirement-cancel-');
    previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(dir.path);
    await databaseFactory.setDatabasesPath(dir.path);
    File('${dir.path}/existing.db').writeAsStringSync('existing data');
    original = {
      AppPrefsKeys.baseUrl: 'http://fixture.test',
      AppPrefsKeys.apiKey: 'fixture',
      AppPrefsKeys.appMode: 'server',
      AppPrefsKeys.pendingDbImport: 'convert:${dir.path}/existing.db',
    };
    SharedPreferences.setMockInitialValues(original);
    provider = _Provider();
  });
  tearDown(() async {
    ClientRetirementScreen.connectionCheckOverride = null;
    ClientRetirementScreen.downloadOverride = null;
    ClientRetirementScreen.detectKindOverride = null;
    ClientRetirementScreen.preflightOverride = null;
    PathProviderPlatform.instance = previousPaths;
    provider.dispose();
    await dir.delete(recursive: true);
  });

  Future<void> tick(WidgetTester tester, [int count = 8]) async {
    for (var i = 0; i < count; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> open(WidgetTester tester, bool Function() ready) async {
    await tester.pumpWidget(
      ChangeNotifierProvider<ReportProvider>.value(
        value: provider,
        child: const MaterialApp(home: ClientRetirementScreen()),
      ),
    );
    await tester.tap(find.widgetWithText(FilledButton, '확인'));
    await pumpUntil(
      tester,
      ready,
      reason: 'retirement operation reached its checkpoint',
    );
  }

  Future<void> unchanged() async {
    final prefs = await SharedPreferences.getInstance();
    expect({for (final key in prefs.getKeys()) key: prefs.get(key)}, original);
    expect(File('${dir.path}/existing.db').readAsStringSync(), 'existing data');
    expect(provider.resets, 0);
  }

  for (final status in [401, 403, 429, 503]) {
    testWidgets(
      'HTTP connection failure $status is visible on retirement retry screen',
      (tester) async {
        ClientRetirementScreen.connectionCheckOverride = (url, _) async =>
            ServerConnectionResult.httpError(
              normalizedUrl: url,
              statusCode: status,
            );
        await open(tester, () => find.text('다시 시도').evaluate().isNotEmpty);
        expect(find.text('서버 오류가 났어요. ($status)'), findsOneWidget);
        expect(find.text('다시 시도'), findsOneWidget);
        expect(find.text('나중에 하기'), findsOneWidget);
        await unchanged();
      },
    );
  }

  for (final stage in ['connection', 'download', 'detect', 'preflight']) {
    testWidgets(
      'cancel $stage ignores late success and preserves existing data',
      (tester) async {
        final blocked = Completer<void>();
        String? target;
        var downloads = 0;
        var entered = false;
        ClientRetirementScreen.connectionCheckOverride = (url, _) async {
          if (stage == 'connection') {
            entered = true;
            await blocked.future;
          }
          return ServerConnectionResult.ok(normalizedUrl: url);
        };
        ClientRetirementScreen.downloadOverride = (path) async {
          downloads++;
          target = path;
          await File(path).writeAsString('partial fixture');
          if (stage == 'download') {
            entered = true;
            await blocked.future;
            await File(path).writeAsString('late completed fixture');
          }
        };
        ClientRetirementScreen.detectKindOverride = (_) async {
          if (stage == 'detect') {
            entered = true;
            await blocked.future;
          }
          return 'server';
        };
        ClientRetirementScreen.preflightOverride = (_) async {
          if (stage == 'preflight') {
            entered = true;
            await blocked.future;
          }
        };
        await open(tester, () => entered);
        expect(find.text('취소'), findsOneWidget);
        await tester.tap(find.text('취소'));
        await tester.pump();
        expect(find.text('취소했어요. 기존 자료와 설정은 그대로예요.'), findsOneWidget);
        expect(find.text('다시 시도'), findsOneWidget);
        expect(find.text('나중에 하기'), findsOneWidget);
        await unchanged();
        // A stopped request can still finish, including producing its file late.
        blocked.complete();
        await tick(tester, 20);
        expect(find.text('취소했어요. 기존 자료와 설정은 그대로예요.'), findsOneWidget);
        await unchanged();
        if (stage == 'connection') {
          expect(downloads, 0);
        } else {
          expect(target, isNotNull);
          await pumpUntil(
            tester,
            () => !File(target!).existsSync(),
            reason: 'cancelled partial file removed',
          );

          expect(
            File(target!).existsSync(),
            isFalse,
            reason: dir.listSync(recursive: true).map((e) => e.path).join('\n'),
          );
        }
      },
    );
  }

  testWidgets(
    'old attempt cannot hide cancellation on a retry or change its screen',
    (tester) async {
      final old = Completer<ServerConnectionResult>();
      final next = Completer<ServerConnectionResult>();
      var calls = 0;
      var downloads = 0;
      ClientRetirementScreen.connectionCheckOverride = (_, _) =>
          calls++ == 0 ? old.future : next.future;
      ClientRetirementScreen.downloadOverride = (_) async {
        downloads++;
      };
      await open(tester, () => calls == 1);
      await tester.tap(find.text('취소'));
      await tester.pump();
      await tester.tap(find.text('다시 시도'));
      await tester.pump();
      old.complete(ServerConnectionResult.ok(normalizedUrl: provider.baseUrl));
      await tick(tester);
      expect(find.text('연결하는 중…'), findsOneWidget);
      expect(find.text('취소'), findsOneWidget);
      expect(downloads, 0);
      await tester.tap(find.text('취소'));
      await tester.pump();
      next.completeError(StateError('late failure'));
      await tick(tester);
      expect(find.text('취소했어요. 기존 자료와 설정은 그대로예요.'), findsOneWidget);
      await unchanged();
    },
  );

  testWidgets('pending record write hides cancel before its first await', (
    tester,
  ) async {
    final previous = SharedPreferencesStorePlatform.instance;
    final paused = _PausedPrefs(previous);
    SharedPreferencesStorePlatform.instance = paused;
    addTearDown(() => SharedPreferencesStorePlatform.instance = previous);
    ClientRetirementScreen.connectionCheckOverride = (url, _) async =>
        ServerConnectionResult.ok(normalizedUrl: url);
    ClientRetirementScreen.downloadOverride = (_) async {};
    ClientRetirementScreen.detectKindOverride = (_) async => 'server';
    ClientRetirementScreen.preflightOverride = (_) async {};
    await open(tester, () => paused.saving.isCompleted);
    expect(paused.saving.isCompleted, isTrue);
    expect(provider.resets, 0);
    expect(find.text('취소'), findsNothing);
    await tester.pump(const Duration(minutes: 5));
    expect(find.text('취소'), findsNothing);
    expect(find.text('다시 시도'), findsNothing);
    paused.resume.complete();
    await pumpUntil(
      tester,
      () => provider.resets == 1,
      reason: 'pending save handed off',
    );
    expect(provider.resets, 1);
    provider.reset.complete();
    await tick(tester);
  });

  testWidgets(
    'pending save and settings change hide cancellation without a timeout',
    (tester) async {
      ClientRetirementScreen.connectionCheckOverride = (url, _) async =>
          ServerConnectionResult.ok(normalizedUrl: url);
      ClientRetirementScreen.downloadOverride = (path) async =>
          File(path).writeAsString('fixture');
      ClientRetirementScreen.detectKindOverride = (_) async => 'server';
      ClientRetirementScreen.preflightOverride = (_) async {};
      await open(tester, () => provider.resets == 1);
      expect(provider.resets, 1);
      expect(find.text('취소'), findsNothing);
      expect(find.text('다시 시도'), findsNothing);
      await tester.pump(const Duration(minutes: 5));
      expect(find.text('취소'), findsNothing);
      expect(find.text('다시 시도'), findsNothing);
      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getString(AppPrefsKeys.pendingDbImport),
        isNot(original[AppPrefsKeys.pendingDbImport]),
      );
      provider.reset.complete();
      await tick(tester);
    },
  );
}
