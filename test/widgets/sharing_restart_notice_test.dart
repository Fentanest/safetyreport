import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/sharing_restart_state.dart';
import 'package:safetyreport/widgets/sharing_restart_notice.dart';

const _textA =
    "이 휴대폰에서 공유를 이어갈 수 없어요. 저장된 신고는 그대로예요. '공유 새로 시작'을 누르면 공유를 처음부터 다시 준비해요.";
const _textB =
    '공유를 새로 시작할까요? 휴대폰에 저장된 신고는 지우지 않아요. 이전 공유 기록은 따로 보관만 하고 다시 쓰지 않아요. 새로 시작하면 카카오로 다시 로그인하고 공유를 다시 시작해야 해요. 같은 카카오 계정으로 연결하면 서버에 이미 올라간 신고는 다시 올라가지 않아요.';
const _textC =
    '앱을 완전히 종료한 뒤 다시 열면 새로 시작돼요. 그다음 지도 탭에서 카카오로 로그인하고 공유를 다시 시작해 주세요.';
const _textD =
    "저장된 자료를 확인하지 못해 공유를 멈췄어요. 저장된 신고는 그대로예요. 앱을 지우지 말고 설정의 '버그 제보하기'로 알려 주세요.";

void main() {
  Future<void> pumpNotice(
    WidgetTester tester, {
    required CommunityRestartState state,
    required Future<void> Function() onConfirmRestart,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SharingRestartNotice(
            state: state,
            onConfirmRestart: onConfirmRestart,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'offered shows text A and the restart button; nothing called yet',
    (tester) async {
      var calls = 0;
      await pumpNotice(
        tester,
        state: const CommunityRestartOffered(
          SharingRestartVerdict.resetWithoutWorkflow,
        ),
        onConfirmRestart: () async => calls++,
      );
      expect(find.text(_textA), findsOneWidget);
      expect(find.text('공유 새로 시작'), findsOneWidget);
      expect(calls, 0);
    },
  );

  testWidgets(
    'the button opens a confirm dialog with text B; nothing called yet',
    (tester) async {
      var calls = 0;
      await pumpNotice(
        tester,
        state: const CommunityRestartOffered(
          SharingRestartVerdict.resetWithoutWorkflow,
        ),
        onConfirmRestart: () async => calls++,
      );
      await tester.tap(find.text('공유 새로 시작'));
      await tester.pumpAndSettle();
      expect(find.text(_textB), findsOneWidget);
      expect(find.text('취소'), findsOneWidget);
      expect(find.text('새로 시작'), findsOneWidget);
      expect(calls, 0);
    },
  );

  testWidgets('confirming calls back once and closes the dialog', (
    tester,
  ) async {
    var calls = 0;
    await pumpNotice(
      tester,
      state: const CommunityRestartOffered(
        SharingRestartVerdict.resetWithoutWorkflow,
      ),
      onConfirmRestart: () async => calls++,
    );
    await tester.tap(find.text('공유 새로 시작'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('새로 시작'));
    await tester.pumpAndSettle();
    expect(calls, 1);
    expect(find.text(_textB), findsNothing);
  });

  testWidgets('cancelling does not call back and closes the dialog', (
    tester,
  ) async {
    var calls = 0;
    await pumpNotice(
      tester,
      state: const CommunityRestartOffered(
        SharingRestartVerdict.resetWithoutWorkflow,
      ),
      onConfirmRestart: () async => calls++,
    );
    await tester.tap(find.text('공유 새로 시작'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('취소'));
    await tester.pumpAndSettle();
    expect(calls, 0);
    expect(find.text(_textB), findsNothing);
  });

  testWidgets('pending relaunch shows text C only, without the button', (
    tester,
  ) async {
    await pumpNotice(
      tester,
      state: const CommunityRestartPendingRelaunch(),
      onConfirmRestart: () async {},
    );
    expect(find.text(_textC), findsOneWidget);
    expect(find.text('공유 새로 시작'), findsNothing);
  });

  testWidgets('not applied and unreadable request each show text D only', (
    tester,
  ) async {
    await pumpNotice(
      tester,
      state: const CommunityRestartNotApplied(
        SharingRestartRefusal.probeIoFailed,
      ),
      onConfirmRestart: () async {},
    );
    expect(find.text(_textD), findsOneWidget);
    expect(find.text('공유 새로 시작'), findsNothing);

    await pumpNotice(
      tester,
      state: const CommunityRestartRequestUnreadable(),
      onConfirmRestart: () async {},
    );
    expect(find.text(_textD), findsOneWidget);
    expect(find.text('공유 새로 시작'), findsNothing);
  });

  testWidgets(
    'tapping outside the dialog closes it without calling back (R2, 검수 P3 ②)',
    (tester) async {
      var calls = 0;
      await pumpNotice(
        tester,
        state: const CommunityRestartOffered(
          SharingRestartVerdict.damagedAfterRecovery,
        ),
        onConfirmRestart: () async => calls++,
      );
      await tester.tap(find.text('공유 새로 시작'));
      await tester.pumpAndSettle();
      expect(find.text(_textB), findsOneWidget);
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();
      expect(find.text(_textB), findsNothing);
      expect(calls, 0);
    },
  );

  testWidgets('confirming runs the callback to completion once (R2, 검수 P3 ①)', (
    tester,
  ) async {
    final order = <String>[];
    final finished = Completer<void>();
    await pumpNotice(
      tester,
      state: const CommunityRestartOffered(
        SharingRestartVerdict.damagedAfterRecovery,
      ),
      onConfirmRestart: () async {
        order.add('start');
        await Future<void>.delayed(const Duration(milliseconds: 10));
        order.add('end');
        if (!finished.isCompleted) finished.complete();
      },
    );
    await tester.tap(find.text('공유 새로 시작'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('새로 시작'));
    await tester.pumpAndSettle();
    // The callback finishes on its own real delay; wait for its completion.
    await tester.runAsync(() => finished.future);
    expect(order, ['start', 'end']);
  });

  testWidgets(
    'a restart that keeps failing at start shows text D only (no reopen promise)',
    (tester) async {
      await pumpNotice(
        tester,
        state: const CommunityRestartRepeatedFailure(),
        onConfirmRestart: () async {},
      );
      expect(find.text(_textD), findsOneWidget);
      expect(find.text(_textC), findsNothing);
    },
  );

  testWidgets('a confirm that could not be recorded shows text D only', (
    tester,
  ) async {
    await pumpNotice(
      tester,
      state: const CommunityRestartConfirmFailed(),
      onConfirmRestart: () async {},
    );
    expect(find.text(_textD), findsOneWidget);
    expect(find.text('공유 새로 시작'), findsNothing);
  });

  testWidgets('deletion first draws nothing', (tester) async {
    await pumpNotice(
      tester,
      state: const CommunityRestartDeletionFirst(),
      onConfirmRestart: () async {},
    );
    expect(find.text(_textA), findsNothing);
    expect(find.text(_textC), findsNothing);
    expect(find.text(_textD), findsNothing);
    expect(find.text('공유 새로 시작'), findsNothing);
  });
}
