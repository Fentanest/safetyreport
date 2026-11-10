// 시작·계정 확인 대기 화면이 오래 걸릴 때 무엇을 기다리는지 쉬운 말로 알리는지 확인한다.
// S20 probe 검사(2026-11-10): 세 대기 모두 끝나기는 하지만, 늦어질 때 안내가 없었다.
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/main.dart' show StartupLoadingScreen;
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/official_account_start_screen.dart';
import 'package:safetyreport/services/server_connection_service.dart';

import '../support/selfhost_client_fixture.dart';

const _checkStatus = '계정 확인이 늦어지고 있어요…';
const _checkDetail = '인터넷 연결을 확인해 주세요. 확인이 끝나면 자동으로 넘어가요. 저장된 신고 내용은 그대로예요.';
const _dbStatus = 'DB 준비가 늦어지고 있어요…';
const _dataSlow = '저장된 신고 자료를 확인하고 있어요.\n백업이나 복원이 끝나면 자동으로 넘어가요. 자료는 그대로예요.';

void _noRestartAdvice() {
  expect(find.textContaining('종료'), findsNothing, reason: '재시작 안내 금지');
  expect(find.textContaining('다시 시작'), findsNothing, reason: '재시작 안내 금지');
  expect(find.textContaining('PC'), findsNothing, reason: 'PC 버전 언급 금지');
}

void main() {
  final lines = <String>[];
  setUp(() {
    lines.clear();
    RuntimeDiagnostics.sink = lines.add;
  });
  tearDown(() {
    RuntimeDiagnostics.sink = null;
    ReportProvider.startupDatabasePending.value = false;
    OfficialAccountStartScreen.readMetaOverride = null;
    OfficialAccountStartScreen.writeMetaOverride = null;
  });

  group('첫 계정 확인 대기 스플래시', () {
    testWidgets('30초가 넘으면 계정 확인을 기다린다고 알리고 원인을 기록한다', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(home: StartupLoadingScreen(accountCheck: true)),
      );
      await tester.pump(const Duration(seconds: 29));
      expect(find.text(_checkStatus), findsNothing);
      await tester.pump(const Duration(seconds: 2));
      expect(find.text(_checkStatus), findsOneWidget);
      expect(find.text(_checkDetail), findsOneWidget);
      expect(
        find.text(_dbStatus),
        findsNothing,
        reason: '계정 확인 대기를 DB 탓으로 보이지 않는다',
      );
      _noRestartAdvice();
      final logged = lines.where((l) => l.contains('"check_delayed"')).toList();
      expect(logged, hasLength(1));
      expect(logged.single, contains('"waiting":"account_check"'));
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('DB 대기에서 계정 확인 대기로 넘어간 때부터 30초를 센다', (tester) async {
      await tester.pumpWidget(const MaterialApp(home: StartupLoadingScreen()));
      await tester.pump(const Duration(seconds: 25));
      // main 의 _buildHome 과 같이 같은 자리에서 위젯만 바뀐다(State 재사용).
      await tester.pumpWidget(
        const MaterialApp(home: StartupLoadingScreen(accountCheck: true)),
      );
      await tester.pump(const Duration(seconds: 29));
      expect(find.text(_checkStatus), findsNothing);
      await tester.pump(const Duration(seconds: 2));
      expect(find.text(_checkStatus), findsOneWidget);
      // 다시 DB 대기로 돌아가면(모드·자료 변경) 계정 확인 안내를 내린다.
      await tester.pumpWidget(const MaterialApp(home: StartupLoadingScreen()));
      await tester.pump();
      expect(find.text(_checkStatus), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('DB 열기가 늦어지는 중이면 DB 안내만 보인다', (tester) async {
      ReportProvider.startupDatabasePending.value = true;
      await tester.pumpWidget(
        const MaterialApp(home: StartupLoadingScreen(accountCheck: true)),
      );
      await tester.pump(const Duration(seconds: 31));
      expect(find.text(_dbStatus), findsOneWidget);
      expect(find.text(_checkStatus), findsNothing);
      expect(find.text(_checkDetail), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('기본 스플래시는 계정 확인 안내를 띄우지 않는다', (tester) async {
      await tester.pumpWidget(const MaterialApp(home: StartupLoadingScreen()));
      await tester.pump(const Duration(minutes: 2));
      expect(find.text(_checkStatus), findsNothing);
      expect(lines.where((l) => l.contains('"check_delayed"')), isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  group('새 계정 시작 화면', () {
    Widget app() => const MaterialApp(
      home: OfficialAccountStartScreen(child: Text('본 화면')),
    );

    testWidgets('표시 읽기가 늦어지면 30초 뒤 무엇을 기다리는지 알린다', (tester) async {
      final read = Completer<String?>();
      OfficialAccountStartScreen.readMetaOverride = (_) => read.future;
      await tester.pumpWidget(app());
      await tester.pump(const Duration(seconds: 29));
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(find.text(_dataSlow), findsNothing);
      await tester.pump(const Duration(seconds: 2));
      expect(find.text(_dataSlow), findsOneWidget);
      _noRestartAdvice();
      expect(
        lines.where((l) => l.contains('"waiting":"account_data"')),
        hasLength(1),
      );
      read.complete(null);
      await tester.pump();
      expect(find.text('본 화면'), findsOneWidget);
    });

    testWidgets('바로 끝난 읽기는 늦음 안내·기록을 남기지 않는다', (tester) async {
      OfficialAccountStartScreen.readMetaOverride = (_) async => 'false';
      await tester.pumpWidget(app());
      await tester.pump();
      expect(find.text('본 화면'), findsOneWidget);
      await tester.pump(const Duration(minutes: 1));
      expect(lines.where((l) => l.contains('"check_delayed"')), isEmpty);
    });

    testWidgets('읽기 오류 뒤 재시도는 안내 타이머를 처음부터 센다', (tester) async {
      var calls = 0;
      final second = Completer<String?>();
      OfficialAccountStartScreen.readMetaOverride = (_) {
        calls++;
        return calls == 1 ? Future.error(StateError('x')) : second.future;
      };
      await tester.pumpWidget(app());
      await tester.pump();
      expect(find.text('재시도'), findsOneWidget);
      expect(find.text('문의하기'), findsOneWidget);
      await tester.tap(find.text('재시도'));
      await tester.pump(const Duration(seconds: 29));
      expect(calls, 2);
      expect(find.text(_dataSlow), findsNothing);
      await tester.pump(const Duration(seconds: 2));
      expect(find.text(_dataSlow), findsOneWidget);
      second.complete(null);
      await tester.pump();
      expect(find.text('본 화면'), findsOneWidget);
    });

    testWidgets('새 계정으로 시작은 저장하는 동안 잠기고 한 번만 저장한다', (tester) async {
      OfficialAccountStartScreen.readMetaOverride = (_) async => 'true';
      final write = Completer<void>();
      var writes = 0;
      OfficialAccountStartScreen.writeMetaOverride = (key, value) {
        writes++;
        expect(value, 'false');
        return write.future;
      };
      await tester.pumpWidget(app());
      await tester.pump();
      await tester.tap(find.text('새 계정으로 시작'));
      await tester.pump();
      expect(find.text('저장하는 중…'), findsOneWidget);
      final button = tester.widget<FilledButton>(find.byType(FilledButton));
      expect(button.onPressed, isNull);
      await tester.tap(find.text('저장하는 중…'), warnIfMissed: false);
      await tester.pump();
      expect(writes, 1);
      write.complete();
      await tester.pump();
      expect(find.text('본 화면'), findsOneWidget);
    });

    testWidgets('저장에 실패하면 버튼이 다시 살아나고 문의하기가 보인다', (tester) async {
      OfficialAccountStartScreen.readMetaOverride = (_) async => 'true';
      var writes = 0;
      OfficialAccountStartScreen.writeMetaOverride = (_, _) async {
        writes++;
        if (writes == 1) throw StateError('disk');
      };
      await tester.pumpWidget(app());
      await tester.pump();
      await tester.tap(find.text('새 계정으로 시작'));
      await tester.pump();
      await tester.pump();
      expect(find.text('새 계정으로 시작'), findsOneWidget);
      expect(find.text('문의하기'), findsOneWidget);
      await tester.tap(find.text('새 계정으로 시작'));
      await tester.pump();
      await tester.pump();
      expect(writes, 2);
      expect(find.text('본 화면'), findsOneWidget);
    });
  });

  group('전환 화면 연결 확인 실패 문구', () {
    setUp(resetSelfhostFixture);
    test('계정 확인이 계속 실패해도 개발용 오류 원문을 보이지 않는다', () async {
      final client = MockClient((request) async {
        if (request.url.path.endsWith('/server/version')) {
          return http.Response(
            '{"version":"3.0.0.0","protocol_version":3,"supported_client_protocols":[3]}',
            200,
          );
        }
        throw const SocketException('Connection timed out secret-host');
      });
      final result = await ServerConnectionService.testConnection(
        baseUrl: 'https://example.com',
        apiKey: 'k',
        client: client,
      );
      expect(result.isOk, isFalse);
      final message = result.message ?? '';
      expect(message, contains('인터넷 연결을 확인'));
      expect(message, isNot(contains('Exception')));
      expect(message, isNot(contains('secret-host')));
      expect(message, isNot(contains('Future')));
    });
  });
}
