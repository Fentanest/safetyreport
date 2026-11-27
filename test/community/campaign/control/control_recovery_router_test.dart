// D221 RECOVERY-PLAN v2 §2.3/§7.5 (D1): the gateway routes a BootstrapRequired opening by the native plan's
// origin. `legacy_empty_exception_D228` and `none` stay the legacy adoption exactly as before; a
// `verified_control_only` plan goes to the control-only source and never reaches the adoption; any other
// origin is a typed refusal. The control-only notices are the exact contract bodies built from native's IDs.
//
// Native here is a scripted invoker that answers the frozen wire shapes (status → BootstrapRequired error,
// observe → recoveryReply). The Kotlin host vertical runs only after K1a/K1b land (D2).
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/bootstrap_first_bind.dart';
import 'package:safetyreport/community/campaign/control/control_recovery_approval.dart';
import 'package:safetyreport/community/campaign/control/control_recovery_types.dart';
import 'package:safetyreport/community/campaign/control/control_v2_codec.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/creation_activation.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption_gateway.dart';

const _session = '11111111-1111-4111-8111-111111111111';
const _recovery = '22222222-2222-4222-8222-222222222222';
const _epoch = '33333333-3333-4333-8333-333333333333';
const _challenge = '44444444-4444-4444-8444-444444444444';
const _consumer = '55555555-5555-4555-8555-555555555555';
const _check = '66666666-6666-4666-8666-666666666666';
const _revision = '77777777-7777-4777-8777-777777777777';
const _d = '88888888-8888-4888-8888-888888888888';
const _scope =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _nativeKeys = [
  'nativeValidControlRow',
  'creatorReceipt',
  'activationTrace',
  'currentGenerationTrace',
];

Map<String, Object?> _reply({
  String state = 'recovering',
  String phase = 'awaiting_source',
  String origin = 'verified_control_only',
}) {
  final recovering = state == 'recovering';
  return {
    'kind': 'controlRecovery',
    'protocol': 2,
    'completionSession': {
      'sessionId': _session,
      'engineId': _session,
      'kind': 'engine',
      'runId': null,
    },
    'state': state,
    'phase': recovering ? phase : 'none',
    'reason': 'none',
    'origin': recovering ? origin : 'none',
    'recoveryId': recovering ? _recovery : null,
    'candidateEpoch': recovering ? _epoch : null,
    'challenge': recovering ? _challenge : null,
    'recoveryConsumerOwner': recovering ? _consumer : null,
    'sourceCheckId': recovering ? _check : null,
    'nativeIntake': {
      'version': 1,
      'reads': {for (final k in _nativeKeys) k: 'absent'},
    },
  };
}

/// Scripted native: status refuses with BootstrapRequired, recoverControl answers [answers] in order.
final class _Native {
  _Native(this.answers);
  final List<Map<String, Object?>> answers;
  final calls = <(String, Map<String, Object?>)>[];

  Future<Map<Object?, Object?>?> invoke(
    String method,
    Map<String, Object?> args,
  ) async {
    calls.add((method, args));
    if (method == 'status') {
      return {
        'code': 'BootstrapRequired',
        'accepted': false,
        'retryable': false,
      };
    }
    if (method == 'recoverControl') return answers.removeAt(0);
    throw StateError('unexpected native call $method');
  }

  List<String> get actions => [
    for (final (method, args) in calls)
      method == 'recoverControl' ? 'recoverControl:${args['action']}' : method,
  ];
}

final class _NoReads
    implements
        NativeLegacyIntakeSource,
        LegacyAdoptionRecorder,
        CreationIdentityReader {
  final reads = <String>[];
  Never _read(String what) {
    reads.add(what);
    throw StateError('control-only must not read $what');
  }

  @override
  Future<NativeRecoveryIntake> read() => _read('native');
  @override
  Future<CreationIdentityRead> readCurrent() => _read('identity');
  @override
  Future<String> recordAdoption({
    required String logicalStore,
    required LegacyAdoptionAccepted accepted,
    required NativeLegacyRow legacyRow,
    required NativeRecoveryIntake native,
    required OwnerLegacyIntake owner,
    required LegacyTransferEvidence transfer,
  }) => _read('record');
}

ControlRecoverySourceProof _proof([Map<String, Object?>? program]) =>
    ControlRecoverySourceProof.verified(
      program: RecoveryProgram.fromWire(
        program ??
            {
              'kind': 'bootstrap_only',
              'dbUuid': _d,
              'pendingOperationId': null,
              'targetDigest': null,
              'authGeneration': null,
              'targetDbUuid': null,
            },
      ),
      sourceRevision: _revision,
    );

void main() {
  group('openNativeLedger routes BootstrapRequired by the plan origin', () {
    test(
      'verified_control_only → NativeControlRecoveryRequired, observe only',
      () async {
        final native = _Native([_reply()]);
        final opening = await openNativeLedger(
          ControlV2Transport(native.invoke, newNonce: controlV2NewNonce),
        );
        expect(opening, isA<NativeControlRecoveryRequired>());
        final observation =
            (opening as NativeControlRecoveryRequired).observation;
        expect(observation.origin, ControlRecoveryOrigin.verifiedControlOnly);
        expect(observation.sourceCheckId, _check);
        expect(native.actions, ['status', 'recoverControl:observe']);
      },
    );

    for (final origin in ['none', 'legacy_empty_exception_D228']) {
      test('$origin → NativeAdoptionRequired (D228 route unchanged)', () async {
        final native = _Native([_reply(origin: origin)]);
        final opening = await openNativeLedger(
          ControlV2Transport(native.invoke, newNonce: controlV2NewNonce),
        );
        expect(opening, isA<NativeAdoptionRequired>());
        expect(
          (opening as NativeAdoptionRequired).observation.origin.wire,
          origin,
        );
        expect(native.actions, ['status', 'recoverControl:observe']);
      });
    }

    test('origin no Android workflow answers → typed refusal', () {
      // original_creation is the only schema-valid origin besides the three above that a recovering
      // reply can carry on this wire (deferred_ios replies are `deferred`, never `recovering`).
      final observation = ControlRecoveryReply.fromWire(
        _reply(origin: 'original_creation'),
      );
      expect(
        () => nativeOpeningForObservation(observation),
        throwsA(
          isA<CreationActivationRefused>().having(
            (e) => e.reason,
            'reason',
            'recovery_origin_unsupported',
          ),
        ),
      );
    });

    test('BootstrapRequired without a plan stays a protocol error', () async {
      final native = _Native([_reply(state: 'idle')]);
      await expectLater(
        openNativeLedger(
          ControlV2Transport(native.invoke, newNonce: controlV2NewNonce),
        ),
        throwsA(
          isA<ControlV2ProtocolError>().having(
            (e) => e.rule,
            'rule',
            'bootstrap_required_without_plan',
          ),
        ),
      );
    });

    test(
      'NativeControlRecoveryRequired accepts only a recovering control-only reply',
      () {
        for (final raw in [
          _reply(origin: 'none'),
          _reply(origin: 'legacy_empty_exception_D228'),
          _reply(state: 'idle'),
        ]) {
          expect(
            () => NativeControlRecoveryRequired(
              ControlRecoveryReply.fromWire(raw),
            ),
            throwsArgumentError,
          );
        }
      },
    );
  });

  group('a control-only plan never reaches the legacy adoption', () {
    test('adoptLegacyStore refuses before any read or record', () async {
      final ports = _NoReads();
      await expectLater(
        adoptLegacyStore(
          opening: NativeControlRecoveryRequired(
            ControlRecoveryReply.fromWire(_reply()),
          ),
          logicalStore: '/data/community.db',
          native: ports,
          owner: _OwnerPort(ports),
          transfer: _TransferPort(ports),
          recorder: ports,
        ),
        throwsA(
          isA<CreationActivationRefused>().having(
            (e) => e.reason,
            'reason',
            'legacy_recovery_control_only',
          ),
        ),
      );
      expect(ports.reads, isEmpty);
    });

    test(
      'approveHeldLegacyStore observes, refuses, and sends no notice',
      () async {
        final ports = _NoReads();
        final native = _Native([_reply()]);
        await expectLater(
          approveHeldLegacyStore(
            transport: ControlV2Transport(
              native.invoke,
              newNonce: controlV2NewNonce,
            ),
            logicalStore: '/data/community.db',
            scopeRoot: null,
            identity: ports,
            native: ports,
            owner: _OwnerPort(ports),
            transfer: _TransferPort(ports),
            recorder: ports,
            newId: () => _revision,
          ),
          throwsA(
            isA<CreationActivationRefused>().having(
              (e) => e.reason,
              'reason',
              'legacy_recovery_control_only',
            ),
          ),
        );
        expect(ports.reads, isEmpty);
        expect(native.actions, ['recoverControl:observe']);
      },
    );
  });

  group('control-only notices are the exact contract bodies', () {
    test(
      'sourceVerified carries native IDs, the program and kind-only evidence',
      () {
        final args = controlRecoveryArgs(
          step: ControlRecoveryStep.sourceVerified,
          latest: ControlRecoveryReply.fromWire(_reply()),
          proof: _proof(),
        );
        expect(args, {
          'protocol': 2,
          'sessionId': _session,
          'recoveryId': _recovery,
          'challenge': _challenge,
          'action': 'sourceVerified',
          'candidateEpoch': _epoch,
          'sourceCheckId': _check,
          'sourceRevision': _revision,
          'program': {
            'kind': 'bootstrap_only',
            'dbUuid': _d,
            'pendingOperationId': null,
            'targetDigest': null,
            'authGeneration': null,
            'targetDbUuid': null,
          },
          'sourceEvidence': {'kind': 'verified_control_only'},
        });
      },
    );

    test('a notice answers only the phase native is waiting for', () {
      expect(
        () => controlRecoveryArgs(
          step: ControlRecoveryStep.pendingResolved,
          latest: ControlRecoveryReply.fromWire(_reply()),
          proof: _proof(),
        ),
        throwsArgumentError,
      );
      expect(
        () => controlRecoveryArgs(
          step: ControlRecoveryStep.sourceVerified,
          latest: ControlRecoveryReply.fromWire(
            _reply(phase: 'awaiting_pending'),
          ),
          proof: _proof(),
        ),
        throwsArgumentError,
      );
      expect(
        () => controlRecoveryArgs(
          step: ControlRecoveryStep.sourceVerified,
          latest: ControlRecoveryReply.fromWire(
            _reply(origin: 'legacy_empty_exception_D228'),
          ),
          proof: _proof(),
        ),
        throwsArgumentError,
        reason: 'a legacy plan is answered by the adoption evidence only',
      );
    });

    test('auth_pending program passes through unchanged', () {
      final program = {
        'kind': 'auth_pending',
        'dbUuid': _d,
        'pendingOperationId': 'op-1',
        'targetDigest': _scope,
        'authGeneration': 3,
        'targetDbUuid': null,
      };
      final args = controlRecoveryArgs(
        step: ControlRecoveryStep.pendingResolved,
        latest: ControlRecoveryReply.fromWire(
          _reply(phase: 'awaiting_pending'),
        ),
        proof: _proof(program),
      );
      expect(args['program'], program);
      expect(args['action'], 'pendingResolved');
    });

    test('the proof revision must be a UUID', () {
      expect(
        () => ControlRecoverySourceProof.verified(
          program: _proof().program,
          sourceRevision: 'not-a-uuid',
        ),
        throwsA(isA<ControlV2ProtocolError>()),
      );
    });

    test('transport sends the notice and the inspectSequence read', () async {
      final native = _Native([
        _reply(phase: 'awaiting_pending'),
        {
          'kind': 'controlRecoverySequence',
          'state': 'absent',
          'recoveryId': _recovery,
          'scopeHash': _scope,
          'current': null,
          'keyState': 'absent',
          'existingKeyId': null,
          'existingPublicKeyJwk': null,
        },
      ]);
      final transport = ControlV2Transport(
        native.invoke,
        newNonce: controlV2NewNonce,
      );
      final latest = ControlRecoveryReply.fromWire(_reply());
      final applied = await transport.resolveControlRecovery(
        ControlRecoveryStep.sourceVerified,
        latest: latest,
        proof: _proof(),
      );
      expect(applied.phase, ControlRecoveryPhase.awaitingPending);
      final sequence = await transport.inspectSequence(
        latest: latest,
        scopeHash: _scope,
      );
      expect(sequence, isA<MissingRecoverySequence>());
      expect(native.calls.last.$2, {
        'protocol': 2,
        'sessionId': _session,
        'recoveryId': _recovery,
        'challenge': _challenge,
        'action': 'inspectSequence',
        'scopeHash': _scope,
      });
      expect(native.actions, [
        'recoverControl:sourceVerified',
        'recoverControl:inspectSequence',
      ]);
    });
  });
}

final class _OwnerPort implements OwnerLegacyIntakeSource {
  _OwnerPort(this.ports);
  final _NoReads ports;
  @override
  Future<OwnerLegacyIntake> read(String logicalStore) => ports._read('owner');
}

final class _TransferPort implements LegacyTransferEvidenceSource {
  _TransferPort(this.ports);
  final _NoReads ports;
  @override
  Future<LegacyTransferEvidence> read(String logicalStore) =>
      ports._read('transfer');
}
