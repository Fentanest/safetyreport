// D274 R2: the restart offer and the next-start re-judgment (design v4.5 §1.2·§1.3·§2.3, F-4).
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/sharing_restart_state.dart';
import 'package:safetyreport/services/sharing_restart_judge.dart';
import 'package:safetyreport/services/sharing_restart_native.dart';
import 'package:safetyreport/services/transfer_intake.dart' show TransferRead;

const d = '0f8fad5b-d9cb-469f-a165-70867728950e';
const other = '7c9e6679-7425-40de-944b-e07fc1f90ae7';

SharingRestartFacts facts({
  bool android = true,
  SharingRestartRefusal? transferBlock,
  TransferRead personalChange = TransferRead.absent,
  TransferRead communityFile = TransferRead.present,
  RestartFactValue dbIncarnation = const RestartFactValue.present(d),
  RestartFactValue authority = const RestartFactValue.present(d),
  TransferRead deletionPending = TransferRead.absent,
  TransferRead officialScope = TransferRead.absent,
  RestartUnlinkCheck unlink = RestartUnlinkCheck.linked,
}) => SharingRestartFacts(
  android: android,
  transferBlock: transferBlock,
  personalChange: personalChange,
  communityFile: communityFile,
  dbIncarnation: dbIncarnation,
  authorityDbUuid: authority,
  deletionPending: deletionPending,
  officialScopePending: officialScope,
  unlink: unlink,
);

const target = NativeEligibilityTarget(
  SharingRestartVerdict.damagedAfterRecovery,
);
NativeRestartEligibility inProgress([
  String phase = 'awaiting_source',
  String? bound = d,
]) => NativeEligibilityRecoveryInProgress(phase, bound);

void expectOffered(
  SharingRestartOffer o,
  SharingRestartVerdict v, [
  SharingRestartSourceReason? reason,
]) {
  expect(o, isA<RestartOffered>());
  expect((o as RestartOffered).verdict, v);
  expect(o.sourceReason, reason);
}

void expectNot(SharingRestartOffer o, SharingRestartRefusal r) {
  expect(o, isA<RestartNotOffered>());
  expect((o as RestartNotOffered).reason, r);
}

void expectUnknown(SharingRestartOffer o, SharingRestartRefusal r) {
  expect(o, isA<RestartOfferUnknown>());
  expect((o as RestartOfferUnknown).reason, r);
}

void main() {
  group('offer (§1.2·§1.3)', () {
    test(
      'every native target verdict is offered when no Dart condition blocks',
      () {
        for (final v in SharingRestartVerdict.values.where(
          (v) => v != SharingRestartVerdict.sourceMismatchDuringRecovery,
        )) {
          expectOffered(
            judgeRestartOffer(NativeEligibilityTarget(v), facts()),
            v,
          );
        }
      },
    );

    test(
      'not Android, native unreadable and native not-eligible are never offered',
      () {
        expectNot(
          judgeRestartOffer(target, facts(android: false)),
          SharingRestartRefusal.notAndroid,
        );
        expectUnknown(
          judgeRestartOffer(
            const NativeEligibilityUnreadable(
              SharingRestartRefusal.probeIoFailed,
            ),
            facts(),
          ),
          SharingRestartRefusal.probeIoFailed,
        );
        expectNot(
          judgeRestartOffer(
            const NativeEligibilityNotEligible(SharingRestartRefusal.healthy),
            facts(deletionPending: TransferRead.unreadable),
          ),
          SharingRestartRefusal.healthy,
        );
      },
    );

    test(
      'each Dart condition blocks (unreadable is unknown, never absent)',
      () {
        expectNot(
          judgeRestartOffer(
            target,
            facts(transferBlock: SharingRestartRefusal.transferUnresolved),
          ),
          SharingRestartRefusal.transferUnresolved,
        );
        expectNot(
          judgeRestartOffer(
            target,
            facts(personalChange: TransferRead.present),
          ),
          SharingRestartRefusal.personalAccountChange,
        );
        expectUnknown(
          judgeRestartOffer(
            target,
            facts(personalChange: TransferRead.unreadable),
          ),
          SharingRestartRefusal.personalAccountChange,
        );
        expectNot(
          judgeRestartOffer(target, facts(officialScope: TransferRead.present)),
          SharingRestartRefusal.officialScopePending,
        );
        expectUnknown(
          judgeRestartOffer(
            target,
            facts(officialScope: TransferRead.unreadable),
          ),
          SharingRestartRefusal.officialScopePending,
        );
        expect(
          judgeRestartOffer(
            target,
            facts(deletionPending: TransferRead.present),
          ),
          isA<RestartNeedsDeletionFirst>(),
        );
        expectUnknown(
          judgeRestartOffer(
            target,
            facts(deletionPending: TransferRead.unreadable),
          ),
          SharingRestartRefusal.sharedStoreUnreadable,
        );
        expect(
          judgeRestartOffer(target, facts(unlink: RestartUnlinkCheck.unlinked)),
          isA<RestartNeedsUnlinkHandling>(),
        );
        // Unknown after the retry is offered (총괄 결정 2).
        expectOffered(
          judgeRestartOffer(target, facts(unlink: RestartUnlinkCheck.unknown)),
          SharingRestartVerdict.damagedAfterRecovery,
        );
      },
    );
  });

  test(
    'D309: once the deletion request finishes (marker gone), the next judgment offers',
    () {
      // Before: the deletion marker blocks with the deletion-first state, never an offer.
      expect(
        judgeRestartOffer(target, facts(deletionPending: TransferRead.present)),
        isA<RestartNeedsDeletionFirst>(),
      );
      // After the retry cleared every marker, the same native verdict is offered.
      expectOffered(
        judgeRestartOffer(target, facts()),
        SharingRestartVerdict.damagedAfterRecovery,
      );
    },
  );

  group('source mismatch during recovery (F-4: recomputed facts only)', () {
    const verdict = SharingRestartVerdict.sourceMismatchDuringRecovery;

    test('each of the four facts is offered with its reason', () {
      expectOffered(
        judgeRestartOffer(
          inProgress(),
          facts(
            communityFile: TransferRead.absent,
            dbIncarnation: const RestartFactValue.absent(),
            authority: const RestartFactValue.absent(),
          ),
        ),
        verdict,
        SharingRestartSourceReason.sourceCommunityAbsent,
      );
      expectOffered(
        judgeRestartOffer(
          inProgress(),
          facts(dbIncarnation: const RestartFactValue.absent()),
        ),
        verdict,
        SharingRestartSourceReason.sourceUuidAbsent,
      );
      expectOffered(
        judgeRestartOffer(
          inProgress(),
          facts(authority: const RestartFactValue.present(other)),
        ),
        verdict,
        SharingRestartSourceReason.authScopeInconsistent,
      );
      expectOffered(
        judgeRestartOffer(inProgress('awaiting_source', other), facts()),
        verdict,
        SharingRestartSourceReason.boundIncarnationMismatch,
      );
    });

    test(
      'consistent facts or another plan phase stay recovery in progress',
      () {
        expectNot(
          judgeRestartOffer(inProgress(), facts()),
          SharingRestartRefusal.recoveryInProgress,
        );
        expectNot(
          judgeRestartOffer(inProgress('awaiting_source', null), facts()),
          SharingRestartRefusal.recoveryInProgress,
        );
        for (final phase in restartPlanPhases.difference({'awaiting_source'})) {
          expectNot(
            judgeRestartOffer(
              inProgress(phase),
              facts(communityFile: TransferRead.absent),
            ),
            SharingRestartRefusal.recoveryInProgress,
          );
        }
      },
    );

    test(
      'an unreadable fact is unknown, never a mismatch (mutation guard)',
      () {
        for (final f in [
          facts(communityFile: TransferRead.unreadable),
          facts(dbIncarnation: const RestartFactValue.unreadable()),
          facts(authority: const RestartFactValue.unreadable()),
        ]) {
          expectUnknown(
            judgeRestartOffer(inProgress('awaiting_source', other), f),
            SharingRestartRefusal.sharedStoreUnreadable,
          );
        }
      },
    );
  });

  group('next-start re-judgment', () {
    SharingRestartApply apply(
      SharingRestartVerdict requested,
      NativeRestartEligibility native,
      SharingRestartFacts f, [
      SharingRestartSourceReason? reason,
    ]) => judgeRestartApply(
      requestedVerdict: requested,
      requestedSourceReason: reason,
      native: native,
      facts: f,
    );

    test(
      'still a target → apply; another proven target verdict also applies',
      () {
        expect(
          apply(SharingRestartVerdict.damagedAfterRecovery, target, facts()),
          isA<RestartApply>(),
        );
        expect(
          apply(SharingRestartVerdict.controlRowUnreadable, target, facts()),
          isA<RestartApply>(),
        );
      },
    );

    test('healthy now → now healthy (no stop text)', () {
      expect(
        apply(
          SharingRestartVerdict.resetWithoutWorkflow,
          const NativeEligibilityNotEligible(SharingRestartRefusal.healthy),
          facts(),
        ),
        isA<RestartNowHealthy>(),
      );
    });

    test('source reason must be the same in both starts', () {
      final bound = inProgress('awaiting_source', other);
      expect(
        apply(
          SharingRestartVerdict.sourceMismatchDuringRecovery,
          bound,
          facts(),
          SharingRestartSourceReason.boundIncarnationMismatch,
        ),
        isA<RestartApply>(),
      );
      final changed = apply(
        SharingRestartVerdict.sourceMismatchDuringRecovery,
        bound,
        facts(authority: const RestartFactValue.present(other)),
        SharingRestartSourceReason.boundIncarnationMismatch,
      );
      expect(
        (changed as RestartNotApplied).reason,
        SharingRestartRefusal.sourceReasonChanged,
      );
      final nowTarget = apply(
        SharingRestartVerdict.damagedAfterRecovery,
        bound,
        facts(),
      );
      expect(
        (nowTarget as RestartNotApplied).reason,
        SharingRestartRefusal.sourceReasonChanged,
      );
    });

    test('blocked or unknown → not applied with the reason', () {
      expect(
        (apply(
                  SharingRestartVerdict.damagedAfterRecovery,
                  target,
                  facts(deletionPending: TransferRead.present),
                )
                as RestartNotApplied)
            .reason,
        SharingRestartRefusal.deletionPending,
      );
      expect(
        (apply(
                  SharingRestartVerdict.damagedAfterRecovery,
                  const NativeEligibilityUnreadable(
                    SharingRestartRefusal.journalUnreadable,
                  ),
                  facts(),
                )
                as RestartNotApplied)
            .reason,
        SharingRestartRefusal.journalUnreadable,
      );
    });
  });

  group(
    'R1 blank decision reasons (D274-R1-BLANKS-DECISION, D320): offer 0',
    () {
      Map<String, Object?> reply(
        String verdict,
        String reason, [
        Object? phase,
        Object? bound,
      ]) => {
        'verdict': verdict,
        'reason': reason,
        'planPhase': phase,
        'planBound': bound,
      };

      for (final (verdict, reason, refusal) in const [
        (
          'not_eligible',
          'recovery_pending',
          SharingRestartRefusal.recoveryPending,
        ),
        ('not_eligible', 'archive_orphan', SharingRestartRefusal.archiveOrphan),
        (
          'not_eligible',
          'control_family_lost',
          SharingRestartRefusal.controlFamilyLost,
        ),
        (
          'unreadable',
          'quarantine_manifest_invalid',
          SharingRestartRefusal.quarantineManifestInvalid,
        ),
      ]) {
        test('$verdict:$reason → no offer, same at the next start', () {
          final native = NativeRestartEligibility.fromWire(
            reply(verdict, reason),
          );
          final offer = judgeRestartOffer(native, facts());
          if (verdict == 'unreadable') {
            expectUnknown(offer, refusal);
          } else {
            expectNot(offer, refusal);
          }
          final apply = judgeRestartApply(
            requestedVerdict: SharingRestartVerdict.damagedAfterRecovery,
            requestedSourceReason: null,
            native: native,
            facts: facts(),
          );
          expect((apply as RestartNotApplied).reason, refusal);
        });

        test(
          '$verdict:$reason with a plan phase or bound → malformed reply',
          () {
            for (final bad in [
              reply(verdict, reason, 'awaiting_source'),
              reply(verdict, reason, null, d),
            ]) {
              final r = NativeRestartEligibility.fromWire(bad);
              expect(
                (r as NativeEligibilityUnreadable).reason,
                SharingRestartRefusal.portReplyMalformed,
              );
            }
          },
        );
      }

      test(
        'a reason under the wrong verdict or an unknown reason → malformed',
        () {
          for (final bad in [
            reply('unreadable', 'recovery_pending'),
            reply('not_eligible', 'quarantine_manifest_invalid'),
            reply('not_eligible', 'control_family_gone'),
          ]) {
            expect(
              (NativeRestartEligibility.fromWire(bad)
                      as NativeEligibilityUnreadable)
                  .reason,
              SharingRestartRefusal.portReplyMalformed,
            );
          }
        },
      );
    },
  );

  group('native reply parsing (I0-4)', () {
    Map<String, Object?> reply(
      Object? verdict, [
      Object? reason,
      Object? phase,
      Object? bound,
    ]) => {
      'verdict': verdict,
      'reason': reason,
      'planPhase': phase,
      'planBound': bound,
    };

    test('valid replies', () {
      expect(
        NativeRestartEligibility.fromWire(reply('control_row_unreadable')),
        isA<NativeEligibilityTarget>(),
      );
      final p = NativeRestartEligibility.fromWire(
        reply('not_eligible', 'recovery_in_progress', 'planned', d),
      );
      expect(p, isA<NativeEligibilityRecoveryInProgress>());
      expect((p as NativeEligibilityRecoveryInProgress).planBound, d);
      expect(
        NativeRestartEligibility.fromWire(reply('unreadable', 'port_missing')),
        isA<NativeEligibilityUnreadable>(),
      );
    });

    test('malformed replies are unknown, never a target', () {
      for (final bad in <Object?>[
        null,
        {'verdict': 'unbound_damage'},
        reply('source_mismatch_during_recovery'),
        reply('unbound_damage', 'healthy'),
        reply('not_eligible', 'recovery_in_progress', 'preserving'),
        reply('not_eligible', 'recovery_in_progress', 'approved'),
        reply('not_eligible', 'recovery_in_progress', 'planned', 'x'),
        reply('not_eligible', 'healthy', 'planned'),
        reply('not_eligible', 'probe_io_failed'),
        reply('unreadable', 'healthy'),
        reply('maybe'),
        {...reply('unbound_damage'), 'nativeSourceRefusal': null},
      ]) {
        final r = NativeRestartEligibility.fromWire(bad);
        expect(r, isA<NativeEligibilityUnreadable>(), reason: '$bad');
        expect(
          (r as NativeEligibilityUnreadable).reason,
          SharingRestartRefusal.portReplyMalformed,
        );
      }
    });
  });

  group('sharedHistoryRestartBlock (V4 Step 1 B1-trap 1a)', () {
    test('permits pre-incarnation community.db when authority is absent', () {
      expect(
        sharedHistoryRestartBlock(
          facts(
            communityFile: TransferRead.present,
            dbIncarnation: const RestartFactValue.absent(),
            authority: const RestartFactValue.absent(),
          ),
        ),
        isNull,
      );
      expect(
        sharedHistoryRestartBlock(
          facts(
            communityFile: TransferRead.absent,
            dbIncarnation: const RestartFactValue.absent(),
            authority: const RestartFactValue.absent(),
          ),
        ),
        isNull,
      );
      expect(
        sharedHistoryRestartBlock(
          facts(
            communityFile: TransferRead.present,
            dbIncarnation: const RestartFactValue.present(d),
            authority: const RestartFactValue.absent(),
          ),
        ),
        isNull,
      );
      expect(
        sharedHistoryRestartBlock(
          facts(
            communityFile: TransferRead.present,
            dbIncarnation: const RestartFactValue.present(d),
            authority: const RestartFactValue.present(d),
          ),
        ),
        isNull,
      );
    });

    test('refuses unreadable or contradictory store facts fail-closed', () {
      for (final (label, f) in [
        (
          'dbIncarnation unreadable',
          facts(
            communityFile: TransferRead.present,
            dbIncarnation: const RestartFactValue.unreadable(),
            authority: const RestartFactValue.absent(),
          ),
        ),
        (
          'authorityDbUuid unreadable with absent incarnation',
          facts(
            communityFile: TransferRead.present,
            dbIncarnation: const RestartFactValue.absent(),
            authority: const RestartFactValue.unreadable(),
          ),
        ),
        (
          'authorityDbUuid unreadable with present incarnation',
          facts(
            communityFile: TransferRead.present,
            dbIncarnation: const RestartFactValue.present(d),
            authority: const RestartFactValue.unreadable(),
          ),
        ),
        (
          'contradictory DB: dbIncarnation absent while authority row present',
          facts(
            communityFile: TransferRead.present,
            dbIncarnation: const RestartFactValue.absent(),
            authority: const RestartFactValue.present(d),
          ),
        ),
        (
          'authorityDbUuid differs from dbIncarnation',
          facts(
            communityFile: TransferRead.present,
            dbIncarnation: const RestartFactValue.present(d),
            authority: const RestartFactValue.present(other),
          ),
        ),
        (
          'authorityDbUuid present while communityFile absent',
          facts(
            communityFile: TransferRead.absent,
            dbIncarnation: const RestartFactValue.absent(),
            authority: const RestartFactValue.present(d),
          ),
        ),
      ]) {
        expect(
          sharedHistoryRestartBlock(f),
          SharingRestartRefusal.sharedStoreUnreadable,
          reason: label,
        );
      }
    });
  });
}
