import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:provider/provider.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/statistics_screen.dart';
import 'package:safetyreport/services/server_contract.dart';
import 'package:safetyreport/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/pump_until.dart';
import '../support/selfhost_client_fixture.dart';

class _Client extends ReportProvider {
  @override
  AppMode get appMode => AppMode.server;
  @override
  String get baseUrl => 'https://fixture.test';
  @override
  String get apiKey => 'synthetic';
  @override
  Future<({List<Report> reports, int total})> readServerPage(
    String category, {
    int offset = 0,
    int limit = 200,
    bool Function()? isCancelled,
  }) async => (reports: <Report>[], total: 0);
}

// 2026-10-26 사용자 보고: 통계에서 아래로 내렸다 올라오면 월별 처리 추이 그래프가 사라졌다.
// 그래프의 가로 스크롤에 자기 저장 키가 없어 바깥 목록('stats-list')의 세로 위치를 가로 위치로 가져와
// 옛날 달로 밀렸다. 다시 만들어져도 처음 위치(가장 최근 달, reverse 의 0)를 그대로 보여야 한다.
void main() {
  testWidgets('통계 목록을 내렸다 올려도 월별 추이 가로 위치가 바깥 목록 위치를 가져오지 않는다', (
    tester,
  ) async {
    resetSelfhostFixture();
    SharedPreferences.setMockInitialValues({});
    final provider = _Client();
    addTearDown(provider.dispose);
    tester.view.physicalSize = const Size(392, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final months = [
      for (var y = 2023; y <= 2025; y++)
        for (var m = 1; m <= 12; m++)
          {'month': '$y-${m.toString().padLeft(2, '0')}', 'count': 10 + m},
    ];
    final category = <String, dynamic>{
      'by_agency': [
        for (var i = 0; i < 40; i++)
          {'agency': '합성 기관 $i', 'agency_key': 'src:-:합성 기관 $i', 'total': 40 - i},
      ],
      'by_person': [],
      'available_laws': [],
    };
    await http.runWithClient(
      () async {
        await tester.pumpWidget(
          ChangeNotifierProvider<ReportProvider>.value(
            value: provider,
            child: MaterialApp(
              theme: AppTheme.light(),
              home: const StatisticsScreen(),
            ),
          ),
        );
        final trend = find.byWidgetPredicate((w) => w is SingleChildScrollView && w.scrollDirection == Axis.horizontal);
        await pumpUntil(
          tester,
          () => trend.evaluate().isNotEmpty,
          reason: 'monthly trend chart rendered',
        );
        expect(trend, findsOneWidget);
        ScrollPosition trendPosition() => tester
            .state<ScrollableState>(
              find.descendant(of: trend, matching: find.byType(Scrollable)),
            )
            .position;
        expect(trendPosition().maxScrollExtent, greaterThan(0));
        expect(trendPosition().pixels, 0);

        final list = find
            .descendant(
              of: find.byKey(const PageStorageKey('stats-list')),
              matching: find.byType(Scrollable),
            )
            .first;
        await tester.fling(list, const Offset(0, -2500), 3000);
        await tester.pumpAndSettle();
        expect(trend, findsNothing); // 머리 항목이 지워졌다가 다시 만들어지는 경로를 탄다.
        final outerOffset = tester.state<ScrollableState>(list).position.pixels;
        expect(outerOffset, greaterThan(0));

        await tester.fling(list, const Offset(0, 5000), 3000);
        await tester.pumpAndSettle();
        expect(trend, findsOneWidget);
        expect(trendPosition().pixels, 0);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 5));
      },
      () => selfhostMockClient((request) async {
        if (request.url.path == ServerContract.statsPath) {
          return http.Response(
            jsonEncode({
              'data': {
                for (final cat in ['all', 'traffic', 'parking', 'safety', 'living', 'other'])
                  cat: category,
              },
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        if (request.url.path == ServerContract.statsOverviewPath) {
          return http.Response(
            jsonEncode({
              'data': {
                'all': {'total': 500, 'monthly_answered': months},
                'traffic': {'total': 100},
              },
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        return http.Response('{}', 404);
      }),
    );
  });
}
