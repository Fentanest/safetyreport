import '../support/pump_until.dart';
// 2026-10-26 사용자 보고: 동기화가 끝난 뒤 신고관리 > 중복 신고 탭이 당겨서 새로고침하기 전까지 옛 자료를 보였다.
// 패널이 처음 한 번만 읽고 자료 변경 신호(dataRevision)를 보지 않았다. 변경 신호가 오면 보이는 패널은 바로,
// 숨은 패널(TickerMode 꺼짐)은 다시 보일 때 한 번 다시 읽어야 한다.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/duplicate_management_screen.dart';
import 'package:safetyreport/services/duplicate_projection_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _StandaloneProvider extends ReportProvider {
  @override
  AppMode get appMode => AppMode.standalone;
}

Report _report(String id, String number, String car) => Report(
  id: id,
  reportNumber: number,
  name: '신호위반',
  date: '2026-09-01',
  responseDate: '2026-09-10',
  agency: '기관',
  manager: '담당',
  status: '수용',
  result: '수용',
  fineInfo: '',
  penaltyPoints: '',
  carNumber: car,
  law: '',
  location: '서울 강서구 1',
  occurrenceDate: '2026-09-01',
  occurrenceTime: '08:00',
  reportContent: '본문',
  processContent: '처리',
);

Future<void> _addGroup(String a, String b, String car, String body) async {
  for (final n in [a, b]) {
    await LocalDbService.upsertReport(
      _report('id-$n', n, car),
      'traffic',
      '자동차·교통위반-신호위반',
      rawContent: body,
    );
  }
  await DuplicateProjectionService.refreshDuplicateGroups(
    await LocalDbService.db,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = Directory.systemTemp.createTempSync('sr_dup_refresh_');
    await databaseFactory.setDatabasesPath(dir.path);
  });
  tearDownAll(() async {
    await LocalDbService.closeDb();
    dir.deleteSync(recursive: true);
  });

  Future<void> settle(WidgetTester tester, bool Function() done) async {
    await pumpUntil(
      tester,
      () => done(),
      reason: 'duplicate refresh completed',
    );
  }

  Finder groups() => find.textContaining('대표 신고번호');

  for (final hidden in [false, true]) {
    testWidgets('자료 변경 신호로 다시 읽는다(숨은 패널: $hidden)', (tester) async {
      SharedPreferences.setMockInitialValues({});
      await tester.runAsync(() async {
        await LocalDbService.closeDb();
        await deleteDatabase(await LocalDbService.getDbPath());
        await _addGroup('SPP-1', 'SPP-2', '12가3456', '첫 번째 중복 본문입니다');
      });
      final provider = _StandaloneProvider();
      addTearDown(provider.dispose);
      await tester.binding.setSurfaceSize(const Size(420, 1400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final visible = ValueNotifier(true);
      await tester.pumpWidget(
        ChangeNotifierProvider<ReportProvider>.value(
          value: provider,
          child: MaterialApp(
            home: Scaffold(
              body: ValueListenableBuilder<bool>(
                valueListenable: visible,
                builder: (_, on, child) =>
                    TickerMode(enabled: on, child: child!),
                child: const DuplicateManagementPanel(),
              ),
            ),
          ),
        ),
      );
      await settle(tester, () => groups().evaluate().length == 1);
      expect(groups(), findsOneWidget);

      // 동기화가 새 중복군을 만들었다.
      await tester.runAsync(
        () => _addGroup('SPP-3', 'SPP-4', '34나5678', '두 번째 중복 본문입니다'),
      );
      if (hidden) {
        visible.value = false;
        await tester.pump();
      }
      provider.markDataChanged();
      await tester.pump();
      if (hidden) {
        // Observe the original full window: a hidden panel must not reload.
        for (var i = 0; i < 50; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 100)),
          );
          await tester.pump();
        }
      } else {
        await settle(tester, () => groups().evaluate().length == 2);
      }

      if (hidden) {
        // 숨은 동안은 읽지 않는다.
        expect(groups(), findsOneWidget);
        visible.value = true;
        await tester.pump();
        await settle(tester, () => groups().evaluate().length == 2);
      }
      expect(groups(), findsNWidgets(2));
      // 조용히 다시 읽어 기존 목록이 로딩 표시로 바뀌지 않는다.
      expect(find.byType(CircularProgressIndicator), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });
  }
}
