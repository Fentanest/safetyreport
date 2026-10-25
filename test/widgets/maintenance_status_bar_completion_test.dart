import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/db_optimize_state.dart';
import 'package:safetyreport/services/maintenance_service.dart';
import 'package:safetyreport/widgets/maintenance_status_bar.dart';

const _bar = Key('maintenance-status-bar');
const _first = '2026-10-25T12:00:00.000001Z';
const _next = '2026-10-25T12:00:00.000002Z';

MaintenanceJob _job(
  String key,
  String finishedAt, {
  String state = 'completed',
}) => MaintenanceJob(
  key: key,
  label: key == 'db_optimize' ? 'DB 최적화' : '사진 촬영 시각',
  state: state,
  total: 1,
  done: 1,
  message: '변경 0건',
  finishedAt: finishedAt,
  log: const ['시험 작업 로그'],
);

Map<String, dynamic> _server(List<MaintenanceJob> jobs) => {
  'jobs': [
    for (final job in jobs)
      {
        'key': job.key,
        'label': job.label,
        'state': job.state,
        'total': job.total,
        'done': job.done,
        'message': job.message,
        'log': job.log,
        'finished_at': job.finishedAt,
      },
  ],
};

Widget _host(Widget bar) =>
    MaterialApp(home: Scaffold(bottomNavigationBar: bar));

Future<void> _resume(WidgetTester tester) async {
  for (final state in const [
    AppLifecycleState.inactive,
    AppLifecycleState.hidden,
    AppLifecycleState.paused,
  ]) {
    tester.binding.handleAppLifecycleStateChanged(state);
  }
  await tester.pump();
  for (final state in const [
    AppLifecycleState.hidden,
    AppLifecycleState.inactive,
    AppLifecycleState.resumed,
  ]) {
    tester.binding.handleAppLifecycleStateChanged(state);
  }
  await tester.pump();
}

void main() {
  setUp(() {
    DbOptimizeState.resetForTest();
    MaintenanceService.resetForTest();
  });
  tearDown(() {
    DbOptimizeState.resetForTest();
    MaintenanceService.resetForTest();
  });

  for (final source in ['local', 'server']) {
    for (final key in ['db_optimize', 'photo_capture_time']) {
      testWidgets('$source $key: 완료는 6초 한 번, 다음 finished_at만 다시 표시', (
        tester,
      ) async {
        var current = _job(key, '', state: 'running');
        void publish() {
          if (source == 'server') return;
          if (key == 'db_optimize') {
            DbOptimizeState.update(
              state: current.state,
              total: current.total,
              done: current.done,
              message: current.message,
              finishedAt: current.finishedAt,
            );
          } else {
            MaintenanceService.photoJob.value = current;
          }
        }

        publish();
        await tester.pumpWidget(
          _host(
            MaintenanceStatusBar(
              fetchServerStatus: source == 'server'
                  ? () async => _server([current])
                  : null,
            ),
          ),
        );
        await tester.pump();
        expect(find.byKey(_bar), findsOneWidget);
        current = _job(key, _first);
        publish();
        await _resume(tester);
        expect(find.textContaining('완료'), findsOneWidget);
        await tester.pump(const Duration(seconds: 5));
        expect(find.byKey(_bar), findsOneWidget);
        await tester.pump(const Duration(seconds: 1));
        expect(find.byKey(_bar), findsNothing);
        for (var i = 0; i < 3; i++) {
          await tester.pump(const Duration(seconds: 30));
          expect(find.byKey(_bar), findsNothing);
        }
        await _resume(tester);
        expect(find.byKey(_bar), findsNothing);
        // 진행 상태를 놓치고 메시지/건수가 같아도 다른 완료 시각이면 새 회차다.
        current = _job(key, _next);
        publish();
        await _resume(tester);
        expect(find.textContaining('완료'), findsOneWidget);
        await tester.pump(const Duration(seconds: 6));
        expect(find.byKey(_bar), findsNothing);
        await tester.pumpWidget(const SizedBox());
      });
    }
  }

  testWidgets('표시 중 같은 문구의 새 회차는 새 6초를 갖고 로그 갱신은 연장하지 않는다', (tester) async {
    DbOptimizeState.update(state: 'completed', finishedAt: _first);
    await tester.pumpWidget(_host(const MaintenanceStatusBar()));
    await tester.pump(const Duration(seconds: 5));
    DbOptimizeState.update(finishedAt: _next);
    await tester.pump();
    await tester.pump(const Duration(seconds: 5));
    expect(find.byKey(_bar), findsOneWidget);
    DbOptimizeState.appendLog('완료 후 로그');
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byKey(_bar), findsNothing);
    DbOptimizeState.appendLog('늦은 로그');
    await tester.pump();
    expect(find.byKey(_bar), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('완료 시각이 같아도 작업 종류별로 한 번씩 표시한다', (tester) async {
    var jobs = [_job('db_optimize', _first)];
    await tester.pumpWidget(
      _host(MaintenanceStatusBar(fetchServerStatus: () async => _server(jobs))),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 6));
    jobs = [...jobs, _job('photo_capture_time', _first)];
    await _resume(tester);
    expect(find.textContaining('DB 최적화 완료'), findsNothing);
    expect(find.textContaining('사진 촬영 시각 완료'), findsOneWidget);
    await tester.pump(const Duration(seconds: 6));
    await _resume(tester);
    expect(find.byKey(_bar), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  for (final state in ['error', 'partial']) {
    testWidgets('다른 작업 완료는 사라져도 $state 표시와 로그는 유지한다', (tester) async {
      var jobs = [
        _job('db_optimize', '', state: state),
        _job('photo_capture_time', _first),
      ];
      await tester.pumpWidget(
        _host(
          MaintenanceStatusBar(fetchServerStatus: () async => _server(jobs)),
        ),
      );
      await tester.pump();
      expect(find.textContaining('사진 촬영 시각 완료'), findsOneWidget);
      await tester.pump(const Duration(seconds: 6));
      expect(find.textContaining('사진 촬영 시각 완료'), findsNothing);
      expect(find.textContaining('DB 최적화'), findsOneWidget);
      await tester.pump(const Duration(seconds: 30));
      await _resume(tester);
      expect(find.textContaining('DB 최적화'), findsOneWidget);
      expect(find.textContaining('사진 촬영 시각 완료'), findsNothing);
      await tester.tap(find.byKey(_bar));
      await tester.pumpAndSettle();
      expect(find.text('시험 작업 로그'), findsOneWidget);
      Navigator.of(
        tester.element(find.byKey(const Key('maintenance-log-sheet'))),
      ).pop();
      await tester.pumpAndSettle();
      jobs = [_job('db_optimize', '', state: 'running')];
      await _resume(tester);
      expect(find.byType(BusyRing), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('보류 중단으로 표시를 정리한 뒤에도 이전 완료를 다시 띄우지 않는다', (tester) async {
    final completed = _job('photo_capture_time', _first);
    var jobs = [_job('db_optimize', '', state: 'partial'), completed];
    await tester.pumpWidget(
      _host(MaintenanceStatusBar(fetchServerStatus: () async => _server(jobs))),
    );
    await tester.pump();
    expect(find.byKey(_bar), findsOneWidget);
    jobs = [];
    await _resume(tester);
    expect(find.byKey(_bar), findsNothing);
    jobs = [completed];
    await _resume(tester);
    expect(find.byKey(_bar), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('finished_at 없는 구서버도 반복을 막고 새 running 뒤 완료를 허용한다', (
    tester,
  ) async {
    var job = _job('photo_capture_time', '');
    await tester.pumpWidget(
      _host(
        MaintenanceStatusBar(fetchServerStatus: () async => _server([job])),
      ),
    );
    await tester.pump();
    expect(find.textContaining('완료'), findsOneWidget);
    await tester.pump(const Duration(seconds: 6));
    await _resume(tester);
    expect(find.byKey(_bar), findsNothing);
    job = _job('photo_capture_time', '', state: 'running');
    await _resume(tester);
    job = _job('photo_capture_time', '');
    await _resume(tester);
    expect(find.textContaining('완료'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
