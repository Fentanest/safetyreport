// CREATION-SCOPE §5 adoption gateway ordering (D228/D244/D246, D265). Ports are recording fakes here: the actual
// OWNER/F6/native implementations and the host vertical cases live in their own lanes' tests.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_recovery_types.dart';
import 'package:safetyreport/community/campaign/control/creation_activation.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption_gateway.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import '../../../support/control_v2_test_native.dart';

const _store = '/data/user/0/app/databases/community.db';
const _kept = '66666666-6666-4666-8666-666666666666';
const _minted = '77777777-7777-4777-8777-777777777777';
const _ownerKeys = [
  'canonicalUuid', 'personalAccountChangePhase', 'personalAccountChangePending', 'sharedJournal',
  'sharedReceipt', 'sharedContext', 'sharedAuthAuthority', 'sharedAccessEvidence', 'exchangeHistory',
  'recoveryHistory',
];
const _nativeKeys = ['nativeValidControlRow', 'creatorReceipt', 'activationTrace', 'currentGenerationTrace'];

final class _Native implements NativeLegacyIntakeSource {
  _Native(this.log, [this.over = const {}]);
  final List<String> log;
  final Map<String, String> over;
  NativeRecoveryIntake? returned;
  @override
  Future<NativeRecoveryIntake> read() async {
    log.add('native');
    return returned = NativeRecoveryIntake.fromWire({
      'version': 1,
      'reads': {for (final k in _nativeKeys) k: over[k] ?? 'absent'},
    });
  }
}

final class _Owner implements OwnerLegacyIntakeSource {
  _Owner(this.log, {this.incarnation, this.over = const {}});
  final List<String> log;
  final String? incarnation;
  final Map<String, RecoveryIntakeReadStatus> over;
  OwnerLegacyIntake? returned;
  @override
  Future<OwnerLegacyIntake> read(String logicalStore) async {
    log.add('owner:$logicalStore');
    return returned = OwnerLegacyIntake(
      reads: {
        for (final k in _ownerKeys)
          k: over[k] ??
              (k == 'canonicalUuid' && incarnation != null
                  ? RecoveryIntakeReadStatus.present
                  : RecoveryIntakeReadStatus.absent),
      },
      incarnation: incarnation,
    );
  }
}

final class _Transfer implements LegacyTransferEvidenceSource {
  _Transfer(this.log, [this.judgment = LegacyTransferJudgment.notTransferred]);
  final List<String> log;
  final LegacyTransferJudgment judgment;
  LegacyTransferEvidence? returned;
  @override
  Future<LegacyTransferEvidence> read(String logicalStore) async {
    log.add('transfer:$logicalStore');
    return returned = LegacyTransferEvidence(judgment: judgment, quarantine: const NoQuarantineManifest());
  }
}

final class _Recorder implements LegacyAdoptionRecorder {
  _Recorder(this.log, {this.answer});
  final List<String> log;
  final String? answer;
  LegacyAdoptionAccepted? accepted;
  NativeLegacyRow? legacyRow;
  NativeRecoveryIntake? native;
  OwnerLegacyIntake? owner;
  LegacyTransferEvidence? transfer;
  @override
  Future<String> recordAdoption({
    required String logicalStore,
    required LegacyAdoptionAccepted accepted,
    required NativeLegacyRow legacyRow,
    required NativeRecoveryIntake native,
    required OwnerLegacyIntake owner,
    required LegacyTransferEvidence transfer,
  }) async {
    log.add('record:$logicalStore:${accepted.route.name}');
    this.accepted = accepted;
    this.legacyRow = legacyRow;
    this.native = native;
    this.owner = owner;
    this.transfer = transfer;
    return answer ?? accepted.keptDbUuid ?? _minted;
  }
}

Future<NativeOpening> _status({bool v275 = false, bool bound = false}) async {
  final native = ControlV2TestNative()..boundDbUuid = bound ? _kept : null;
  final status = (await native.invoke('status', {'protocol': 2}))!.cast<String, Object?>();
  return NativeLedgerOpened({...status, if (v275) 'legacyRow': 'v275_never_bound'});
}

const _id = '11111111-1111-4111-8111-111111111111';

/// Native refused ordinary use with BootstrapRequired and observe reports the plan (Kotlin D265 table).
NativeOpening _adoptionRequired({
  String origin = 'none',
  String phase = 'awaiting_source',
}) => NativeAdoptionRequired(
  ControlRecoveryReply.fromWire({
    'kind': 'controlRecovery',
    'protocol': 2,
    'completionSession': {'sessionId': _id, 'engineId': _id, 'kind': 'engine', 'runId': null},
    'state': 'recovering',
    'phase': phase,
    'reason': 'none',
    'origin': origin,
    'recoveryId': _id,
    'candidateEpoch': _id,
    'challenge': _id,
    'recoveryConsumerOwner': _id,
    'sourceCheckId': _id,
    'nativeIntake': {
      'version': 1,
      'reads': {for (final k in _nativeKeys) k: 'absent'},
    },
  }),
);

void main() {
  late List<String> log;
  setUp(() => log = []);

  Future<String> adopt({
    required NativeOpening status,
    _Native? native,
    _Owner? owner,
    _Transfer? transfer,
    _Recorder? recorder,
  }) => adoptLegacyStore(
    opening: status,
    logicalStore: _store,
    native: native ?? _Native(log),
    owner: owner ?? _Owner(log),
    transfer: transfer ?? _Transfer(log),
    recorder: recorder ?? _Recorder(log),
  );

  for (final (name, v275, incarnation, route) in [
    ('D228 empty control file', false, null, LegacyAdoptionRoute.emptyControlFileD228),
    ('D244 v2.7.5 never-bound row', true, null, LegacyAdoptionRoute.neverBoundRowD244),
    ('D246 incarnation written by the failed v2.7.5 bootstrap', true, _kept, LegacyAdoptionRoute.neverBoundIncarnationD246),
  ]) {
    test('$name: original readings first, then OWNER records the route, D returned', () async {
      final recorder = _Recorder(log);
      final native = _Native(log);
      final owner = _Owner(log, incarnation: incarnation);
      final transfer = _Transfer(log);
      final d = await adopt(
        status: await _status(v275: v275),
        native: native,
        owner: owner,
        transfer: transfer,
        recorder: recorder,
      );
      // The recorder gets exactly the readings the judgment was made from (never re-read).
      expect(recorder.legacyRow, v275 ? NativeLegacyRow.v275NeverBound : NativeLegacyRow.none);
      expect(identical(recorder.native, native.returned), isTrue);
      expect(identical(recorder.owner, owner.returned), isTrue);
      expect(identical(recorder.transfer, transfer.returned), isTrue);
      expect(log, ['transfer:$_store', 'owner:$_store', 'native', 'record:$_store:${route.name}'],
          reason: 'every original reading precedes the only adoption change');
      expect(recorder.accepted!.route, route);
      expect(recorder.accepted!.wireOrigin.wire, 'legacy_empty_exception_D228');
      expect(d, incarnation ?? _minted, reason: 'D246 keeps D, others take the recorder D');
    });
  }

  Future<void> refused(Future<String> Function() run, String reason) async {
    await expectLater(
      run(),
      throwsA(isA<CreationActivationRefused>().having((e) => e.reason, 'reason', reason)),
    );
    expect(log.where((e) => e.startsWith('record')), isEmpty, reason: 'nothing recorded');
  }

  test('a positive owner trace: legacy_trace_present, nothing recorded', () async {
    final status = await _status();
    await refused(
      () => adopt(status: status, owner: _Owner(log, over: {'sharedJournal': RecoveryIntakeReadStatus.present})),
      'legacy_trace_present',
    );
  });

  test('an unreadable native read: legacy_read_unreadable, nothing recorded', () async {
    final status = await _status();
    await refused(
      () => adopt(status: status, native: _Native(log, {'activationTrace': 'unreadable'})),
      'legacy_read_unreadable',
    );
  });

  for (final (input, field) in [
    ('native', 'activationTrace'),
    ('owner', 'recoveryHistory'),
  ]) {
    test('malformed $input intake identifies the field without values', () async {
      final previousSink = RuntimeDiagnostics.sink;
      final lines = <String>[];
      RuntimeDiagnostics.sink = lines.add;
      addTearDown(() => RuntimeDiagnostics.sink = previousSink);
      final status = await _status();
      await refused(
        () => adopt(
          status: status,
          native: input == 'native' ? _Native(log, {field: 'malformed'}) : null,
          owner: input == 'owner'
              ? _Owner(log, over: {field: RecoveryIntakeReadStatus.malformed})
              : null,
        ),
        'legacy_read_malformed',
      );
      final record = jsonDecode(lines.single.substring(RuntimeDiagnostics.tag.length + 1)) as Map;
      expect(record['event'], 'bootstrap');
      expect(record['stage'], 'error');
      expect(record['code'], 'legacy_adoption_input_malformed');
      expect(record['target'], 'legacy_input_$input');
      expect(record['phase'], field);
      expect(lines.single, isNot(contains(_store)));
    });
  }

  test('transferred-in files: legacy_transferred, nothing recorded', () async {
    final status = await _status();
    await refused(
      () => adopt(status: status, transfer: _Transfer(log, LegacyTransferJudgment.transferred)),
      'legacy_transferred',
    );
  });

  test('E5 (D268): an incarnation without a legacy-row observation is adopted as D246, D kept', () async {
    final recorder = _Recorder(log);
    final d = await adopt(status: await _status(), owner: _Owner(log, incarnation: _kept), recorder: recorder);
    expect(recorder.accepted!.route, LegacyAdoptionRoute.neverBoundIncarnationD246);
    expect(d, _kept);
  });

  group('E5 (D268): before approval native refuses with BootstrapRequired and observe is the opening', () {
    for (final (name, origin, incarnation, route) in [
      ('empty control file plan', 'none', null, LegacyAdoptionRoute.emptyControlFileD228),
      ('never-bound row plan', 'legacy_empty_exception_D228', null, LegacyAdoptionRoute.neverBoundRowD244),
      ('kept incarnation', 'none', _kept, LegacyAdoptionRoute.neverBoundIncarnationD246),
    ]) {
      test('$name: adopted without status legacyRow, readings first', () async {
        final recorder = _Recorder(log);
        final d = await adopt(
          status: _adoptionRequired(origin: origin),
          owner: _Owner(log, incarnation: incarnation),
          recorder: recorder,
        );
        expect(log, ['transfer:$_store', 'owner:$_store', 'native', 'record:$_store:${route.name}']);
        expect(recorder.accepted!.route, route);
        expect(
          recorder.legacyRow,
          origin == 'none' ? NativeLegacyRow.none : NativeLegacyRow.v275NeverBound,
          reason: 'the observation as given, none included (D268)',
        );
        expect(d, incarnation ?? _minted);
      });
    }

    test('a trace still rejects: nothing recorded', () async {
      await refused(
        () => adopt(
          status: _adoptionRequired(),
          owner: _Owner(log, over: {'sharedReceipt': RecoveryIntakeReadStatus.present}),
        ),
        'legacy_trace_present',
      );
    });

    test('a plan not awaiting the first source step is refused before any reading', () async {
      await refused(
        () => adopt(status: _adoptionRequired(phase: 'awaiting_pending')),
        'legacy_recovery_out_of_phase',
      );
      expect(log, isEmpty);
    });
  });

  test('a bound ledger is never a legacy adoption: nothing is read or recorded', () async {
    await expectLater(
      adopt(status: await _status(bound: true)),
      throwsA(isA<CreationActivationRefused>().having((e) => e.reason, 'reason', 'native_already_bound')),
    );
    expect(log, isEmpty);
  });

  test('D246: a recorder that returns another D is refused (D is kept, never re-minted)', () async {
    await expectLater(
      adopt(
        status: await _status(v275: true),
        owner: _Owner(log, incarnation: _kept),
        recorder: _Recorder(log, answer: _minted),
      ),
      throwsA(isA<CreationActivationRefused>().having((e) => e.reason, 'reason', 'creation_db_mismatch')),
    );
  });
}
