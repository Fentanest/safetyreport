// Run via tool/verify_restore_regression.py with the synthetic SDK define.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/rebuild/standalone_rebuild_runner.dart';
import 'package:safetyreport/main.dart';
import 'package:safetyreport/services/local_db_service.dart';

import '../support/restore_widget_fixture.dart';

void main() {
  final kakaoTransport = installRestoreWidgetFixture();
  final t = const Timeout(Duration(minutes: 2));

  testWidgets(
    'positive control: exact guide finder reaches an enabled button',
    timeout: t,
    (tester) async {
      final f = RestoreWidgetFixture(tester, runner: StandaloneRebuildRunner());
      await f.launch(guideAtStart: true);
      try {
        expect(restoreGuide, findsOneWidget);
        expect(
          tester.widget<FilledButton>(restoreConfirm).onPressed,
          isNotNull,
        );
        expect(restoreHome, findsNothing);
        f.noRequest();
      } finally {
        await f.close();
      }
    },
  );

  testWidgets(
    'old restore: only confirmation reaches the real list boundary',
    timeout: t,
    (tester) async {
      final f = RestoreWidgetFixture(tester, runner: StandaloneRebuildRunner());
      await f.launch(backupVersion: 17);
      try {
        final flow = tester.state(find.byType(UnsharedRebuildFlow));
        final home = tester.state(restoreHome);
        final dataset = await f.dataset();
        expect(restoreGuide, findsNothing);
        await f.openSettings();
        await f.runBackupRestore(success: true);
        expect(f.provider.refreshes, 1);
        debugPrint(
          'OBS old restore same settings route and refreshAll complete',
        );
        expect(await f.dataset(), isNot(dataset));
        expect(await f.reports(), 1);
        expect(await f.required(), isTrue);
        await f.closeSettings();
        await waitForRestoreWidget(
          tester,
          () => restoreGuide.evaluate().isNotEmpty,
          'same session guide',
        );
        expect(tester.state(find.byType(UnsharedRebuildFlow)), same(flow));
        expect(
          tester.widget<FilledButton>(restoreConfirm).onPressed,
          isNotNull,
        );
        await settleRestoreWidgets(tester);
        f.noRequest();
        expect(f.gate.freshRequests, 0);
        debugPrint('OBS same flow: enabled confirmation, list=0 detail=0');
        await tester.tap(restoreConfirm);
        await waitForRestoreWidget(tester, () {
          if (f.listCalls > 0) return true;
          final rebuild = f.runner.current;
          if (rebuild != null &&
              !rebuild.isExecuting &&
              rebuild.notice != null) {
            fail(
              'Rebuild stopped before the list hook: '
              '${rebuild.state} ${rebuild.job?['last_error']} ${rebuild.notice}',
            );
          }
          return false;
        }, 'official list test hook');
        await waitForRestoreWidget(
          tester,
          () => !f.runner.isExecuting,
          'synthetic run stopped',
        );
        debugPrint(
          'OBS after user confirmation: list=${f.listCalls} detail=${f.detailCalls}',
        );
        expect(f.listCalls, 1);
        expect(f.detailCalls, 0);
        expect(f.gate.freshRequests, 0);
        expect(restoreGuide, findsNothing);
        expect(tester.state(restoreHome), same(home));
      } finally {
        await f.close();
      }
    },
  );

  testWidgets(
    'refresh, latest backup and undo preserve the home without a guide',
    timeout: t,
    (tester) async {
      final f = RestoreWidgetFixture(tester, runner: StandaloneRebuildRunner());
      await f.launch(backupVersion: 19);
      try {
        final home = tester.state(restoreHome);
        final dataset = await f.dataset();
        var publishedCard = false;
        f.runner.addListener(() => publishedCard |= f.runner.visible);
        await tester.runAsync(f.provider.refreshAll);
        await settleRestoreWidgets(tester);
        expect(restoreGuide, findsNothing);
        expect(tester.state(restoreHome), same(home));
        expect(await f.dataset(), dataset);
        await f.openSettings();
        await f.runBackupRestore(success: true);
        expect(f.provider.refreshes, 2);
        debugPrint('OBS current restore completed');
        final latest = await f.dataset();
        expect(latest, isNot(dataset));
        expect(await f.reports(), 1);
        expect(await f.required(), isFalse);
        await f.closeSettings();
        await settleRestoreWidgets(tester);
        expect(restoreGuide, findsNothing);
        expect(tester.state(restoreHome), same(home));
        expect(publishedCard, isFalse);
        f.noRequest();

        await f.openSettings();
        await f.tapSettings('직전 DB 로 되돌리기');
        await tester.pumpAndSettle();
        // A restore can start another DB optimization pass. Exercise undo
        // when the product would accept the operation.
        await waitForRestoreWidget(
          tester,
          () => !LocalDbService.hasBackgroundWork,
          'database idle before undo',
        );
        await f.confirmFileAction('되돌리기');
        await waitForRestoreWidget(tester, () {
          final failure = find.textContaining('되돌리지 못했어요');
          if (failure.evaluate().isNotEmpty) {
            fail('Undo rejected: ${tester.widget<Text>(failure.first).data}');
          }
          return find.text('직전 DB로 되돌렸어요.').evaluate().isNotEmpty;
        }, 'undo success');
        expect(await f.dataset(), isNot(latest));
        expect(await f.reports(), 0);
        expect(await f.required(), isFalse);
        debugPrint('OBS undo restored empty DB without a guide');
        await f.closeSettings();
        await settleRestoreWidgets(tester);
        expect(restoreGuide, findsNothing);
        expect(tester.state(restoreHome), same(home));
        expect(publishedCard, isFalse);
        f.noRequest();
      } finally {
        await f.close();
      }
    },
  );

  testWidgets(
    'cancel and foreign backup rejection preserve the dataset and home',
    timeout: t,
    (tester) async {
      final f = RestoreWidgetFixture(tester, runner: StandaloneRebuildRunner());
      await f.launch(backupVersion: 17, foreign: true);
      try {
        final home = tester.state(restoreHome);
        final dataset = await f.dataset();
        final ownersBefore = kakaoTransport.ownerReads;
        await f.openSettings();
        final canceledVerify = await f.openRestoreVerification();
        await tester.tap(find.widgetWithText(TextButton, '취소'));
        expect(
          await f.completeIo(() => canceledVerify, 'canceled owner verify'),
          isNull,
        );
        await settleRestoreWidgets(tester);
        expect(kakaoTransport.ownerReads, ownersBefore);
        expect(f.provider.refreshes, 0);
        await f.closeSettings();
        await settleRestoreWidgets(tester);
        expect(restoreGuide, findsNothing);
        expect(tester.state(restoreHome), same(home));
        expect(await f.dataset(), dataset);
        f.noRequest();

        await f.openSettings();
        await f.runBackupRestore(success: false);
        expect(kakaoTransport.ownerReads, ownersBefore + 1);
        debugPrint('OBS canceled path and foreign owner rejection completed');
        expect(f.provider.refreshes, 0);
        expect(await f.dataset(), dataset);
        expect(await f.reports(), 0);
        await f.closeSettings();
        await settleRestoreWidgets(tester);
        expect(restoreGuide, findsNothing);
        expect(tester.state(restoreHome), same(home));
        f.noRequest();
      } finally {
        await f.close();
      }
    },
  );

  testWidgets(
    'shared home rechecks without rerunning gate startup or sharing',
    timeout: t,
    (tester) async {
      final f = RestoreWidgetFixture(
        tester,
        runner: StandaloneRebuildRunner(),
        shared: true,
      );
      await f.launch(backupVersion: 17);
      try {
        // 공유 기동은 `_PostGateFlowState` 의 post-frame `_startVerifiedServices()`
        // (persistForBackground → onGatePassed → drain·DB 최적화)를 비동기로 시작한다.
        // 복원은 그 백그라운드 작업과 파일 잠금에서 경합하므로, 제품 시작이 실제로
        // 끝났다는 신호를 기다린 뒤에 복원을 시작한다.
        await waitForRestoreWidget(
          tester,
          () =>
              f.gate.backgroundPersists == 1 &&
              f.provider.gatePassedCompletions == 1 &&
              !LocalDbService.hasBackgroundWork,
          'shared startup completed before restore',
        );
        expect(f.gate.backgroundPersists, 1);
        expect(f.provider.gatePassedCompletions, 1);
        await f.openSettings();
        await f.runBackupRestore(success: true);
        await f.closeSettings();
        await waitForRestoreWidget(
          tester,
          () => restoreGuide.evaluate().isNotEmpty,
          'shared same session guide',
        );
        expect(
          tester.widget<FilledButton>(restoreConfirm).onPressed,
          isNotNull,
        );
        expect(f.gate.backgroundPersists, 1);
        expect(f.provider.gatePassedCompletions, 1);
        expect(f.gate.freshRequests, 0);
        f.noRequest();
      } finally {
        await f.close();
      }
    },
  );
}
