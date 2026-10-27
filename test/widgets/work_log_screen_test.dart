import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/screens/work_log_screen.dart';
import 'package:safetyreport/services/work_log.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() => messenger.setMockMethodCallHandler(WorkLog.channel, null));
  testWidgets(
    'owned log rows show category, stage and errors at large text without raw metadata',
    (tester) async {
      tester.view.physicalSize = const Size(360, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      messenger.setMockMethodCallHandler(WorkLog.channel, (call) async {
        expect(call.arguments['owner_user_id'], 'synthetic-owner');
        if (call.method == 'workLogDates') return ['2026-10-27'];
        if (call.method == 'workLogRead') {
          return [
            jsonEncode({
              'category': 'upload',
              'stage': 'upload',
              'result_code': 'request_failed',
              'occurred_at_client': '2026-10-27T01:00:00Z',
              'counts': {'attempted': 2, 'failed': 2},
            }),
          ];
        }
        return null;
      });
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(2)),
            child: WorkLogScreen(owner: () async => 'synthetic-owner'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('공유자료 전송'), findsWidgets);
      expect(find.textContaining('요청에 실패했습니다'), findsOneWidget);
      expect(find.textContaining('시도 2'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets('no current account does not request someone else logs', (
    tester,
  ) async {
    var calls = 0;
    messenger.setMockMethodCallHandler(WorkLog.channel, (_) async {
      calls++;
      return null;
    });
    await tester.pumpWidget(
      MaterialApp(home: WorkLogScreen(owner: () async => null)),
    );
    await tester.pumpAndSettle();
    expect(calls, 0);
    expect(find.textContaining('커뮤니티에 로그인하면'), findsOneWidget);
  });
}
