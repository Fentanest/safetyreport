import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption_intake.dart'
    show PendingAccountChangeFailure;
import 'package:safetyreport/community/gate/account_change_contract.dart';
import 'package:safetyreport/screens/sharing_account_change_view.dart';

Map<String, Object?> _map(Object? value) =>
    (value as Map).cast<String, Object?>();

Map<String, Object?> _vectors(String file) => _map(
  jsonDecode(File('contracts/community-account/$file.json').readAsStringSync()),
);

AccountChangePair _pair(Object? value) {
  final row = _map(value);
  return (
    connectionId: row['connection_id'] as String,
    datasetKey: row['dataset_key'] as String,
  );
}

AccountChangeRequest _request(Object? value) {
  final row = _map(value);
  return AccountChangeRequest(
    operationId: row['operation_id'] as String,
    pendingDigest: row['pending_digest'] as String,
    currentDataset: row['current_dataset_key'] as String,
    previous: (row['previous'] as List).map(_pair),
  );
}

void main() {
  final actual = _vectors('account-change-v1');
  final same = _vectors('account-change-same-account-v1');
  final req = _request(actual['check_request']);
  final ready =
      AccountChangeCheck.parse(_map(actual['ready']), request: req, protocol: 1)
          as AccountChangeReady;
  final sameReady = _map(same['same_account_ready']);
  final claims = _map(same['synthetic_bearer_claims']);
  final keep = AccountChangeCheck.parse(
    _map(_map(sameReady['response'])['body']),
    request: _request(sameReady['request']),
    protocol: 2,
    session: AccountChangeSessionProof(
      ownerId: claims['sub'] as String,
      sessionId: claims['session_id'] as String,
    ),
    observations: (same['same_account_local_observations'] as List).map((
      value,
    ) {
      final row = _map(value);
      return (
        pair: _pair(row),
        grantId: row['consent_grant_id'] as String,
        epoch: int.parse(row['writer_epoch'] as String),
      );
    }),
  );
  final unknown = AccountChangeCheck.parse(
    _map(actual['unidentified']),
    request: req,
    protocol: 1,
  );

  Future<void> show(
    WidgetTester tester, {
    AccountChangeCheck? result,
    String? previous = '이전전체아이디',
    String current = '현재전체아이디',
    String? localConnection,
    PendingAccountChangeFailure? failure,
    bool inquiryFailed = false,
    VoidCallback? primary,
  }) => tester.pumpWidget(
    MaterialApp(
      home: PendingOfficialChangeView(
        result: result,
        previousUsername: previous,
        currentUsername: current,
        localConnectionId: localConnection,
        failure: failure,
        inquiryFailed: inquiryFailed,
        check: primary ?? () {},
        keep: primary ?? () {},
        finish: primary ?? () {},
        inquire: primary ?? () {},
      ),
    ),
  );

  void buttons(String primary, String secondary) {
    expect(find.byType(FilledButton), findsOneWidget);
    expect(find.byType(TextButton), findsOneWidget);
    expect(find.widgetWithText(FilledButton, primary), findsOneWidget);
    expect(find.widgetWithText(TextButton, secondary), findsOneWidget);
  }

  testWidgets(
    'actual change masks both IDs and names only another active phone',
    (tester) async {
      await show(tester, result: ready);
      buttons('마무리하고 공유 계속하기', '나중에');
      expect(find.text('이전 아이디 이전전***'), findsOneWidget);
      expect(find.text('지금 아이디 현재전***'), findsOneWidget);
      expect(find.textContaining('전체아이디'), findsNothing);
      expect(
        find.text('다른 휴대폰(시험 폰)에서 이전 계정 공유가 켜져 있어요. 마무리하면 그 공유도 멈춰요.'),
        findsOneWidget,
      );
      expect(find.textContaining('마지막 전송'), findsNothing);
      expect(find.textContaining('2026-11-29'), findsNothing);

      await show(
        tester,
        result: ready,
        previous: '가',
        current: '나나',
        localConnection: ready.activeWriters.single.connectionId,
      );
      expect(find.text('이전 아이디 ***'), findsOneWidget);
      expect(find.text('지금 아이디 ***'), findsOneWidget);
      expect(find.textContaining('다른 휴대폰'), findsNothing);

      await show(tester, result: ready, previous: null);
      expect(find.text('이전 아이디는 이 휴대폰에 남아 있지 않아요.'), findsOneWidget);
    },
  );

  testWidgets(
    'same account, inquiry and temporary failure offer their own button pairs',
    (tester) async {
      await show(tester, result: keep);
      buttons('이 계정으로 계속하기', '나중에');
      expect(find.text('지도 공유 계속하기'), findsOneWidget);
      expect(find.textContaining('전체아이디'), findsNothing);

      var inquiryCalls = 0;
      await show(tester, result: unknown, primary: () => inquiryCalls++);
      buttons('문의하기', '닫기');
      await tester.tap(find.text('문의하기'));
      expect(inquiryCalls, 1);
      expect(find.textContaining('전체아이디'), findsNothing);

      await show(
        tester,
        failure: PendingAccountChangeFailure.invalid,
        inquiryFailed: true,
      );
      buttons('다시 시도', '닫기');
      expect(find.text('문의 코드를 받지 못했어요. 잠시 뒤 다시 시도해 주세요.'), findsOneWidget);

      await show(
        tester,
        result: ready,
        failure: PendingAccountChangeFailure.unavailable,
      );
      buttons('다시 시도', '나중에');
      expect(find.textContaining('전체아이디'), findsNothing);
    },
  );

  testWidgets(
    'only the inquiry details reveal the full IDs or the missing previous ID',
    (tester) async {
      Future<void> details(String? previous) => tester.pumpWidget(
        MaterialApp(
          home: OfficialAccountChangeInquiryView(
            code: 'SR-${'A' * 32}',
            currentUsername: '현재전체아이디',
            previousUsername: previous,
            copy: () {},
            openForm: () {},
          ),
        ),
      );
      await details('이전전체아이디');
      expect(find.text('이전 아이디 이전전체아이디'), findsOneWidget);
      expect(find.text('지금 아이디 현재전체아이디'), findsOneWidget);
      expect(find.widgetWithText(OutlinedButton, '복사'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, '문의 양식 열기'), findsOneWidget);
      await details(null);
      expect(find.text('이전 아이디는 이 휴대폰에 남아 있지 않아요.'), findsOneWidget);
      expect(find.textContaining('이전전체아이디'), findsNothing);
      expect(find.text('지금 아이디 현재전체아이디'), findsOneWidget);
    },
  );
}
