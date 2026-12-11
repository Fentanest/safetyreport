import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/models/auto_rating_config.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/auto_rating_service.dart';
import 'package:safetyreport/widgets/auto_rating_settings_card.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> _pumpCard(
  WidgetTester tester, {
  Future<List<String>> Function()? loadManagers,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: AutoRatingSettingsCard(
            loadManagers: loadManagers ?? () async => const [],
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void _mockConfig(AutoRatingConfig config) {
  SharedPreferences.setMockInitialValues({
    AppPrefsKeys.autoRatingConfig: jsonEncode(config.toJson()),
  });
}

const _oneRule = AutoRatingConfig(
  enabled: true,
  rules: [AutoRatingRule(disposition: AutoRatingDisposition.fine, score: 5)],
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    AutoRatingService.resetForTest();
  });

  tearDown(() {
    AutoRatingService.resetForTest();
  });

  testWidgets('기본은 꺼짐이고 승인된 안내 문구를 보여 준다', (tester) async {
    await _pumpCard(tester);

    final switchTile = tester.widget<SwitchListTile>(
      find.byKey(const ValueKey('auto-rating-enabled')),
    );
    expect(switchTile.value, isFalse);
    expect(find.text('자동 별점'), findsOneWidget);
    expect(find.text('동기화 후 자동 별점'), findsOneWidget);
    expect(
      find.text('켜고 규칙을 추가하면, 직접 동기화할 때 아직 별점을 주지 않은 신고에 자동으로 별점을 보내요.'),
      findsOneWidget,
    );
    expect(find.text('규칙 추가'), findsOneWidget);
    expect(find.text('자동 별점 제출하기'), findsNothing);
    expect(find.byKey(const ValueKey('auto-rating-submit')), findsNothing);
  });

  testWidgets('스위치를 켜면 저장하고 켜짐 안내로 바뀐다', (tester) async {
    _mockConfig(_oneRule.copyWith(enabled: false));
    await _pumpCard(tester);

    await tester.tap(find.byKey(const ValueKey('auto-rating-enabled')));
    await tester.pumpAndSettle();

    final saved = await AutoRatingConfig.load();
    expect(saved.enabled, isTrue);
    expect(
      find.text('직접 동기화할 때 아래 규칙에 맞는 신고에 자동으로 별점을 보내요. 이미 별점을 준 신고는 건드리지 않아요.'),
      findsOneWidget,
    );
  });

  testWidgets('규칙을 추가하면 정해진 모양과 새 우선순위 안내를 보여 준다', (tester) async {
    await _pumpCard(tester);

    await tester.tap(find.byKey(const ValueKey('auto-rating-add-rule')));
    await tester.pumpAndSettle();
    expect(find.text('자동 별점 규칙 추가'), findsOneWidget);
    expect(find.text('담당자'), findsOneWidget);
    expect(find.text('처분 결과'), findsOneWidget);
    expect(find.text('줄 별점'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('auto-rating-sheet-save')));
    await tester.pumpAndSettle();

    expect(find.text('모두 · 과태료 → 5점'), findsOneWidget);
    expect(find.text('위에 있는 규칙이 먼저 적용돼요. 순서는 화살표로 바꿀 수 있어요.'), findsOneWidget);
    final saved = await AutoRatingConfig.load();
    expect(saved.rules, hasLength(1));
    expect(saved.rules.single.managerKey, '');
    expect(saved.rules.single.disposition, AutoRatingDisposition.fine);
    expect(saved.rules.single.score, 5);
  });

  testWidgets('같은 담당자와 처분 결과는 저장하지 않는다', (tester) async {
    _mockConfig(_oneRule);
    await _pumpCard(tester);

    await tester.tap(find.byKey(const ValueKey('auto-rating-add-rule')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('auto-rating-sheet-save')));
    await tester.pumpAndSettle();

    expect(find.text('같은 담당자와 처분 결과 규칙이 이미 있어요.'), findsOneWidget);
    expect((await AutoRatingConfig.load()).rules, hasLength(1));
  });

  testWidgets('규칙을 수정하고 삭제할 수 있다', (tester) async {
    _mockConfig(_oneRule);
    await _pumpCard(tester);

    await tester.tap(find.byKey(const ValueKey('auto-rating-edit-0')));
    await tester.pumpAndSettle();
    expect(find.text('자동 별점 규칙 수정'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('auto-rating-sheet-score')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('4점').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('auto-rating-sheet-save')));
    await tester.pumpAndSettle();

    expect(find.text('모두 · 과태료 → 4점'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('auto-rating-delete-0')));
    await tester.pumpAndSettle();

    expect(find.text('모두 · 과태료 → 4점'), findsNothing);
    expect((await AutoRatingConfig.load()).rules, isEmpty);
  });

  testWidgets('담당자 목록에서 실제 담당자를 고를 수 있다', (tester) async {
    await _pumpCard(tester, loadManagers: () async => ['김담당', '이담당']);

    await tester.tap(find.byKey(const ValueKey('auto-rating-add-rule')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('auto-rating-sheet-manager')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('김담당').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('auto-rating-sheet-save')));
    await tester.pumpAndSettle();

    expect(find.text('김담당 · 과태료 → 5점'), findsOneWidget);
    expect((await AutoRatingConfig.load()).rules.single.managerKey, '김담당');
  });

  testWidgets('새 특정 담당자 규칙은 모두 규칙 위에 들어간다', (tester) async {
    _mockConfig(_oneRule);
    await _pumpCard(tester, loadManagers: () async => ['김담당']);

    await tester.tap(find.byKey(const ValueKey('auto-rating-add-rule')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('auto-rating-sheet-manager')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('김담당').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('auto-rating-sheet-save')));
    await tester.pumpAndSettle();

    final rules = (await AutoRatingConfig.load()).rules;
    expect(rules.map((rule) => rule.managerKey), ['김담당', '']);
    expect(find.text('김담당 · 과태료 → 5점'), findsOneWidget);
  });

  testWidgets('360dp·2배 글꼴에서도 규칙 행이 넘치지 않고 48dp 버튼을 지킨다', (tester) async {
    _mockConfig(
      const AutoRatingConfig(
        enabled: true,
        rules: [
          AutoRatingRule(
            manager: '김담당',
            disposition: AutoRatingDisposition.warning,
            score: 4,
          ),
          AutoRatingRule(
            manager: '이담당',
            disposition: AutoRatingDisposition.fine,
            score: 5,
          ),
        ],
      ),
    );
    tester.view.physicalSize = const Size(360, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(2)),
          child: Scaffold(
            body: SingleChildScrollView(
              child: AutoRatingSettingsCard(loadManagers: () async => const []),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('auto-rating-rule-0')), findsOneWidget);
    expect(
      tester.getSize(find.byKey(const ValueKey('auto-rating-up-0'))).width,
      greaterThanOrEqualTo(48),
    );
  });

  testWidgets('위·아래 화살표로 규칙 순서를 바꾸고 저장한다', (tester) async {
    _mockConfig(
      const AutoRatingConfig(
        enabled: true,
        rules: [
          AutoRatingRule(
            manager: '김담당',
            disposition: AutoRatingDisposition.fine,
            score: 4,
          ),
          AutoRatingRule(disposition: AutoRatingDisposition.fine, score: 5),
        ],
      ),
    );
    await _pumpCard(tester);

    expect(
      tester
          .widget<IconButton>(find.byKey(const ValueKey('auto-rating-up-0')))
          .onPressed,
      isNull,
    );
    await tester.tap(find.byKey(const ValueKey('auto-rating-down-0')));
    await tester.pumpAndSettle();

    final rules = (await AutoRatingConfig.load()).rules;
    expect(rules.map((rule) => rule.managerKey), ['', '김담당']);
    expect(
      tester
          .widget<IconButton>(find.byKey(const ValueKey('auto-rating-down-1')))
          .onPressed,
      isNull,
    );
  });
}
