// E: F6 실제 결과 → LegacyTransferEvidence 어댑터. 입력은 실제 F6 타입
// (TransferDecision.decideTransfer 결과 + TransferEvidence + manifest 기록 wire).
// 손으로 만든 증거만으로 끝내지 않는다: 판정·증거는 typed F6 API로 만든다.
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_recovery_types.dart';
import 'package:safetyreport/community/campaign/control/control_v2_codec.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption.dart';
import 'package:safetyreport/services/legacy_transfer_evidence.dart';
import 'package:safetyreport/services/transfer_intake.dart';

const _files = [
  'databases/community.db',
  'databases/community.db-wal',
  'shared_prefs/community_native_work.xml',
];

const _d = '66666666-6666-4666-8666-666666666666';
const _other = '77777777-7777-4777-8777-777777777777';

TransferEvidence _ev({
  Map<String, TransferRead>? sharedFiles,
  TransferRead sharedPrefsKeys = TransferRead.absent,
  TransferRead control = TransferRead.absent,
  TransferRead record = TransferRead.absent,
  TransferRead sequence = TransferRead.absent,
  TransferRead work = TransferRead.absent,
  TransferLedger ledger = TransferLedger.neverBound,
  TransferRead cRow = TransferRead.absent,
  TransferQuarantineState quarantine = TransferQuarantineState.none,
  String? quarantineId,
  String? quarantinePhase,
  TransferIncarnation incarnation = const TransferIncarnation(
    TransferRead.absent,
    null,
    'noSharedDb',
  ),
}) => TransferEvidence(
  sharedFiles: sharedFiles ?? {for (final f in _files) f: TransferRead.absent},
  sharedPrefsKeys: sharedPrefsKeys,
  nativeControlFamily: control,
  ownerCreationRecord: record,
  attestationSequence: sequence,
  nativeWorkState: work,
  ledger: ledger,
  cRowMismatch: cRow,
  personalAccountChange: TransferRead.absent,
  quarantine: quarantine,
  quarantineId: quarantineId,
  quarantinePhase: quarantinePhase,
  sharedDbIncarnation: incarnation,
);

Map<String, TransferRead> _copied() => {
  for (final f in _files) f: TransferRead.present,
};

/// manifest 기록 wire 1건: 실제 F6 기록 모양 {state,value,reason} 그대로.
Map<String, Object?> _manifestWire(
  String state,
  Object? value,
  String reason,
) => {'state': state, 'value': value, 'reason': reason};

Map<String, Object?> _manifestOf(TransferIncarnation i) =>
    _manifestWire(i.state.name, i.value, i.reason);

const _ownerKeys = [
  'canonicalUuid',
  'personalAccountChangePhase',
  'personalAccountChangePending',
  'sharedJournal',
  'sharedReceipt',
  'sharedContext',
  'sharedAuthAuthority',
  'sharedAccessEvidence',
  'exchangeHistory',
  'recoveryHistory',
];
const _nativeKeys = [
  'nativeValidControlRow',
  'creatorReceipt',
  'activationTrace',
  'currentGenerationTrace',
];

NativeRecoveryIntake _native() => NativeRecoveryIntake.fromWire({
  'version': 1,
  'reads': {for (final k in _nativeKeys) k: 'absent'},
});

OwnerLegacyIntake _owner({String? incarnation}) => OwnerLegacyIntake(
  reads: {
    for (final k in _ownerKeys)
      k: (k == 'canonicalUuid' && incarnation != null)
          ? RecoveryIntakeReadStatus.present
          : RecoveryIntakeReadStatus.absent,
  },
  incarnation: incarnation,
);

LegacyAdoptionJudgment _judge(
  LegacyTransferEvidence t, {
  NativeLegacyRow row = NativeLegacyRow.v275NeverBound,
  String? incarnation,
}) => judgeLegacyAdoption(
  legacyRow: row,
  native: _native(),
  owner: _owner(incarnation: incarnation),
  transfer: t,
);

void main() {
  group('F6 decision → judgment', () {
    test(
      'transferred: issue 151로 복사+decisive absent는 NotTransferred, TransferredIn 어댑터 계약 → NotApplicable(transferred)',
      () {
        final evidence = _ev(sharedFiles: _copied());
        expect(decideTransfer(evidence), isA<NotTransferred>());
        const decision = TransferredIn(
          TransferRoute.decisiveAbsent,
          TransferContent.sharedFiles,
          TransferRead.absent,
        );
        final t = legacyTransferEvidenceFromF6(
          decision: decision,
          evidence: evidence,
          manifestIncarnations: const [],
        );
        expect(t.judgment, LegacyTransferJudgment.transferred);
        final j = _judge(t, incarnation: _d);
        expect(j, isA<LegacyAdoptionNotApplicable>());
        expect(
          (j as LegacyAdoptionNotApplicable).block,
          LegacyAdoptionBlock.transferred,
        );
      },
    );

    test(
      'unresolved: 복사 내용 있으나 decisive 미판정 → NotApplicable(transferUnresolved)',
      () {
        final evidence = _ev(
          sharedFiles: _copied(),
          control: TransferRead.unreadable,
        );
        final decision = decideTransfer(evidence);
        expect(decision, isA<TransferUnresolved>());
        final t = legacyTransferEvidenceFromF6(
          decision: decision,
          evidence: evidence,
          manifestIncarnations: const [],
        );
        expect(t.judgment, LegacyTransferJudgment.unresolved);
        expect(
          (_judge(t) as LegacyAdoptionNotApplicable).block,
          LegacyAdoptionBlock.transferUnresolved,
        );
      },
    );

    test('inProgress: 같은 격리 재개 → NotApplicable(quarantineInProgress)', () {
      final evidence = _ev(
        quarantine: TransferQuarantineState.inProgress,
        quarantineId: 'quarantine-in-progress-id',
        quarantinePhase: 'moving',
      );
      final decision = decideTransfer(evidence);
      expect(decision, isA<TransferResume>());
      final t = legacyTransferEvidenceFromF6(
        decision: decision,
        evidence: evidence,
        manifestIncarnations: const [],
      );
      expect(t.judgment, LegacyTransferJudgment.notTransferred);
      expect(t.quarantine, isA<QuarantineInProgress>());
      expect(
        (_judge(t) as LegacyAdoptionNotApplicable).block,
        LegacyAdoptionBlock.quarantineInProgress,
      );
    });

    test('notTransferred + 격리 없음 → NoQuarantineManifest', () {
      final evidence = _ev();
      final decision = decideTransfer(evidence);
      expect(decision, isA<NotTransferred>());
      final t = legacyTransferEvidenceFromF6(
        decision: decision,
        evidence: evidence,
        manifestIncarnations: const [],
      );
      expect(t.quarantine, isA<NoQuarantineManifest>());
    });
  });

  group('완료 격리 manifest incarnation → D246', () {
    TransferEvidence complete() => _ev(
      quarantine: TransferQuarantineState.complete,
      quarantineId: 'quarantine-complete-id',
    );

    test('같은 값 기록 → 거절', () {
      final evidence = complete();
      expect(decideTransfer(evidence), isA<NotTransferred>());
      final t = legacyTransferEvidenceFromF6(
        decision: decideTransfer(evidence),
        evidence: evidence,
        manifestIncarnations: [
          _manifestOf(
            const TransferIncarnation(TransferRead.present, _d, 'read'),
          ),
        ],
      );
      final q = t.quarantine;
      expect(q, isA<CompleteQuarantineManifests>());
      expect(
        (q as CompleteQuarantineManifests).incarnationsRead,
        RecoveryIntakeReadStatus.present,
      );
      final j = _judge(t, incarnation: _d);
      expect(j, isA<LegacyAdoptionRejected>());
      final r = j as LegacyAdoptionRejected;
      expect(
        (r.source, r.status),
        ('canonicalUuid', RecoveryIntakeReadStatus.present),
      );
    });

    test('다른 값만 기록 → 통과(D246 accepted, D 유지)', () {
      final evidence = complete();
      final t = legacyTransferEvidenceFromF6(
        decision: decideTransfer(evidence),
        evidence: evidence,
        manifestIncarnations: [
          _manifestOf(
            const TransferIncarnation(TransferRead.present, _other, 'read'),
          ),
        ],
      );
      final j = _judge(t, incarnation: _d);
      expect(j, isA<LegacyAdoptionAccepted>());
      expect((j as LegacyAdoptionAccepted).keptDbUuid, _d);
    });

    test('absent 기록(공유 DB 없음) → 막지 않음', () {
      final evidence = complete();
      final t = legacyTransferEvidenceFromF6(
        decision: decideTransfer(evidence),
        evidence: evidence,
        manifestIncarnations: [
          _manifestOf(
            const TransferIncarnation(TransferRead.absent, null, 'noSharedDb'),
          ),
        ],
      );
      expect(
        (t.quarantine as CompleteQuarantineManifests).incarnationsRead,
        RecoveryIntakeReadStatus.absent,
      );
      expect(_judge(t, incarnation: _d), isA<LegacyAdoptionAccepted>());
    });

    test('unreadable 기록 → 대조 불가로 거절', () {
      final evidence = complete();
      final t = legacyTransferEvidenceFromF6(
        decision: decideTransfer(evidence),
        evidence: evidence,
        manifestIncarnations: [
          _manifestOf(
            const TransferIncarnation(TransferRead.unreadable, null, 'read'),
          ),
        ],
      );
      final j = _judge(t, incarnation: _d);
      expect(j, isA<LegacyAdoptionRejected>());
      expect(
        (j as LegacyAdoptionRejected).status,
        RecoveryIntakeReadStatus.unreadable,
      );
    });

    test('전송 실패(manifestFailure) → 대조 불가로 거절, 커뮤니티는 별도', () {
      final evidence = complete();
      final t = legacyTransferEvidenceFromF6(
        decision: decideTransfer(evidence),
        evidence: evidence,
        manifestIncarnations: const [],
        manifestFailure: StateError('transfer_manifest_incarnations'),
      );
      expect(
        (t.quarantine as CompleteQuarantineManifests).incarnationsRead,
        RecoveryIntakeReadStatus.unreadable,
      );
      final j = _judge(t, incarnation: _d);
      expect(j, isA<LegacyAdoptionRejected>());
      expect(
        (j as LegacyAdoptionRejected).status,
        RecoveryIntakeReadStatus.unreadable,
      );
    });

    test('malformed 기록(깨진 wire) → 대조 불가로 거절, absent로 낮추지 않음', () {
      final evidence = complete();
      final t = legacyTransferEvidenceFromF6(
        decision: decideTransfer(evidence),
        evidence: evidence,
        manifestIncarnations: [_manifestWire('present', 'not-a-uuid', 'read')],
      );
      expect(
        (t.quarantine as CompleteQuarantineManifests).incarnationsRead,
        RecoveryIntakeReadStatus.malformed,
      );
      final j = _judge(t, incarnation: _d);
      expect(j, isA<LegacyAdoptionRejected>());
      expect(
        (j as LegacyAdoptionRejected).status,
        RecoveryIntakeReadStatus.malformed,
      );
    });

    test('완료 격리분은 D228/D244 흔적이 아님 (incarnation 없음 → 막지 않음)', () {
      final evidence = complete();
      final t = legacyTransferEvidenceFromF6(
        decision: decideTransfer(evidence),
        evidence: evidence,
        manifestIncarnations: [
          _manifestOf(
            const TransferIncarnation(TransferRead.present, _d, 'read'),
          ),
        ],
      );
      expect(
        _judge(t, row: NativeLegacyRow.none),
        isA<LegacyAdoptionAccepted>(),
      );
      expect(_judge(t), isA<LegacyAdoptionAccepted>());
    });
  });

  group('섞인 입력은 삼키지 않고 던진다', () {
    test('NotTransferred인데 evidence 없음 → throw', () {
      expect(
        () => legacyTransferEvidenceFromF6(
          decision: const NotTransferred('no shared content'),
          evidence: null,
          manifestIncarnations: const [],
        ),
        throwsA(isA<ControlV2ProtocolError>()),
      );
    });

    test('NotTransferred인데 evidence는 inProgress → throw', () {
      final evidence = _ev(
        quarantine: TransferQuarantineState.inProgress,
        quarantineId: 'quarantine-in-progress-id',
        quarantinePhase: 'moving',
      );
      expect(
        () => legacyTransferEvidenceFromF6(
          decision: const NotTransferred('no shared content'),
          evidence: evidence,
          manifestIncarnations: const [],
        ),
        throwsA(isA<ControlV2ProtocolError>()),
      );
    });

    test('격리 없음인데 manifest 목록이 함께 옴 → throw', () {
      final evidence = _ev();
      expect(
        () => legacyTransferEvidenceFromF6(
          decision: decideTransfer(evidence),
          evidence: evidence,
          manifestIncarnations: [
            _manifestOf(
              const TransferIncarnation(TransferRead.present, _d, 'read'),
            ),
          ],
        ),
        throwsA(isA<ControlV2ProtocolError>()),
      );
    });

    test('격리 complete인데 manifest 목록 비어 있음 → throw', () {
      final evidence = _ev(
        quarantine: TransferQuarantineState.complete,
        quarantineId: 'quarantine-complete-id',
      );
      expect(
        () => legacyTransferEvidenceFromF6(
          decision: decideTransfer(evidence),
          evidence: evidence,
          manifestIncarnations: const [],
        ),
        throwsA(isA<ControlV2ProtocolError>()),
      );
    });
  });
}
