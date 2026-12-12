import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_recovery_types.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption_intake.dart';
import 'package:safetyreport/community/rebuild/community_rebuild.dart';
import 'package:safetyreport/community/sharing_restart_service.dart';
import 'package:safetyreport/community/sharing_restart_state.dart';
import 'package:safetyreport/services/transfer_intake_runner.dart';

Map<String, Object?> _context([Map<String, Object?> overrides = const {}]) => {
  'id': 1,
  'state': 'inactive',
  'inactive_reason': 'mode_unselected',
  ...overrides,
};

void main() {
  group('legacy context row classification', () {
    test('a neutral singleton row is absent for all three placeholder reasons',
        () {
      for (final reason in [
        'mode_unselected',
        'demo_mode',
        'gate:kakao_required',
      ]) {
        final row = _context({'inactive_reason': reason});
        expect(classifyLegacyContextRow(row), RecoveryIntakeReadStatus.absent);
        expect(isNeutralLegacyContextRow(row), isTrue);
      }
    });

    test('missing required columns are unreadable, never absent', () {
      for (final key in ['id', 'state', 'inactive_reason']) {
        final row = _context()..remove(key);
        expect(
          classifyLegacyContextRow(row),
          RecoveryIntakeReadStatus.unreadable,
        );
        expect(isNeutralLegacyContextRow(row), isFalse);
      }
    });

    test('any identity value or a non-placeholder reason is a trace', () {
      final cases = [
        _context({'id': 2}),
        _context({'state': 'active'}),
        _context({'inactive_reason': 'mode_change'}),
        _context({'contributor_fingerprint': 'f' * 32}),
        _context({'connection_id': 'connection'}),
        _context({'writer_epoch': 0}),
        _context({'dataset_key': 'd' * 64}),
        _context({'verified_at': '2026-01-01T00:00:00Z'}),
      ];
      for (final row in cases) {
        expect(classifyLegacyContextRow(row), RecoveryIntakeReadStatus.present);
        expect(isNeutralLegacyContextRow(row), isFalse);
      }
    });

    test('a nullable identity column from an older schema stays neutral when '
        'the column is absent', () {
      final row = _context()..remove('consent_text_sha256');
      expect(classifyLegacyContextRow(row), RecoveryIntakeReadStatus.absent);
    });
  });

  test('intake table read failures distinguish a lost base table from a '
      'never-created lazy table', () {
    final noTable = StateError('no such table: source_journal');
    expect(
      classifyIntakeTableReadError(noTable, base: true),
      RecoveryIntakeReadStatus.malformed,
    );
    expect(
      classifyIntakeTableReadError(noTable, base: false),
      RecoveryIntakeReadStatus.absent,
    );
    final unreadable = StateError('database is locked');
    expect(
      classifyIntakeTableReadError(unreadable, base: true),
      RecoveryIntakeReadStatus.unreadable,
    );
    expect(
      classifyIntakeTableReadError(unreadable, base: false),
      RecoveryIntakeReadStatus.unreadable,
    );
  });

  test('rebuild state machine names and terminal sets are pinned', () {
    expect(RebuildStates.required, 'required');
    expect(RebuildStates.prerequisitesRequired, 'prerequisites_required');
    expect(RebuildStates.waitingRetry, 'waiting_retry');
    expect(RebuildStates.awaitingConfirmation, 'awaiting_confirmation');
    expect(RebuildStates.preparingBackup, 'preparing_backup');
    expect(RebuildStates.running, 'running');
    expect(RebuildStates.validating, 'validating');
    expect(RebuildStates.committing, 'committing');
    expect(RebuildStates.completed, 'completed');
    expect(RebuildStates.completedWithGaps, 'completed_with_gaps');
    expect(RebuildStates.paused, 'paused');
    expect(RebuildStates.failed, 'failed');
    expect(RebuildStates.terminalOk, {'completed', 'completed_with_gaps'});
    expect(RebuildStates.inactiveTerminal, {
      'completed',
      'completed_with_gaps',
      'abandoned',
    });
    expect(communityRebuildRequiredVersion, 'source-rebuild-2026-10-11.1');
    expect(communityRebuildFreshInstallBaseline, 'fresh_install');
    expect(communityRebuildPcImportBaseline, 'pc_import_current');
    expect(communityRebuildFullResyncBaseline, 'full_resync_carry');
  });

  test('every rebuild backup failure has its approved user message', () {
    const messages = {
      RebuildBackupFailureKind.storageFull:
          '휴대폰 저장공간이 부족해 백업을 만들지 못했어요. 공간을 확보한 뒤 다시 시도해 주세요.',
      RebuildBackupFailureKind.inUse:
          '다른 작업이 자료를 사용 중이라 백업을 만들지 못했어요. 그 작업이 끝난 뒤 다시 시도해 주세요.',
      RebuildBackupFailureKind.readWrite:
          '신고 내용을 읽거나 백업에 저장하지 못해 시작하지 않았어요. 다시 시도해도 같으면 오류 내용과 함께 문의해 주세요.',
      RebuildBackupFailureKind.validation:
          '백업을 제대로 확인하지 못해 시작하지 않았어요. 기존 자료와 백업은 그대로 두었어요. 다시 시도해도 같으면 오류 내용과 함께 문의해 주세요.',
      RebuildBackupFailureKind.sourceUnavailable:
          '백업할 신고 내용을 확인하지 못해 시작하지 않았어요. 다시 확인해 주세요. 계속 같으면 오류 내용과 함께 문의해 주세요.',
      RebuildBackupFailureKind.unknown:
          '백업을 만들지 못해 다시 불러오기를 시작하지 않았어요. 기존 신고는 그대로예요. 다시 시도해도 같으면 오류 내용과 함께 문의해 주세요.',
    };
    for (final entry in messages.entries) {
      expect(rebuildBackupFailureMessage(entry.key), entry.value);
    }
  });

  group('sharing restart startup state', () {
    test('absent, applied and healthy-not-applied steps show nothing', () {
      expect(SharingRestartService.startupState(const RestartStepNone()), isNull);
      expect(
        SharingRestartService.startupState(const RestartStepApplied()),
        isNull,
      );
      expect(
        SharingRestartService.startupState(
          const RestartStepNotApplied(null),
        ),
        isNull,
      );
      final healthy = SharingRestartService.startupState(
        const RestartStepNotApplied(SharingRestartRefusal.healthy),
      );
      expect(healthy, isA<CommunityRestartNotApplied>());
      expect(
        (healthy! as CommunityRestartNotApplied).reason,
        SharingRestartRefusal.healthy,
      );
      expect(
        SharingRestartService.startupState(
          const RestartStepNotApplied(SharingRestartRefusal.kakaoUnlinked),
        ),
        isNull,
      );
    });

    test('a not-applied refusal and the failure ladder keep their order', () {
      final refused = SharingRestartService.startupState(
        const RestartStepNotApplied(SharingRestartRefusal.recoveryInProgress),
      );
      expect(refused, isA<CommunityRestartNotApplied>());
      expect(
        (refused! as CommunityRestartNotApplied).reason,
        SharingRestartRefusal.recoveryInProgress,
      );

      expect(
        SharingRestartService.startupState(
          const RestartStepFailed(
            SharingRestartStepFailure(
              SharingRestartStepFailure.requestUnreadable,
            ),
          ),
        ),
        isA<CommunityRestartRequestUnreadable>(),
      );
      expect(
        SharingRestartService.startupState(
          const RestartStepFailed(
            SharingRestartStepFailure(SharingRestartStepFailure.stepFailed),
            failedStarts: 1,
          ),
        ),
        isA<CommunityRestartPendingRelaunch>(),
      );
      expect(
        SharingRestartService.startupState(
          const RestartStepFailed(
            SharingRestartStepFailure(SharingRestartStepFailure.stepFailed),
          ),
        ),
        isA<CommunityRestartRepeatedFailure>(),
      );
      expect(
        SharingRestartService.startupState(
          const RestartStepFailed(
            SharingRestartStepFailure(SharingRestartStepFailure.claimRefused),
            failedStarts: 2,
          ),
        ),
        isA<CommunityRestartRepeatedFailure>(),
      );
    });
  });
}
