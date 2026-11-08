import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/services/db_export_location.dart';
import 'package:safetyreport/services/app_storage_paths.dart';
import 'package:safetyreport/services/file_storage.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.fentanest.mysafetyreport/permissions');
  const storage = ExportStorageAccess.channel;
  const saved = SavedDbExport(
    uri: 'content://media/external/file/42',
    filename: 'fixture.db',
    location: 'Documents/mysafetyreport/',
    downloads: true,
  );
  final calls = <MethodCall>[];
  setUp(() {
    calls.clear();
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(storage, (call) async {
          calls.add(call);
          return calls.length == 1 ? saved.arguments : null;
        });
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(storage, null);
  });
  test(
    'completed document metadata is retained; SAF cancellation returns no completed file',
    () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            return calls.length == 1 ? saved.arguments : null;
          });
      final result = await DbExportLocation.publish(
        File('/fixture/cache/fixture.db'),
      );
      expect(result!.arguments, saved.arguments);
      expect(calls.single.arguments, {
        'path': '/fixture/cache/fixture.db',
        'databaseOnly': true,
        'filename': 'fixture.db',
        'directory': '${AppStoragePaths.exportsDisplayLabel}/',
        'interactive': false,
      });
      expect(
        await DbExportLocation.publish(File('/fixture/cache/fixture.db')),
        isNull,
      );
    },
  );
  test('DB export refuses other extensions before any native write', () async {
    await expectLater(
      DbExportLocation.publish(File('/fixture/cache/fixture.txt')),
      throwsArgumentError,
    );
    await expectLater(
      DbExportLocation.stage('fixture.txt'),
      throwsArgumentError,
    );
    expect(calls, isEmpty);
  });

  test(
    'publish failure logs a fixed cause and preserves the original exception',
    () async {
      final failure = PlatformException(
        code: 'synthetic-private-token',
        message: '/data/private/source.db',
        details: 'secret-value',
      );
      final lines = <String>[];
      final originalPrint = debugPrint;
      debugPrint = (message, {wrapWidth}) {
        if (message != null) lines.add(message);
      };
      addTearDown(() => debugPrint = originalPrint);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(storage, (_) async => throw failure);
      await expectLater(
        DbExportLocation.publish(File('/private/source.db')),
        throwsA(
          isA<PlatformException>().having(
            (e) => e.code,
            'unchanged code',
            failure.code,
          ),
        ),
      );
      expect(lines, ['SR_DB_EXPORT failed step=publish code=platform']);
      expect(lines.join(), isNot(contains('private')));
      expect(lines.join(), isNot(contains('secret')));
    },
  );

  test(
    'missing file application is recoverable and does not fabricate a URI',
    () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            throw PlatformException(code: 'NO_ACTIVITY');
          });
      expect(await DbExportLocation.open(saved), isFalse);
      expect(calls.single.arguments, {
        ...saved.arguments,
        'action': 'location',
      });
    },
  );
  testWidgets(
    'background completion posts notification without opening another app',
    (tester) async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            return null;
          });
      late BuildContext context;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (c) {
              context = c;
              return const Scaffold();
            },
          ),
        ),
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await DbExportLocation.completed(context, saved);
      expect(calls.map((c) => c.method), ['notifyDbExport']);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    },
  );
  testWidgets(
    'foreground completion opens nothing until the user taps the snack bar action',
    (tester) async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            return false;
          });
      late BuildContext context;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (c) {
                context = c;
                return const SizedBox();
              },
            ),
          ),
        ),
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await DbExportLocation.completed(context, saved);
      await tester.pump();
      await tester.pump(const Duration(seconds: 6));
      expect(calls, isEmpty);
      expect(find.byType(AlertDialog), findsNothing);
      await tester.tap(find.text('저장 위치 열기'));
      await tester.pumpAndSettle();
      expect(calls.map((c) => c.method), ['openDbExport']);
      expect(calls.single.arguments['action'], 'location');
      // 폴더를 열 수 없으면 빈 선택 창 대신 파일 이름과 위치를 보여 준다.
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.text('파일 열기'), findsOneWidget);
      await tester.tap(find.text('확인'));
      await tester.pumpAndSettle();
    },
  );
  testWidgets(
    'file application failure shows actual location with open and share alternatives',
    (tester) async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            return false;
          });
      late BuildContext context;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (c) {
              context = c;
              return const Scaffold();
            },
          ),
        ),
      );
      final pending = DbExportLocation.showLocation(context, saved);
      await tester.pumpAndSettle();
      expect(find.textContaining(saved.filename), findsOneWidget);
      expect(find.text('파일 열기'), findsOneWidget);
      expect(find.text('공유'), findsOneWidget);
      await tester.tap(find.text('확인'));
      await tester.pumpAndSettle();
      await pending;
    },
  );
}
