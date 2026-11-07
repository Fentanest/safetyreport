import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/services/file_storage.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const permissionChannel = MethodChannel(
    'flutter.baseflow.com/permissions/methods',
  );
  final calls = <MethodCall>[];
  var sdk = 33;
  var granted = true;
  var requestGranted = false;
  var requests = 0;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ExportStorageAccess.androidForTest = true;
    calls.clear();
    sdk = 33;
    granted = true;
    requestGranted = false;
    requests = 0;
    messenger.setMockMethodCallHandler(permissionChannel, (call) async {
      if (call.method == 'checkPermissionStatus') return granted ? 1 : 0;
      if (call.method == 'requestPermissions') {
        requests++;
        granted = requestGranted;
        return {15: granted ? 1 : 0};
      }
      throw StateError('unexpected permission call ${call.method}');
    });
    messenger.setMockMethodCallHandler(ExportStorageAccess.channel, (
      call,
    ) async {
      calls.add(call);
      if (call.method == 'getAndroidSdkInt') return sdk;
      final directory = (call.arguments as Map)['directory'] as String;
      if (directory.startsWith('Documents/')) {
        throw PlatformException(code: 'EXPORT_LOCATION_REQUIRED');
      }
      return {
        'uri': 'content://exports/1',
        'filename': 'renamed.db',
        'location': directory,
        'downloads': false,
      };
    });
  });
  tearDown(() {
    ExportStorageAccess.androidForTest = null;
    messenger.setMockMethodCallHandler(ExportStorageAccess.channel, null);
    messenger.setMockMethodCallHandler(permissionChannel, null);
  });

  Future<BuildContext> mount(WidgetTester tester) async {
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
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    return context;
  }

  for (final version in [29, 33]) {
    for (final choice in ['다운로드에 저장', '직접 위치 고르기', '취소']) {
      testWidgets(
        'API $version Documents failure waits for $choice; no storage permission',
        (tester) async {
          sdk = version;
          granted = false;
          final context = await mount(tester);
          final pending = PublicFileStorage.publish(
            File('/cache/fixture.db'),
            context: context,
          );
          await tester.pumpAndSettle();
          expect(
            find.text('문서 폴더에 저장하지 못했어요. 다운로드 폴더에 저장할까요?'),
            findsOneWidget,
          );
          expect(calls.where((c) => c.method == 'publish'), hasLength(1));
          expect(requests, 0);
          if (choice == '직접 위치 고르기') {
            messenger.setMockMethodCallHandler(ExportStorageAccess.channel, (
              call,
            ) async {
              calls.add(call);
              return {
                'uri': 'content://picked/1',
                'filename': 'chosen.db',
                'location': '선택한 폴더',
                'downloads': false,
              };
            });
          }
          await tester.tap(find.text(choice));
          await tester.pumpAndSettle();
          final result = await pending;
          final saves = calls.where((c) => c.method == 'publish').toList();
          expect(saves, hasLength(choice == '취소' ? 1 : 2));
          if (choice == '취소') expect(result, isNull);
          if (choice == '다운로드에 저장') {
            expect(result!.location, startsWith('Download/'));
            expect((saves.last.arguments as Map)['pickLocation'], isNull);
          }
          if (choice == '직접 위치 고르기') {
            expect((saves.last.arguments as Map)['pickLocation'], isTrue);
          }
          expect(requests, 0);
        },
      );
    }
  }

  for (final allow in [false, true]) {
    testWidgets('API 28 explains and requests permission; grant=$allow', (
      tester,
    ) async {
      sdk = 28;
      granted = false;
      requestGranted = allow;
      messenger.setMockMethodCallHandler(ExportStorageAccess.channel, (
        call,
      ) async {
        calls.add(call);
        if (call.method == 'getAndroidSdkInt') return sdk;
        return {
          'uri': 'content://exports/1',
          'filename': 'fixture.db',
          'location': 'Documents/mysafetyreport/',
          'downloads': false,
        };
      });
      final context = await mount(tester);
      final pending = PublicFileStorage.publish(
        File('/cache/fixture.db'),
        context: context,
      );
      await tester.pumpAndSettle();
      expect(find.text('문서 폴더에 파일을 저장하려면 저장 권한이 필요해요.'), findsOneWidget);
      expect(calls.any((c) => c.method == 'publish'), isFalse);
      await tester.tap(find.text('계속'));
      await tester.pumpAndSettle();
      expect(requests, 1);
      expect(await pending, allow ? isNotNull : isNull);
      expect(
        calls.where((c) => c.method == 'publish'),
        hasLength(allow ? 1 : 0),
      );
      if (!allow) {
        expect(find.text(ExportStorageAccess.deniedMessage), findsOneWidget);
      }
    });
  }

  testWidgets(
    'background cannot ask or request permission; notice survives next foreground',
    (tester) async {
      sdk = 28;
      granted = false;
      final context = await mount(tester);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      expect(
        await PublicFileStorage.publish(
          File('/cache/fixture.db'),
          context: context,
        ),
        isNull,
      );
      expect(requests, 0);
      expect(calls.where((c) => c.method == 'publish'), isEmpty);
      expect(
        (await SharedPreferences.getInstance()).getBool(
          ExportStorageAccess.pendingKey,
        ),
        isTrue,
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await ExportStorageAccess.showPendingNotice(context);
      await tester.pump();
      expect(find.text(ExportStorageAccess.pendingMessage), findsOneWidget);
      expect(
        (await SharedPreferences.getInstance()).getBool(
          ExportStorageAccess.pendingKey,
        ),
        isNull,
      );
    },
  );

  testWidgets(
    'API 33 background Documents failure records notice without Download retry',
    (tester) async {
      final context = await mount(tester);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      expect(
        await PublicFileStorage.publish(
          File('/cache/fixture.db'),
          context: context,
        ),
        isNull,
      );
      expect(calls.where((c) => c.method == 'publish'), hasLength(1));
      expect(
        (await SharedPreferences.getInstance()).getBool(
          ExportStorageAccess.pendingKey,
        ),
        isTrue,
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    },
  );

  testWidgets(
    'activity leaves during choice; no save goes to the newly chosen destination',
    (tester) async {
      final context = await mount(tester);
      final pending = PublicFileStorage.publish(
        File('/cache/fixture.db'),
        context: context,
      );
      await tester.pumpAndSettle();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.tap(find.text('다운로드에 저장'));
      await tester.pumpAndSettle();
      expect(await pending, isNull);
      expect(calls.where((c) => c.method == 'publish'), hasLength(1));
      expect(
        (await SharedPreferences.getInstance()).getBool(
          ExportStorageAccess.pendingKey,
        ),
        isTrue,
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    },
  );
  testWidgets(
    'background SDK-check failure records a notice and preserves the failure',
    (tester) async {
      final context = await mount(tester);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      messenger.setMockMethodCallHandler(ExportStorageAccess.channel, (
        call,
      ) async {
        calls.add(call);
        throw PlatformException(code: 'SDK_UNAVAILABLE');
      });
      await expectLater(
        PublicFileStorage.publish(File('/cache/fixture.db'), context: context),
        throwsA(
          isA<PlatformException>().having(
            (e) => e.code,
            'code',
            'SDK_UNAVAILABLE',
          ),
        ),
      );
      expect(calls.map((c) => c.method), ['getAndroidSdkInt']);
      expect(
        (await SharedPreferences.getInstance()).getBool(
          ExportStorageAccess.pendingKey,
        ),
        isTrue,
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    },
  );

  testWidgets(
    'selected Download failure after backgrounding is still reported on next entry',
    (tester) async {
      final context = await mount(tester);
      final operation = PublicFileStorage.publish(
        File('/cache/fixture.db'),
        context: context,
      );
      await tester.pumpAndSettle();
      messenger.setMockMethodCallHandler(ExportStorageAccess.channel, (
        call,
      ) async {
        calls.add(call);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        throw PlatformException(code: 'DOWNLOAD_FAILED');
      });
      // Attach the error handler before driving the UI callback.
      final expected = expectLater(
        operation,
        throwsA(
          isA<PlatformException>().having(
            (e) => e.code,
            'code',
            'DOWNLOAD_FAILED',
          ),
        ),
      );
      await tester.tap(find.text('다운로드에 저장'));
      await tester.pumpAndSettle();
      await expected;
      expect(
        (await SharedPreferences.getInstance()).getBool(
          ExportStorageAccess.pendingKey,
        ),
        isTrue,
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    },
  );
}
