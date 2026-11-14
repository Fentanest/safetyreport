import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_recovery_types.dart';
import 'package:safetyreport/community/campaign/control/control_v2_codec.dart';

const _id = '00000000-0000-4000-8000-000000000003';
Map<String, Object?> _reply({
  String state = 'idle',
  String phase = 'none',
  String reason = 'none',
  String origin = 'none',
}) => {
  'kind': 'controlRecovery',
  'protocol': 2,
  'completionSession': {
    'sessionId': _id,
    'engineId': _id,
    'kind': 'engine',
    'runId': null,
  },
  'state': state,
  'phase': phase,
  'reason': reason,
  'origin': origin,
  'recoveryId': null,
  'candidateEpoch': null,
  'challenge': null,
  'recoveryConsumerOwner': null,
  'sourceCheckId': null,
  'nativeIntake': null,
};
Map<String, Object?> _program(String kind) => {
  'kind': kind,
  'dbUuid': _id,
  'pendingOperationId': null,
  'targetDigest': null,
  'authGeneration': null,
  'targetDbUuid': null,
};

void main() {
  test(
    'frozen recovery wire examples decode without synthetic runtime results',
    () {
      final asset =
          jsonDecode(
                File(
                  'contracts/campaign-control-v2/golden-transitions.json',
                ).readAsStringSync(),
              )
              as Map;
      final examples = asset['recoveryWireExamples'] as List;
      var replies = 0;
      for (final raw in examples) {
        final value = raw as Map;
        if (value['kind'] == 'controlRecovery') {
          expect(ControlRecoveryReply.fromWire(value).toWire(), value);
          replies++;
        } else if (value['kind'] == 'controlRecoverySequence') {
          expect(ControlRecoverySequenceReply.fromWire(value).toWire(), value);
          replies++;
        } else {
          ControlV2Contract.instance.validate(
            'args_recoverControl',
            value['args'],
          );
          final program = (value['args'] as Map)['program'];
          if (program != null) {
            expect(RecoveryProgram.fromWire(program).toWire(), program);
          }
        }
      }
      expect(replies, 2);
    },
  );
  test('iOS deferred is explicit and cannot decode as recovered or idle', () {
    final reply = ControlRecoveryReply.fromWire(
      _reply(
        state: 'deferred',
        phase: 'blocked',
        reason: 'deferred_ios',
        origin: 'deferred_ios',
      ),
    );
    expect(reply.state, ControlRecoveryState.deferred);
    expect(reply.reason, ControlRecoveryReason.deferredIos);
    expect(reply.origin, ControlRecoveryOrigin.deferredIos);
    expect(reply.recoveryId, isNull);
  });
  test('every supported pending phase retains original native-issued IDs', () {
    for (final phase in [
      'preserving',
      'candidate',
      'awaiting_source',
      'awaiting_pending',
      'approving',
    ]) {
      final raw = _reply(
        state: 'recovering',
        phase: phase,
        origin: 'verified_control_only',
      );
      for (final key in [
        'recoveryId',
        'candidateEpoch',
        'challenge',
        'recoveryConsumerOwner',
        'sourceCheckId',
      ]) {
        raw[key] = _id;
      }
      final dto = ControlRecoveryReply.fromWire(raw);
      expect(dto.state, ControlRecoveryState.recovering);
      expect(dto.sourceCheckId, _id);
      expect(dto.recoveryConsumerOwner, _id);
    }
  });
  for (final entry in [
    ('unknown state', {'state': 'maybe'}),
    ('idle cannot own a candidate', {'candidateEpoch': _id}),
    (
      'recovering cannot omit native binding',
      {'state': 'recovering', 'phase': 'awaiting_source'},
    ),
    ('recovered needs approved and its IDs', {'state': 'recovered'}),
    (
      'deferred cannot be a verified recovery',
      {
        'state': 'deferred',
        'phase': 'blocked',
        'reason': 'deferred_ios',
        'origin': 'verified_control_only',
      },
    ),
    (
      'fault cannot conceal a pending identity as success',
      {'state': 'fault', 'phase': 'blocked', 'reason': 'auth_pending'},
    ),
    ('unknown success bool', {'verified': true}),
  ]) {
    test('invalid DTO rejects ${entry.$1}', () {
      expect(
        () => ControlRecoveryReply.fromWire({..._reply(), ...entry.$2}),
        throwsA(isA<ControlV2ProtocolError>()),
      );
    });
  }
  test('DTOs freeze nested input and redact identity in toString', () {
    final source = _reply();
    final dto = ControlRecoveryReply.fromWire(source);
    (source['completionSession'] as Map)['sessionId'] = 'changed';
    expect(dto.sessionId, _id);
    expect(
      () => dto.completionSession['sessionId'] = 'changed',
      throwsUnsupportedError,
    );
    expect(dto.toString(), isNot(contains(_id)));
  });
  test(
    'program bootstrap carries no invented pending target or generation',
    () {
      final raw = _program('bootstrap_only');
      final program = RecoveryProgram.fromWire(raw);
      expect(program.kind, RecoveryProgramKind.bootstrapOnly);
      expect(program.pendingOperationId, isNull);
      expect(program.authGeneration, isNull);
      expect(
        () => RecoveryProgram.fromWire({...raw, 'authGeneration': 1}),
        throwsA(isA<ControlV2ProtocolError>()),
      );
    },
  );
  test('original auth program needs exact op, target and generation', () {
    final raw = {
      ..._program('auth_pending'),
      'pendingOperationId': 'original-op',
      'targetDigest': 'a' * 64,
      'authGeneration': 7,
    };
    final program = RecoveryProgram.fromWire(raw);
    expect(program.pendingOperationId, 'original-op');
    expect(program.authGeneration, 7);
    expect(program.targetDbUuid, isNull);
    expect(program.toString(), isNot(contains('original-op')));
    for (final key in [
      'pendingOperationId',
      'targetDigest',
      'authGeneration',
    ]) {
      expect(
        () => RecoveryProgram.fromWire({...raw, key: null}),
        throwsA(isA<ControlV2ProtocolError>()),
      );
    }
    expect(
      () => RecoveryProgram.fromWire({...raw, 'targetDbUuid': _id}),
      throwsA(isA<ControlV2ProtocolError>()),
    );
  });
  test(
    'DB reset target is a required UUID, never a dataset hash or default',
    () {
      final raw = {
        ..._program('db_reset_existing'),
        'pendingOperationId': 'original-reset',
        'targetDigest': 'a' * 64,
        'targetDbUuid': _id,
      };
      final program = RecoveryProgram.fromWire(raw);
      expect(program.targetDbUuid, _id);
      expect(program.authGeneration, isNull);
      for (final wrong in [null, '', 'a' * 64]) {
        expect(
          () => RecoveryProgram.fromWire({...raw, 'targetDbUuid': wrong}),
          throwsA(isA<ControlV2ProtocolError>()),
        );
      }
    },
  );
  test(
    'sequence absent differs from present zero and key absence is independent',
    () {
      final raw = {
        'kind': 'controlRecoverySequence',
        'state': 'absent',
        'recoveryId': _id,
        'scopeHash': 'b' * 64,
        'current': null,
        'keyState': 'absent',
        'existingKeyId': null,
        'existingPublicKeyJwk': null,
      };
      expect(
        ControlRecoverySequenceReply.fromWire(raw),
        isA<MissingRecoverySequence>(),
      );
      final present = ControlRecoverySequenceReply.fromWire({
        ...raw,
        'state': 'present',
        'current': 0,
      });
      expect(present, isA<ExistingRecoverySequence>());
      expect((present as ExistingRecoverySequence).current, 0);
      final keys =
          jsonDecode(
                File(
                  'contracts/campaign-control-v2/frozen-key-vectors.json',
                ).readAsStringSync(),
              )
              as Map;
      final existingKey = ControlRecoverySequenceReply.fromWire({
        ...raw,
        'keyState': 'present',
        'existingKeyId': keys['canonicalJwkSha256'],
        'existingPublicKeyJwk': keys['publicKeyJwk'],
      });
      expect(existingKey, isA<MissingRecoverySequence>());
      expect(existingKey.keyState, RecoveryKeyState.present);
      expect(existingKey.existingPublicKeyJwk, keys['publicKeyJwk']);
      expect(
        existingKey.toString(),
        isNot(contains(keys['canonicalJwkSha256'] as String)),
      );
      expect(
        () => existingKey.existingPublicKeyJwk!['x'] = 'changed',
        throwsUnsupportedError,
      );
    },
  );
  test(
    'sequence missing or malformed cannot become current zero or a new key',
    () {
      final raw = {
        'kind': 'controlRecoverySequence',
        'state': 'absent',
        'recoveryId': _id,
        'scopeHash': 'b' * 64,
        'current': null,
        'keyState': 'absent',
        'existingKeyId': null,
        'existingPublicKeyJwk': null,
      };
      for (final delta in [
        {'current': 0},
        {'keyState': 'present'},
        {'existingKeyId': 'fake'},
        {'state': 'fault'},
        {'state': 'present', 'current': -1},
        {'state': 'present', 'current': 9007199254740992},
      ]) {
        expect(
          () => ControlRecoverySequenceReply.fromWire({...raw, ...delta}),
          throwsA(isA<ControlV2ProtocolError>()),
        );
      }
    },
  );
  test(
    'native intake is four namespace reads, unknown inspection is never absent',
    () {
      expect(ControlRecoveryReply.fromWire(_reply()).nativeIntake, isNull);
      for (final state in RecoveryIntakeReadStatus.values) {
        final raw = {
          ..._reply(),
          'nativeIntake': {
            'version': 1,
            'reads': {
              for (final key in [
                'nativeValidControlRow',
                'creatorReceipt',
                'activationTrace',
                'currentGenerationTrace',
              ])
                key: state.name,
            },
          },
        };
        final native = ControlRecoveryReply.fromWire(raw).nativeIntake!;
        expect(native.reads, hasLength(4));
        expect(native.reads.values, everyElement(state));
        expect(() => native.reads.clear(), throwsUnsupportedError);
        final changed = Map.of((raw['nativeIntake'] as Map))..remove('reads');
        expect(
          () => NativeRecoveryIntake.fromWire(changed),
          throwsA(isA<ControlV2ProtocolError>()),
        );
      }
      final old = _reply()..remove('nativeIntake');
      expect(
        () => ControlRecoveryReply.fromWire(old),
        throwsA(isA<ControlV2ProtocolError>()),
      );
    },
  );
}
