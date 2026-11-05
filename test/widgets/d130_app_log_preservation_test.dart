import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/models/rating_batch_result.dart';
import 'package:safetyreport/services/db_optimize_state.dart';
import 'package:safetyreport/services/db_optimize.dart';
import 'package:safetyreport/services/maintenance_service.dart';
import 'package:safetyreport/services/server_connection_service.dart';
import 'package:safetyreport/services/server_error_message.dart';
import 'package:safetyreport/widgets/maintenance_status_bar.dart';

const _logs = [
  'SPP-2610-1234567 건너뜀(parse_failed: FormatException)',
  'SPP-2610-1234567 보류(일시 실패가 계속돼 다음 회차에 다시 시도해요: timeout)',
  'SPP-2610-1234567 일시 실패(connection reset by peer), …',
  'Wi-Fi 연결 확인 · CSV 내보내기 · EXIF 읽기',
  'opaque_log_code',
];

void main() {
  setUp(() {
    MaintenanceService.resetForTest();
    DbOptimizeState.resetForTest();
  });
  tearDown(() {
    MaintenanceService.resetForTest();
    DbOptimizeState.resetForTest();
  });

  for (final line in _logs) {
    test('local app log is byte-for-byte unchanged: $line', () {
      DbOptimizeState.update(state: 'running', stage: 'running', message: line);
      DbOptimizeState.appendLog(line);
      final job = MaintenanceService.localJobs().single;
      expect(utf8.encode(job.message), utf8.encode(line));
      expect(job.log.single.endsWith(' $line'), isTrue);
      final restored = MaintenanceJob.fromJson({
        'key': 'job',
        'label': 'CSV 작업',
        'state': 'error',
        'message': line,
        'log': [line],
        'done': 3,
        'total': 10,
      });
      expect(utf8.encode(restored.log.single), utf8.encode(line));
      expect(restored.message, line);
      expect(restored.label, 'CSV 작업');
      expect((restored.state, restored.done, restored.total), ('error', 3, 10));
      final item = RatingBatchItem.fromJson({
        'reportNumber': 'SPP-2610-1234567',
        'name': 'fixture',
        'status': 'failure',
        'message': line,
      });
      expect(RatingBatchItem.fromJson(item.toJson()).message, line);
      expect(item.reportNumber, 'SPP-2610-1234567');
    });
  }

  testWidgets('review examples remain visible in the actual app log sheet', (
    tester,
  ) async {
    DbOptimizeState.update(
      state: 'error',
      stage: 'error',
      message: 'CSV 확인 필요',
    );
    for (final line in _logs) {
      DbOptimizeState.appendLog(line);
    }
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: MaintenanceStatusBar())),
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('maintenance-status-bar')));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));
    for (final line in _logs) {
      final text = find.textContaining(line, skipOffstage: false);
      await tester.ensureVisible(text);
      expect(text, findsOneWidget);
    }
    expect(find.text('작업 상태를 확인하고 있어요.'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  for (final code in [
    'SERVER_UPGRADE_REQUIRED',
    'CLIENT_UPGRADE_REQUIRED',
    'CLIENT_PROTOCOL_UNSUPPORTED',
  ]) {
    test(
      '$code always asks for the app update, including legacy compatibility',
      () {
        expect(serverErrorMessage(code), '앱을 최신 버전으로 업데이트해 주세요.');
        expect(
          ServerConnectionService.upgradeMessage(jsonEncode({'code': code})),
          '앱을 최신 버전으로 업데이트해 주세요.',
        );
      },
    );
  }
  test('unrecognized compatibility info uses app update guidance', () {
    final result = ServerConnectionResult.incompatibleServer(
      normalizedUrl: 'https://fixture.test',
    );
    expect(result.message, '앱을 최신 버전으로 업데이트해 주세요.');
  });
  test('English-only official rejection still gets a Korean fallback', () {
    expect(
      officialLoginRejectionMessage('Account is locked.'),
      '아이디 또는 비밀번호를 확인해 주세요. 계속 로그인할 수 없으면 안전신문고에서 계정 상태를 확인해 주세요.',
    );
  });
  for (final note in ['opaque_log_code', 'connection reset by peer']) {
    test(
      'new diagnostic keeps codes and converts English sentences: $note',
      () async {
        final result = await DbOptimize.fetchEnvelope(
          'SPP-2610-1234567',
          attempts: 1,
          interval: Duration.zero,
          fetchFn: (_) async => (
            result: <String, dynamic>{},
            envelope: <String, dynamic>{'error': note},
          ),
        );
        expect(
          result.note,
          note == 'opaque_log_code' ? note : 'fetch_failed_retryable',
        );
        expect(result.outcome, 'retryable');
      },
    );
  }
  test('missing detail result gets an app diagnostic code', () async {
    final result = await DbOptimize.fetchEnvelope(
      'SPP-2610-1234567',
      attempts: 1,
      interval: Duration.zero,
      fetchFn: (_) async =>
          (result: <String, dynamic>{}, envelope: <String, dynamic>{}),
    );
    expect(result.note, 'missing_result');
    expect(result.outcome, 'retryable');
  });
  for (final (message, outcome) in [
    ('HTTP 401', 'auth'),
    ('HTTP 404', 'permanent'),
    ('HTTP 500', 'retryable'),
    ('connection reset by peer', 'retryable'),
  ]) {
    test(
      'exception note uses an app code while classification stays $outcome: $message',
      () async {
        final error = Exception(message);
        final result = await DbOptimize.fetchEnvelope(
          'SPP-2610-1234567',
          attempts: 1,
          interval: Duration.zero,
          fetchFn: (_) async => throw error,
        );
        expect(result.note, 'fetch_failed_$outcome');
        expect(result.outcome, DbOptimize.classifyFetchError(error));
        expect(result.outcome, outcome);
      },
    );
  }
}
