import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/statistics_screen.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/theme/app_theme.dart';
import 'package:safetyreport/widgets/local_paged_report_list.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<void> _waitFor(WidgetTester tester, Finder finder) async {
  for (var i = 0; i < 300 && finder.evaluate().isEmpty; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 20));
  }
  expect(finder, findsWidgets);
}

Future<void> _waitIdle(WidgetTester tester) async {
  for (var i = 0; i < 300; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 20));
    if (find.byType(CircularProgressIndicator).evaluate().isEmpty &&
        find.byType(LinearProgressIndicator).evaluate().isEmpty) {
      return;
    }
  }
  fail('조회가 끝나지 않았습니다');
}

void main() {
  // 통계의 정적 작업 대기열 때문에 한 파일 안에서 한 위젯 시험으로 진행한다.
  testWidgets('기관·담당자 처리 결과 칸의 숫자 = 실제 목록 건수 (전체·분류·0건·다음 페이지)', (
    tester,
  ) async {
    await http.runWithClient(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      final dir = Directory.systemTemp.createTempSync('sr-stats-disposition-');
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.appMode: 'standalone',
        AppPrefsKeys.standaloneUsername: 'fixture',
        AppPrefsKeys.standalonePhoneNumber: 'fixture',
      });
      final provider = ReportProvider();
      addTearDown(() async {
        // 실패 때도 열려 있는 목록과 다음 페이지 미리 읽기를 먼저 취소한다.
        await tester.pumpWidget(const SizedBox());
        provider.dispose();
        var closed = false;
        final closing = LocalDbService.closeDb().then((_) => closed = true);
        // 조회가 가짜 시간 영역에서 예약됐을 수 있어 종료 중에도 두 시간 영역을 진행한다.
        for (var i = 0; i < 300 && !closed; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        expect(closed, isTrue, reason: '시험 DB가 닫혀야 한다');
        await closing;
        dir.deleteSync(recursive: true);
      });
      final year = DateTime.now().year.toString();
      await tester.runAsync(() async {
        await databaseFactory.setDatabasesPath(dir.path);
        var index = 0;
        Future<void> add(
          String category,
          String status,
          String fine, {
          String agency = '시험경찰서',
          String manager = '김담당',
          String law = '시험법규',
          String? answerYear,
        }) => LocalDbService.upsertReport(
          Report.fromJson({
            'ID': 'synthetic-${index++}',
            '신고번호': 'SYN-$index',
            '신고명': '시험 신고 $index',
            '신고일': '$year-01-01',
            '답변일': '${answerYear ?? year}-02-01',
            '처리기관': agency,
            '담당자': manager,
            '위반법규': law,
            '처리상태': status,
            '범칙금_과태료': fine,
          }),
          category,
          '',
        );
        // 한 기관의 결과가 페이지 크기를 넘으며, 혼합 결과는 각 칸에 중복 집계된다.
        for (var i = 0; i < 201; i++) {
          await add('traffic', '수용', '과태료 40,000원');
        }
        await add('traffic', '수용', '경고');
        await add('traffic', '수용', '범칙금 30,000원');
        await add('traffic', '기타', '과태료·경고');
        await add('traffic', '불수용', '');
        await add('traffic', '수용', '\u3000미확인\uFEFF');
        await add('traffic', '답변완료', '');
        await add('parking', '일부수용', '');
        await add('safety', '수용', '');
        // 다른 기관·담당자·연도·법규와 미완료 신고가 섞여도 공통 조건을 보존한다.
        await add('traffic', '수용', '과태료', agency: '다른경찰서');
        await add('traffic', '수용', '과태료', manager: '다른담당');
        await add('traffic', '수용', '과태료', answerYear: '${int.parse(year) - 1}');
        await add('traffic', '수용', '과태료', law: '다른법규');
        await add('traffic', '처리중', '과태료');
        await provider.init();
      });
      tester.view.physicalSize = const Size(420, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: provider,
          child: MaterialApp(
            theme: AppTheme.build(Brightness.light),
            home: const StatisticsScreen(),
          ),
        ),
      );
      await _waitFor(tester, find.text('상세 통계'));
      await _waitIdle(tester);
      await tester.tap(find.text(year).hitTestable());
      await tester.pump();
      await _waitFor(tester, find.text('상세 통계'));
      await _waitIdle(tester);
      await tester.tap(find.byIcon(Icons.gavel).hitTestable().first);
      await tester.pump(const Duration(milliseconds: 400));
      await _waitFor(tester, find.text('시험법규').hitTestable());
      await tester.tap(find.text('시험법규').hitTestable());
      await tester.pump();
      await _waitFor(tester, find.text('상세 통계'));
      await _waitIdle(tester);

      final statsScroll = find
          .descendant(
            of: find.byKey(const PageStorageKey('stats-list')),
            matching: find.byType(Scrollable),
          )
          .first;
      Future<void> toTop() async {
        tester.state<ScrollableState>(statsScroll).position.jumpTo(0);
        await tester.pump();
      }

      for (final scope in [
        ('all', false),
        ('traffic', false),
        ('parking', false),
        ('safety', false),
        ('all', true),
      ]) {
        await toTop();
        await tester.tap(find.byKey(ValueKey('stats-category-${scope.$1}')));
        await tester.pump();
        await tester.ensureVisible(find.text(scope.$2 ? '담당자별' : '기관별'));
        await tester.pump();
        await tester.tap(find.text(scope.$2 ? '담당자별' : '기관별').hitTestable());
        await tester.pump();
        final name = find.text(scope.$2 ? '김담당' : '시험경찰서');
        for (var i = 0; i < 40 && name.hitTestable().evaluate().isEmpty; i++) {
          await tester.drag(statsScroll, const Offset(0, -250));
          await tester.pump();
        }
        await _waitFor(tester, name);
        final card = find
            .ancestor(of: name.first, matching: find.byType(Card))
            .first;
        final badges = find.descendant(
          of: card,
          matching: find.byWidgetPredicate(
            (w) => w.runtimeType.toString() == '_StatBadge',
          ),
        );
        final badgeCount = badges.evaluate().length;
        expect(badgeCount, 6);
        for (var i = 0; i < badgeCount; i++) {
          final badge = badges.at(i);
          final texts = tester
              .widgetList<Text>(
                find.descendant(of: badge, matching: find.byType(Text)),
              )
              .toList();
          final count = int.parse(texts.first.data!);
          final label = texts.last.data!.replaceFirst(RegExp(r' [\d.]+%$'), '');
          final expected = switch (scope) {
            ('all', false) => [203, 3, 2, 2, 1, 1],
            ('traffic', false) => [203, 3, 2, 1, 0, 1],
            ('parking', false) => [0, 0, 0, 1, 0, 0],
            ('safety', false) => [0, 0, 0, 0, 1, 0],
            ('all', true) => [202, 3, 2, 2, 1, 1],
            _ => throw StateError('Unknown fixture scope'),
          };
          expect(count, expected[i], reason: '$scope / $label 통계 칸');
          await tester.ensureVisible(badge);
          await tester.pump();
          await tester.tap(badge);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          final body = find.textContaining(RegExp(r'^전체 [\d,]+건 · '));
          await _waitFor(tester, body);
          await _waitIdle(tester);
          final shown = tester.widget<Text>(body.first).data!;
          final total = int.parse(
            RegExp(
              r'^전체 ([\d,]+)건',
            ).firstMatch(shown)!.group(1)!.replaceAll(',', ''),
          );
          final list = tester.widget<LocalPagedReportList>(
            find.byType(LocalPagedReportList).first,
          );
          expect(
            list.predicate,
            isNull,
            reason: 'COUNT/LIMIT 전에 결과 조건을 적용해야 한다',
          );
          expect(list.filter.agency, '시험경찰서');
          expect(list.filter.managerExact, scope.$2);
          expect(list.filter.responseDateStart, '$year-01-01');
          expect(list.filter.law, '시험법규');
          expect(provider.filter, const ReportFilter());
          if (count > 200) {
            await tester.tap(find.byTooltip('다음 페이지'));
            await tester.pump();
            await _waitFor(tester, find.textContaining('2 / 2 페이지'));
            await _waitIdle(tester);
          }
          Navigator.of(
            tester.element(find.byType(LocalPagedReportList).first),
          ).pop();
          for (
            var j = 0;
            j < 20 && find.byType(LocalPagedReportList).evaluate().isNotEmpty;
            j++
          ) {
            await tester.pump(const Duration(milliseconds: 100));
          }
          expect(find.byType(LocalPagedReportList), findsNothing);
          expect(total, count, reason: '$scope / $label');
        }
      }
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 5));
    }, () => MockClient((_) async => http.Response('{"result": []}', 200)));
  });
}
