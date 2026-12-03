import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/app_exit.dart';

const _exitChannel = MethodChannel('com.fentanest.mysafetyreport/app_exit');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final originalDisposal = AppExit.ownedControlDisposal;
  final originalClose = AppExit.closeDatabase;
  final originalBackgroundWork = AppExit.backgroundWork;

  tearDown(() {
    messenger.setMockMethodCallHandler(_exitChannel, null);
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    AppExit.ownedControlDisposal = originalDisposal;
    AppExit.closeDatabase = originalClose;
    AppExit.backgroundWork = originalBackgroundWork;
    AppExit.debugResetCleanup();
  });

  testWidgets('Android finishes only after control and DB cleanup', (
    tester,
  ) async {
    final control = Completer<bool>();
    final database = Completer<void>();
    final calls = <String>[];
    AppExit.ownedControlDisposal = (_) {
      calls.add('control');
      return control.future;
    };
    AppExit.closeDatabase = () {
      calls.add('database');
      return database.future;
    };
    AppExit.backgroundWork = () => false;
    messenger.setMockMethodCallHandler(_exitChannel, (call) async {
      calls.add(call.method);
      return null;
    });
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      calls.add(call.method);
      return null;
    });

    final exit = AppExit.closeThenPop();
    expect(calls, ['control']);
    control.complete(true);
    await tester.pump();
    expect(calls, ['control', 'database']);

    database.complete();
    await exit;
    expect(calls, ['control', 'database', 'finish']);
  }, variant: const TargetPlatformVariant({TargetPlatform.android}));

  testWidgets('iOS sends the existing platform pop', (tester) async {
    final calls = <String>[];
    AppExit.ownedControlDisposal = (_) async => true;
    AppExit.closeDatabase = () async {};
    AppExit.backgroundWork = () => false;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      calls.add(call.method);
      return null;
    });

    await AppExit.closeThenPop();
    expect(calls, ['SystemNavigator.pop']);
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS}));
}
