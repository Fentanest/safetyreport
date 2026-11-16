// CREATION-SCOPE §5 D228/D244/D246 judgment over the frozen read set. Inputs
// are typed readings as their owners would report them; this is NOT the
// actual native fingerprint writer or OWNER inspection (CS21–CS24, CS31–CS34
// actual-host vertical tests wait for the Kotlin legacyRow SHA and OWNER).
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_recovery_types.dart';
import 'package:safetyreport/community/campaign/control/control_v2_codec.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption.dart';
import '../../../support/control_v2_test_native.dart';

const _d = '66666666-6666-4666-8666-666666666666';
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
const _absent = RecoveryIntakeReadStatus.absent;
const _present = RecoveryIntakeReadStatus.present;

NativeRecoveryIntake _native([Map<String, String> over = const {}]) =>
    NativeRecoveryIntake.fromWire({
      'version': 1,
      'reads': {for (final k in _nativeKeys) k: over[k] ?? 'absent'},
    });

OwnerLegacyIntake _owner({
  Map<String, RecoveryIntakeReadStatus> over = const {},
  String? incarnation,
}) => OwnerLegacyIntake(
  reads: {
    for (final k in _ownerKeys)
      k:
          over[k] ??
          (k == 'canonicalUuid' && incarnation != null ? _present : _absent),
  },
  incarnation: incarnation,
);

LegacyTransferEvidence _clean() => const LegacyTransferEvidence(
  judgment: LegacyTransferJudgment.notTransferred,
  quarantine: NoQuarantineManifest(),
);

LegacyTransferEvidence _manifests(
  RecoveryIntakeReadStatus read,
  Set<String> values,
) => LegacyTransferEvidence(
  judgment: LegacyTransferJudgment.notTransferred,
  quarantine: CompleteQuarantineManifests(
    incarnationsRead: read,
    incarnations: values,
  ),
);

LegacyAdoptionJudgment _judge({
  NativeLegacyRow row = NativeLegacyRow.v275NeverBound,
  NativeRecoveryIntake? native,
  OwnerLegacyIntake? owner,
  LegacyTransferEvidence? transfer,
}) => judgeLegacyAdoption(
  legacyRow: row,
  native: native ?? _native(),
  owner: owner ?? _owner(),
  transfer: transfer ?? _clean(),
);

void expectRejected(LegacyAdoptionJudgment j, String source, String status) {
  expect(j, isA<LegacyAdoptionRejected>());
  final r = j as LegacyAdoptionRejected;
  expect((r.source, r.status.name), (source, status));
}

void main() {
  group('accepted routes keep wire kind legacy_empty_exception_D228', () {
    for (final (name, row, incarnation, route) in [
      (
        'F3 empty control file',
        NativeLegacyRow.none,
        null,
        LegacyAdoptionRoute.emptyControlFileD228,
      ),
      (
        'D244 v2.7.5 never-bound row',
        NativeLegacyRow.v275NeverBound,
        null,
        LegacyAdoptionRoute.neverBoundRowD244,
      ),
      (
        'D246 v2.7.5-written incarnation',
        NativeLegacyRow.v275NeverBound,
        _d,
        LegacyAdoptionRoute.neverBoundIncarnationD246,
      ),
    ]) {
      test(name, () {
        final j = _judge(
          row: row,
          owner: _owner(incarnation: incarnation),
        );
        expect(j, isA<LegacyAdoptionAccepted>());
        final a = j as LegacyAdoptionAccepted;
        expect(a.route, route);
        expect(a.wireOrigin.wire, 'legacy_empty_exception_D228');
        expect(a.keptDbUuid, incarnation, reason: 'D246 keeps D, no new UUID');
        // Reported wire: every key absent, incl. D246's canonicalUuid.
        ControlV2Contract.instance.validate('intakeReadSet', a.readSet);
        expect((a.readSet['reads'] as Map).values.toSet(), {'absent'});
      });
    }
  });

  group('CS22/CS32: any single positive trace rejects', () {
    for (final key in _ownerKeys.where((k) => k != 'canonicalUuid')) {
      test('owner $key present', () {
        expectRejected(
          _judge(
            owner: _owner(over: {key: _present}, incarnation: _d),
          ),
          key,
          'present',
        );
      });
    }
    for (final key in _nativeKeys) {
      test('native $key present', () {
        expectRejected(
          _judge(native: _native({key: 'present'})),
          key,
          'present',
        );
      });
    }
  });

  group('CS23/CS34: any read failure rejects, never absent', () {
    for (final key in [..._ownerKeys, ..._nativeKeys]) {
      for (final status in ['unreadable', 'malformed']) {
        test('$key $status', () {
          final j = _ownerKeys.contains(key)
              ? _judge(
                  owner: _owner(
                    over: {key: RecoveryIntakeReadStatus.values.byName(status)},
                  ),
                )
              : _judge(native: _native({key: status}));
          expectRejected(j, key, status);
        });
      }
    }
    test('failure outranks a positive elsewhere (aggregation precedence)', () {
      expectRejected(
        _judge(
          owner: _owner(over: {'sharedJournal': _present}),
          native: _native({'activationTrace': 'unreadable'}),
        ),
        'activationTrace',
        'unreadable',
      );
    });
  });

  group(
    'CS33: incarnation with other lineage (E5: no fingerprint precondition)',
    () {
      test(
        'E5 (D268): incarnation without a legacy-row observation is D246 and keeps D',
        () {
          final j = _judge(
            row: NativeLegacyRow.none,
            owner: _owner(incarnation: _d),
          );
          expect(j, isA<LegacyAdoptionAccepted>());
          final a = j as LegacyAdoptionAccepted;
          expect(a.route, LegacyAdoptionRoute.neverBoundIncarnationD246);
          expect(a.keptDbUuid, _d);
        },
      );
      test(
        'E5 (D268): the manifest incarnation check still applies without a legacy-row observation',
        () {
          expectRejected(
            _judge(
              row: NativeLegacyRow.none,
              owner: _owner(incarnation: _d),
              transfer: _manifests(_present, {_d}),
            ),
            'canonicalUuid',
            'present',
          );
        },
      );
      test('same incarnation recorded in a quarantine manifest', () {
        expectRejected(
          _judge(
            owner: _owner(incarnation: _d),
            transfer: _manifests(_present, {_d}),
          ),
          'canonicalUuid',
          'present',
        );
      });
      for (final status in ['unreadable', 'malformed']) {
        test('manifest incarnations $status cannot be compared', () {
          expectRejected(
            _judge(
              owner: _owner(incarnation: _d),
              transfer: _manifests(
                RecoveryIntakeReadStatus.values.byName(status),
                const {},
              ),
            ),
            'canonicalUuid',
            status,
          );
        });
      }
      test('another manifest incarnation is not this value', () {
        expect(
          _judge(
            owner: _owner(incarnation: _d),
            transfer: _manifests(_present, {
              '77777777-7777-4777-8777-777777777777',
            }),
          ),
          isA<LegacyAdoptionAccepted>(),
        );
      });
      test('quarantined content is not history for D228/D244', () {
        // A complete quarantine (readers exclude its namespace) does not
        // block the routes that carry no incarnation.
        for (final row in NativeLegacyRow.values) {
          expect(
            _judge(row: row, transfer: _manifests(_present, {_d})),
            isA<LegacyAdoptionAccepted>(),
          );
        }
      });
    },
  );

  group('F6 decides before any D228-family judgment', () {
    for (final (judgment, quarantine, block) in [
      (
        LegacyTransferJudgment.transferred,
        const NoQuarantineManifest(),
        LegacyAdoptionBlock.transferred,
      ),
      (
        LegacyTransferJudgment.unresolved,
        const NoQuarantineManifest(),
        LegacyAdoptionBlock.transferUnresolved,
      ),
      (
        LegacyTransferJudgment.notTransferred,
        const QuarantineInProgress(),
        LegacyAdoptionBlock.quarantineInProgress,
      ),
    ]) {
      test('$block', () {
        for (final incarnation in [null, _d]) {
          final j = _judge(
            owner: _owner(incarnation: incarnation),
            transfer: LegacyTransferEvidence(
              judgment: judgment,
              quarantine: quarantine,
            ),
          );
          expect(j, isA<LegacyAdoptionNotApplicable>());
          expect((j as LegacyAdoptionNotApplicable).block, block);
        }
      });
    }
  });

  group('typed inputs cannot be faked from a bool or a partial set', () {
    test('legacyRow comes only from a native status observation', () async {
      final native = ControlV2TestNative()..boundDbUuid = null;
      final status = (await native.invoke('status', {
        'protocol': 2,
      }))!.cast<String, Object?>();
      expect(NativeLegacyRow.fromNativeStatus(status), NativeLegacyRow.none);
      expect(
        NativeLegacyRow.fromNativeStatus({
          ...status,
          'legacyRow': 'v275_never_bound',
        }),
        NativeLegacyRow.v275NeverBound,
      );
      expect(
        () => NativeLegacyRow.fromNativeStatus({...status, 'legacyRow': true}),
        throwsA(isA<ControlV2ProtocolError>()),
      );
    });
    test('owner reads must name all ten keys', () {
      expect(
        () => OwnerLegacyIntake(
          reads: {for (final k in _ownerKeys.skip(1)) k: _absent},
          incarnation: null,
        ),
        throwsA(isA<ControlV2ProtocolError>()),
      );
    });
    test('incarnation value iff canonicalUuid present', () {
      expect(
        () => _owner(over: {'canonicalUuid': _present}),
        throwsA(isA<ControlV2ProtocolError>()),
      );
      expect(
        () => OwnerLegacyIntake(
          reads: {for (final k in _ownerKeys) k: _absent},
          incarnation: _d,
        ),
        throwsA(isA<ControlV2ProtocolError>()),
      );
    });
  });
}
