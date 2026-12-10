import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/server_restore_entry.dart';
import 'package:safetyreport/services/server_restore_service.dart';

Widget _host(Widget Function(BuildContext) builder) => MaterialApp(
  home: Builder(builder: (context) => Scaffold(body: builder(context))),
);

void main() {
  testWidgets('first-run offer uses the approved D550 wording', (tester) async {
    bool? result;
    await tester.pumpWidget(
      _host(
        (context) => Center(
          child: TextButton(
            onPressed: () async {
              result = await showServerRestoreOffer(context);
            },
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('서버에 백업된 신고를 받아올까요?'), findsOneWidget);
    expect(
      find.text(
        '이 계정의 서버 백업에서 신고 내역을 바로 가져올 수 있어요. '
        '처리 중·취하 신고와 별점, 사진 촬영 시각도 함께 복원돼요.',
      ),
      findsOneWidget,
    );
    expect(
      find.text('첨부 사진 원본, 감시 목록, 직접 고친 값, 수동 중복 판정은 복원되지 않아요.'),
      findsOneWidget,
    );
    expect(find.text('서버에서 받아오기'), findsOneWidget);
    expect(find.text('건너뛰기'), findsOneWidget);
    await tester.tap(find.text('서버에서 받아오기'));
    await tester.pumpAndSettle();
    expect(result, isTrue);
  });

  testWidgets('mode choice defaults to filling missing reports', (tester) async {
    ServerRestoreMode? choice;
    await tester.pumpWidget(
      _host(
        (context) => Center(
          child: TextButton(
            onPressed: () async {
              choice = await showServerRestoreModeChoice(context);
            },
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('없는 신고만 채우기 (추천)'), findsOneWidget);
    expect(
      find.text(
        '이 휴대폰에 없는 신고만 추가해요. 감시 목록, 직접 고친 값, '
        '수동 중복 판정, 아직 보내지 않은 신고는 그대로 지켜요.',
      ),
      findsOneWidget,
    );
    expect(find.text('통째로 덮어쓰기'), findsOneWidget);
    expect(find.text('이 휴대폰의 신고를 서버 백업으로 통째로 바꿔요.'), findsOneWidget);
    await tester.tap(find.text('없는 신고만 채우기 (추천)'));
    await tester.pumpAndSettle();
    expect(choice, ServerRestoreMode.fillMissing);
  });

  testWidgets('overwrite confirmation shows all five counts', (tester) async {
    bool? confirmed;
    await tester.pumpWidget(
      _host(
        (context) => Center(
          child: TextButton(
            onPressed: () async {
              confirmed = await showServerRestoreOverwriteConfirm(
                context,
                const ServerRestorePreview(
                  watchlistCount: 2,
                  overrideCount: 3,
                  duplicateDecisionCount: 4,
                  localOnlyReportCount: 5,
                  unsentReportCount: 6,
                ),
              );
            },
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('통째로 덮어쓰기 전에 확인해 주세요'), findsOneWidget);
    expect(find.text('아래 항목은 덮어쓰기 뒤 사라져요.'), findsOneWidget);
    expect(find.text('• 감시 목록: 2건'), findsOneWidget);
    expect(find.text('• 직접 고친 값: 3건'), findsOneWidget);
    expect(find.text('• 수동 중복 판정: 4건'), findsOneWidget);
    expect(find.text('• 서버에 없는 신고: 5건'), findsOneWidget);
    expect(find.text('• 아직 서버에 보내지 않은 신고: 6건'), findsOneWidget);
    expect(
      find.text(
        "덮어쓰기 직전 상태는 따로 저장해 두므로, 설정의 '직전 DB 로 되돌리기'로 복구할 수 있어요.",
      ),
      findsOneWidget,
    );
    await tester.tap(find.text('덮어쓰기'));
    await tester.pumpAndSettle();
    expect(confirmed, isTrue);
  });

  testWidgets('overwrite confirmation shows N server reports without empty warning', (
    tester,
  ) async {
    bool? confirmed;
    await tester.pumpWidget(
      _host(
        (context) => Center(
          child: TextButton(
            onPressed: () async {
              confirmed = await showServerRestoreOverwriteConfirm(
                context,
                const ServerRestorePreview(
                  watchlistCount: 2,
                  overrideCount: 3,
                  duplicateDecisionCount: 4,
                  localOnlyReportCount: 5,
                  unsentReportCount: 6,
                  serverReportCount: 12,
                ),
              );
            },
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('서버에서 복원할 신고: 12건'), findsOneWidget);
    expect(
      find.text('서버에 백업된 신고가 없어 이 휴대폰의 신고가 모두 비워져요.'),
      findsNothing,
    );
    expect(find.text('서버에서 복원할 신고 건수를 확인하지 못했어요.'), findsNothing);
    expect(find.text('• 감시 목록: 2건'), findsOneWidget);
    await tester.tap(find.text('덮어쓰기'));
    await tester.pumpAndSettle();
    expect(confirmed, isTrue);
  });

  testWidgets('overwrite confirmation warns when server backup has 0 reports', (
    tester,
  ) async {
    bool? confirmed;
    await tester.pumpWidget(
      _host(
        (context) => Center(
          child: TextButton(
            onPressed: () async {
              confirmed = await showServerRestoreOverwriteConfirm(
                context,
                const ServerRestorePreview(
                  watchlistCount: 1,
                  overrideCount: 0,
                  duplicateDecisionCount: 0,
                  localOnlyReportCount: 7,
                  unsentReportCount: 0,
                  serverReportCount: 0,
                ),
              );
            },
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('서버에서 복원할 신고: 0건'), findsOneWidget);
    expect(
      find.text('서버에 백업된 신고가 없어 이 휴대폰의 신고가 모두 비워져요.'),
      findsOneWidget,
    );
    expect(find.text('서버에서 복원할 신고 건수를 확인하지 못했어요.'), findsNothing);
    expect(find.text('• 서버에 없는 신고: 7건'), findsOneWidget);
    await tester.tap(find.text('취소'));
    await tester.pumpAndSettle();
    expect(confirmed, isFalse);
  });

  testWidgets('overwrite confirmation shows unknown notice when server count is null', (
    tester,
  ) async {
    bool? confirmed;
    await tester.pumpWidget(
      _host(
        (context) => Center(
          child: TextButton(
            onPressed: () async {
              confirmed = await showServerRestoreOverwriteConfirm(
                context,
                const ServerRestorePreview(
                  watchlistCount: 1,
                  overrideCount: 2,
                  duplicateDecisionCount: 3,
                  localOnlyReportCount: 4,
                  unsentReportCount: 5,
                ),
              );
            },
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('서버에서 복원할 신고 건수를 확인하지 못했어요.'), findsOneWidget);
    expect(find.textContaining('서버에서 복원할 신고:'), findsNothing);
    expect(find.text('0건'), findsNothing);
    expect(
      find.text('서버에 백업된 신고가 없어 이 휴대폰의 신고가 모두 비워져요.'),
      findsNothing,
    );
    await tester.tap(find.text('취소'));
    await tester.pumpAndSettle();
    expect(confirmed, isFalse);
  });

  test('progress text never shows a negative or unknown total', () {
    expect(restoreProgressText(0, null), '서버 백업에서 받아오는 중이에요 (0건)');
    expect(restoreProgressText(5, 9), '서버 백업에서 받아오는 중이에요 (5/9건)');
  });
}
