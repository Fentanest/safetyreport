import 'dart:async';
import 'dart:convert';

import 'package:app_file_storage/app_file_storage.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/reconfirmation/official_account_reconfirmation.dart';
import 'package:safetyreport/screens/sharing_reconfirmation_view.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';

void main() {
  test('reconfirmation reports separate fixed codes for file and DB busy', () {
    final previousSink = RuntimeDiagnostics.sink;
    final lines = <String>[];
    RuntimeDiagnostics.sink = lines.add;
    addTearDown(() => RuntimeDiagnostics.sink = previousSink);
    for (final error in const [
      PrivateFileHoldBusy(),
      DatabaseStorageBusy({'detail': 'fixture private path'}),
    ]) {
      final result = ReconfirmationResult.fromFailure(error);
      expect(result.outcome, ReconfirmationOutcome.wait);
      result.report(ReconfirmationStage.confirmExchange, error: error);
    }
    final records = lines.map(
      (line) => jsonDecode(line.substring('SR_U2 '.length)) as Map,
    );
    expect(records.map((record) => record['code']), [
      'hold_busy',
      'storage_busy',
    ]);
    for (final record in records) {
      expect(record['event'], 'reconfirmation');
      expect(record['phase'], 'confirmExchange');
      expect(
        record.keys,
        unorderedEquals([
          'v',
          'pid',
          'source',
          'seq',
          'event',
          'stage',
          'phase',
          'code',
        ]),
      );
    }
    expect(lines.join(), isNot(contains('fixture private path')));
  });

  Widget host(
    Future<ReconfirmationResult> Function(bool Function()) approve, {
    bool postBind = false,
  }) => MaterialApp(
    home: Builder(
      builder: (context) => Scaffold(
        body: TextButton(
          onPressed: () => Navigator.push<void>(
            context,
            MaterialPageRoute(
              builder: (_) => Scaffold(
                appBar: AppBar(),
                body: SharingReconfirmationView(
                  maskedUsername: 'a**',
                  postBindReapproval: postBind,
                  confirm: approve,
                  openSharing: () {},
                  openSupport: () {},
                ),
              ),
            ),
          ),
          child: const Text('열기'),
        ),
      ),
    ),
  );

  testWidgets(
    'same connection reapproval needs an explicit click and shows retry code',
    (tester) async {
      var calls = 0;
      await tester.pumpWidget(
        host((_) async {
          calls++;
          return const ReconfirmationResult(
            ReconfirmationOutcome.wait,
            code: 'status_unavailable',
          );
        }, postBind: true),
      );
      await tester.tap(find.text('열기'));
      await tester.pumpAndSettle();
      expect(find.text('이 연결로 지도 공유를 계속할까요?'), findsOneWidget);
      expect(calls, 0);
      await tester.tap(find.text('나중에'));
      await tester.pumpAndSettle();
      expect(calls, 0);
      await tester.tap(find.text('열기'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('이 연결로 공유 계속하기'));
      await tester.pumpAndSettle();
      expect(calls, 1);
      expect(find.textContaining('(status_unavailable)'), findsOneWidget);
      expect(find.text('다시 확인'), findsOneWidget);
    },
  );

  testWidgets('non-candidate card stays absent', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(home: SharingReconfirmationCard()),
    );
    expect(find.text('계정 확인하기'), findsNothing);
  });

  testWidgets('shows a masked account and later records zero approvals', (
    tester,
  ) async {
    var calls = 0;
    await tester.pumpWidget(
      host((_) async {
        calls++;
        return const ReconfirmationResult(ReconfirmationOutcome.saved);
      }),
    );
    await tester.tap(find.text('열기'));
    await tester.pumpAndSettle();
    expect(find.textContaining('안전신문고 계정 a**'), findsOneWidget);
    await tester.tap(find.text('나중에'));
    await tester.pumpAndSettle();
    expect(calls, 0);
  });

  testWidgets('double tap submits once and back cancels the live attempt', (
    tester,
  ) async {
    final pending = Completer<ReconfirmationResult>();
    var calls = 0;
    late bool Function() current;
    await tester.pumpWidget(
      host((isCurrent) {
        calls++;
        current = isCurrent;
        return pending.future;
      }),
    );
    await tester.tap(find.text('열기'));
    await tester.pumpAndSettle();
    final button = find.text('이 계정으로 공유 계속하기');
    await tester.tap(button);
    await tester.tap(button);
    await tester.pump();
    expect(calls, 1);
    expect(current(), isTrue);
    expect(find.text('이 휴대폰의 신고 자료와 공유 연결을 확인하고 있어요.'), findsOneWidget);
    await tester.binding.setSurfaceSize(const Size(800, 400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pump();
    expect(current(), isTrue);
    expect(calls, 1);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(current(), isFalse);
    pending.complete(
      const ReconfirmationResult(ReconfirmationOutcome.cancelled),
    );
    await tester.pumpAndSettle();
  });

  testWidgets('official authentication rejection offers account login', (
    tester,
  ) async {
    var opened = false;
    final result = ReconfirmationResult.fromFailure(
      const OfficialSessionRejectedException(),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SharingReconfirmationView(
            maskedUsername: 'a**',
            confirm: (_) async => result,
            openOfficialLogin: () => opened = true,
            openSharing: () {},
            openSupport: () {},
          ),
        ),
      ),
    );
    await tester.tap(find.text('이 계정으로 공유 계속하기'));
    await tester.pumpAndSettle();
    expect(find.text('이 휴대폰의 신고 자료를 사용하던 계정으로 로그인해 주세요.'), findsOneWidget);
    await tester.tap(find.text('로그인 화면 보기'));
    expect(opened, isTrue);
  });
}
