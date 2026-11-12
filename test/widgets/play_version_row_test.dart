import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:in_app_update/in_app_update.dart';
import 'package:safetyreport/services/play_update_status.dart';
import 'package:safetyreport/widgets/play_version_row.dart';
import '../services/play_update_status_test.dart' show info;

class _FixedStatus extends PlayUpdateStatus {
  _FixedStatus(PlayVersionState initial, {super.download, super.complete}) {
    state = initial;
    flexibleAllowed = true;
  }
  @override
  Future<void> refresh({required bool foreground}) async {}
}

void main() {
  testWidgets(
    'version row fits narrow large-text screen and shows explicit install action',
    (tester) async {
      tester.view.resetPhysicalSize();
      tester.view.physicalSize = const Size(320, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final status = PlayUpdateStatus(
        installer: () async => 'com.android.vending',
        check: () async => info(install: InstallStatus.downloaded),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(2)),
            child: Scaffold(
              body: SingleChildScrollView(
                child: PlayVersionRow(version: '2.7.0', status: status),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('설치하고 다시 시작'), findsOneWidget);
      expect(find.textContaining('이 휴대폰에 제공하는 버전'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'non Play install shows only the version number without blocking other actions',
    (tester) async {
      final status = PlayUpdateStatus(installer: () async => 'adb');
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PlayVersionRow(version: '2.7.0', status: status),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('버전 확인 불가'), findsNothing);
      expect(find.text('v2.7.0'), findsOneWidget);
      expect(status.state, PlayVersionState.unavailable);
      expect(find.text('업데이트'), findsNothing);
      expect(find.byType(AlertDialog), findsNothing);
    },
  );
  testWidgets('앞에 보이지 않는 상태면 설치 버튼이 눌리지 않게 비활성으로 보인다', (tester) async {
    final status = PlayUpdateStatus(
      installer: () async => 'com.android.vending',
      check: () async => info(install: InstallStatus.downloaded),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PlayVersionRow(version: '2.7.0', status: status),
        ),
      ),
    );
    await tester.pumpAndSettle();
    TextButton btn() => tester.widget<TextButton>(
      find.widgetWithText(TextButton, '설치하고 다시 시작'),
    );
    expect(btn().onPressed, isNotNull);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(btn().onPressed, isNull);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
  });
  for (final state in PlayVersionState.values) {
    testWidgets(
      '${state.name}: no explanation, status and update actions remain',
      (tester) async {
        final status = _FixedStatus(state);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: PlayVersionRow(version: '2.7.0', status: status),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('v2.7.0'), findsOneWidget);
        expect(find.textContaining('이 휴대폰에 제공하는 버전'), findsNothing);
        expect(find.text('버전 확인 불가'), findsNothing);
        if (state != PlayVersionState.unavailable) {
          expect(find.text(status.label), findsOneWidget);
        }
        expect(
          find.text('업데이트'),
          state == PlayVersionState.available ? findsOneWidget : findsNothing,
        );
        expect(
          find.text('설치하고 다시 시작'),
          state == PlayVersionState.downloaded ? findsOneWidget : findsNothing,
        );
      },
    );
  }

  testWidgets(
    'update and explicit install buttons preserve their actions and action errors',
    (tester) async {
      var downloads = 0, installs = 0;
      final status = _FixedStatus(
        PlayVersionState.available,
        download: () async {
          downloads++;
          return AppUpdateResult.success;
        },
        complete: () async {
          installs++;
          throw StateError('fixture');
        },
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PlayVersionRow(version: '2.7.0', status: status),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('업데이트'));
      await tester.pumpAndSettle();
      expect(downloads, 1);
      expect(installs, 0);
      expect(find.text('설치하고 다시 시작'), findsOneWidget);
      await tester.tap(find.text('설치하고 다시 시작'));
      await tester.pumpAndSettle();
      expect(installs, 1);
      expect(find.text('설치를 마치지 못했어요. 다시 시도해 주세요.'), findsOneWidget);
    },
  );
}
