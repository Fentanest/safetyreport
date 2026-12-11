import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/filtered_list_screen.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/utils/current_day.dart';
import 'package:safetyreport/widgets/report_list_card.dart';

import '../support/pump_until.dart';
import '../support/ui_harness.dart';

Report _supplementReport({String requested = '2026-10-01'}) => Report.fromJson({
  'ID': 'supplement-fixture',
  '신고번호': 'SPP-SUPPLEMENT-1',
  '신고명': '보완요청 경과일 확인용 합성 신고',
  '신고일': '2026-09-20',
  '처리상태': '보완요청',
  '차량번호': '123가4567',
  '보완횟수': 1,
  '보완_요청자': '담당자',
  '보완_요청일시': requested,
});

Widget _card(Report report, CurrentDay currentDay) => ReportListCard(
  report: report,
  selectionMode: false,
  isSelected: false,
  onTap: () {},
  onLongPress: () {},
  currentDay: currentDay,
  metaItems: const [],
);

class _StandaloneProvider extends ReportProvider {
  @override
  AppMode get appMode => AppMode.standalone;

  @override
  bool get useRepresentativeRecords => false;
}

const _rows = <Map<String, Object?>>[
  {
    'ID': 'a',
    '신고번호': 'A-1',
    '신고명': '가장 오래된 보완요청',
    '처리상태': '보완요청',
    'category': 'traffic',
    '신고일': '2026-09-01',
    '차량번호': '11가1111',
    '보완횟수': 1,
    '보완_요청일시': '2026-10-01 09:00:00',
  },
  {
    'ID': 'b',
    '신고번호': 'B-2',
    '신고명': '가장 최근 보완요청',
    '처리상태': '보완요청',
    'category': 'traffic',
    '신고일': '2026-09-05',
    '차량번호': '22나2222',
    '보완횟수': 1,
    '보완_요청일시': '2026-10-05 09:00:00',
  },
  {
    'ID': 'c',
    '신고번호': 'C-3',
    '신고명': '보완요청 일시가 없는 신고',
    '처리상태': '보완요청',
    'category': 'traffic',
    '신고일': '2026-09-03',
    '차량번호': '33다3333',
    '보완횟수': 1,
    '보완_요청일시': '',
  },
  {
    'ID': 'd',
    '신고번호': 'D-4',
    '신고명': '중간 보완요청',
    '처리상태': '보완요청',
    'category': 'traffic',
    '신고일': '2026-09-04',
    '차량번호': '44라4444',
    '보완횟수': 1,
    '보완_요청일시': '2026-10-03',
  },
];

Widget _screenApp(ReportProvider provider) =>
    ChangeNotifierProvider<ReportProvider>.value(
      value: provider,
      child: const MaterialApp(
        home: FilteredListScreen(
          title: '보완 요청',
          metric: '보완 요청',
          category: 'all',
        ),
      ),
    );

double _top(WidgetTester tester, String text) =>
    tester.getRect(find.text(text)).top;

void main() {
  testWidgets('보완횟수 아래에 보완요청 경과일이 보이고 자정에 갱신된다', (tester) async {
    var now = DateTime(2026, 10, 23, 23, 59, 58);
    final day = CurrentDay(now: () => now);
    addTearDown(day.dispose);

    final errors = await pumpThemed(
      tester,
      _card(_supplementReport(), day),
      brightness: Brightness.dark,
    );
    expect(errors, isEmpty, reason: describeErrors(errors));

    final badge = find.text('보완횟수:1회');
    final elapsed = find.text('보완요청 온 지 23일째');
    expect(badge, findsOneWidget);
    expect(elapsed, findsOneWidget);
    expect(
      tester.getRect(elapsed).top,
      greaterThan(tester.getRect(badge).bottom),
      reason: '경과일은 보완횟수 배지 바로 아래에 보인다',
    );

    now = DateTime(2026, 10, 24);
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('보완요청 온 지 24일째'), findsOneWidget);
    expect(find.text('보완요청 온 지 23일째'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('보완요청 경과일은 360dp·2배 글꼴에서도 넘치지 않는다', (tester) async {
    final now = DateTime(2026, 10, 23, 12);
    final day = CurrentDay(now: () => now);
    addTearDown(day.dispose);

    for (final brightness in Brightness.values) {
      final errors = await pumpThemed(
        tester,
        _card(_supplementReport(requested: '2026-01-01'), day),
        brightness: brightness,
        textScale: 2.0,
      );
      expect(errors, isEmpty, reason: describeErrors(errors));
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });

  group('보완요청 목록 정렬', () {
    late Directory dir;
    late _StandaloneProvider provider;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      dir = Directory.systemTemp.createTempSync('sr_supplement_sort_');
      await databaseFactory.setDatabasesPath(dir.path);
      for (final row in _rows) {
        await (await LocalDbService.db).insert('reports', row);
      }
      provider = _StandaloneProvider();
    });

    tearDown(() async {
      await LocalDbService.closeDb();
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });

    Future<void> pumpScreen(WidgetTester tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      addTearDown(provider.dispose);
      await tester.pumpWidget(_screenApp(provider));
    }

    Future<void> waitDefaultOrder(WidgetTester tester) => pumpUntil(
      tester,
      () =>
          find.text('A-1').evaluate().isNotEmpty &&
          find.text('D-4').evaluate().isNotEmpty,
      reason: '보완요청 카드 로드',
    );

    Future<void> waitOldestOrder(WidgetTester tester) => pumpUntil(
      tester,
      () =>
          find.text('A-1').evaluate().isNotEmpty &&
          _top(tester, 'A-1') < _top(tester, 'D-4') &&
          _top(tester, 'D-4') < _top(tester, 'B-2') &&
          _top(tester, 'B-2') < _top(tester, 'C-3'),
      reason: '오래된 요청부터 정렬',
    );

    testWidgets('기본은 신고번호 내림차순이고 오래된 요청부터를 고르면 일시 없는 신고가 뒤로 간다', (
      tester,
    ) async {
      await pumpScreen(tester);
      await waitDefaultOrder(tester);

      expect(_top(tester, 'D-4'), lessThan(_top(tester, 'C-3')));
      expect(_top(tester, 'C-3'), lessThan(_top(tester, 'B-2')));
      expect(_top(tester, 'B-2'), lessThan(_top(tester, 'A-1')));

      await tester.tap(find.byKey(const Key('reportSortButton')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('오래된 요청부터'));
      await tester.pump();
      await tester.tap(find.text('적용'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      await waitOldestOrder(tester);
      expect(find.text('오래된 요청부터'), findsOneWidget);

      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getString('report_sort:supplement'),
        'supplementRequestedAt:asc',
      );

      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('화면을 다시 열어도 저장한 오래된 요청부터 정렬이 복원된다', (tester) async {
      SharedPreferences.setMockInitialValues({
        'report_sort:supplement': 'supplementRequestedAt:asc',
      });

      await pumpScreen(tester);
      await waitOldestOrder(tester);

      expect(find.text('오래된 요청부터'), findsOneWidget);
      expect(_top(tester, 'A-1'), lessThan(_top(tester, 'D-4')));
      expect(_top(tester, 'B-2'), lessThan(_top(tester, 'C-3')));

      await tester.pumpWidget(const SizedBox.shrink());
    });
  });
}
