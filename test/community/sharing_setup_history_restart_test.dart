import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/sharing_restart_service.dart';
import 'package:safetyreport/community/sharing_restart_state.dart';
import 'package:safetyreport/screens/sharing_setup_screen.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/sharing_restart_judge.dart';
import 'package:safetyreport/services/sharing_restart_native.dart';
import 'package:safetyreport/services/sharing_restart_request.dart';
import 'package:safetyreport/services/shared_history_upload_obligations.dart';
import 'package:safetyreport/services/transfer_intake.dart';

import 'fake_account.dart';

final class _Original implements SharingRestartNative {
  @override
  Future<NativeRestartEligibility> eligibility() async =>
      const NativeEligibilityNotEligible(
        SharingRestartRefusal.controlFamilyLost,
      );

  @override
  Future<void> claim() async => throw StateError('setup cannot claim');

  @override
  Future<void> begin({
    required String id,
    required String communityKey,
    required List<String> sharedFiles,
  }) async => throw StateError('setup cannot begin');

  @override
  Future<void> sweepTemporaryCopies() async =>
      throw StateError('setup cannot sweep');
}

final class _Owner extends SharedHistoryRestartChannel {
  _Owner(this.store);
  final SharingRestartRequestStore store;
  final captured = Completer<void>();
  final confirmed = Completer<void>();
  int writes = 0;
  int reads = 0;
  var ref = 'a' * 64;

  @override
  Future<T> withCapture<T>(
    Future<T> Function(NativeSharedHistoryRead) read,
  ) async {
    reads++;
    final result = await read(
      SharedHistoryCapture(
        kind: SharedHistoryEvidenceKind.noPlan,
        sourceRef: ref,
        captureId: '0f8fad5b-d9cb-469f-a165-70867728950e',
        snapshotPath: null,
      ),
    );
    if (!captured.isCompleted) captured.complete();
    return result;
  }

  @override
  Future<bool> confirm(
    SharedHistoryCapture capture,
    SharingRestartRecord request,
  ) async {
    writes++;
    await store.write(request);
    if (!confirmed.isCompleted) confirmed.complete();
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final waitsForStartup in [false, true]) {
    testWidgets(
      waitsForStartup
          ? 'F6 completion rechecks once and an account change invalidates the dialog'
          : 'setup opens with a proposal, cancel writes zero, confirm writes one',
      (tester) async {
        final root = Directory.systemTemp.createTempSync('setup-history');
        addTearDown(() => root.deleteSync(recursive: true));
        final store = SharingRestartRequestStore(noBackupRoot: root.path);
        final owner = _Owner(store);
        final auth = StubAuthService();
        final server = FakeAccountServer(
          status: () => statusJson(consentState: 'none'),
        );
        final gate = CommunityGate(
          config: testAuthConfig(),
          accountClient: server.accountClient(),
          configStatus: () => 'ok',
          appMode: () => 'standalone',
          officialAccountId: () async => 'fixture',
        );
        if (waitsForStartup) {
          gate.publishSharingStartup(SharingStartupPhase.waitingForWorker);
        }
        addTearDown(gate.dispose);
        final service = SharingRestartService(
          android: true,
          native: _Original(),
          requests: store,
          sharedHistory: owner,
          readSharedUpload: (_) async => SharedUploadObligations.idle,
          startupDecision: () => const NotTransferred('same installation'),
          readFacts: () async => const SharingRestartFacts(
            android: true,
            transferBlock: null,
            personalChange: TransferRead.absent,
            communityFile: TransferRead.absent,
            dbIncarnation: RestartFactValue.absent(),
            authorityDbUuid: RestartFactValue.absent(),
            deletionPending: TransferRead.absent,
            officialScopePending: TransferRead.absent,
            unlink: RestartUnlinkCheck.notChecked,
          ),
        );
        await tester.runAsync(() => service.evaluate());
        expect(service.state.value, isNull);
        Future<void> waitFor(Completer<void> done) async {
          await tester.runAsync(() async {
            final elapsed = Stopwatch()..start();
            while (!done.isCompleted &&
                elapsed.elapsed < const Duration(seconds: 5)) {
              await Future<void>.delayed(const Duration(milliseconds: 10));
              await tester.pump();
            }
          });
        }

        await tester.pumpWidget(
          MaterialApp(
            home: SharingSetupScreen(
              auth: auth,
              gate: gate,
              restart: service,
              officialUsername: 'fixture',
            ),
          ),
        );
        if (waitsForStartup) {
          expect(owner.reads, 0);
          expect(find.byKey(const Key('sharingSetupRestart')), findsNothing);
          gate.publishSharingStartup(SharingStartupPhase.ready);
        }
        await waitFor(owner.captured);
        if (waitsForStartup) {
          gate.publishSharingStartup(SharingStartupPhase.ready);
          expect(owner.reads, 1);
        }
        await tester.pump();
        final offer = find.byKey(const Key('sharingSetupRestart'));
        expect(offer, findsOneWidget);
        expect(
          File('${root.path}/sharing-restart/request.json').existsSync(),
          isFalse,
        );
        await tester.tap(offer);
        await tester.tap(offer, warnIfMissed: false);
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsOneWidget);
        expect(
          find.text(
            '공유를 새로 시작할까요? 예전 공유 기록은 따로 보관해요. 휴대폰에 저장한 신고와 사진, 메모는 그대로예요. 다음에 앱을 열면 카카오로 다시 로그인하고 공유할 기기를 확인해 주세요. 다른 휴대폰에서 공유 중이면 이 휴대폰으로 옮길지 다시 물어봐요.',
          ),
          findsOneWidget,
        );
        await tester.tap(find.text('취소'));
        await tester.pumpAndSettle();
        expect(owner.writes, 0);
        await tester.tap(offer);
        await tester.pumpAndSettle();
        if (waitsForStartup) {
          auth.setPhase(CommunityAccountPhase.unconfigured);
          await tester.tap(find.text('새로 시작'));
          await tester.pumpAndSettle();
          expect(owner.writes, 0);
          expect(
            File('${root.path}/sharing-restart/request.json').existsSync(),
            isFalse,
          );
          return;
        }
        await tester.tap(find.text('새로 시작'));
        await waitFor(owner.confirmed);
        await tester.pumpAndSettle();
        expect(owner.writes, 1);
        expect(service.state.value, isA<CommunityRestartPendingRelaunch>());
        expect(offer, findsNothing);
      },
    );
  }
}
