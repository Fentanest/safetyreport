// CREATION-SCOPE §4/§5 CONTROL ordering only. The OWNER port below is a test
// record of transitions, NOT the OWNER private record/guard (not in this tree)
// and not evidence of actual stored files, fsync or native bind; those
// vertical cuts (CS07/CS09/CS18) stay INCOMPLETE until the OWNER port exists.
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/creation_activation.dart';
import '../../../support/control_v2_test_native.dart';

const _op = '11111111-1111-4111-8111-111111111111';
const _db = '22222222-2222-4222-8222-222222222222';
const _cap = 'bootstrap-capability-lease';

final class _Owner implements CreationActivationPort, OwnerCreationGuard {
  _Owner(this.phase, this.sql, this.binding, {this.op = _op, this.db = _db});
  CreationRecordPhase phase;
  CreationSqlPhase sql;
  CreationActivationBinding? binding;
  final String op, db;
  final log = <String>[];
  String? failOn;
  bool frozen = false;

  CreationRecordObservation _seen() => CreationRecordObservation(
    phase: phase,
    sqlPhase: sql,
    binding: binding,
    creationOperationId: op,
    dbUuid: db,
  );
  void _step(String name) {
    expect(frozen, isTrue, reason: '$name outside the original guard');
    log.add(name);
    if (failOn == name) throw StateError('${name}_unconfirmed');
  }

  @override
  Future<OwnerCreationGuard> acquire({
    required String logicalStore,
    required String controlBootstrap,
  }) async {
    expect(frozen, isFalse);
    log.add('acquire:$logicalStore:$controlBootstrap');
    frozen = true;
    return this;
  }

  @override
  Future<CreationRecordObservation> observe() async {
    _step('observe');
    return _seen();
  }

  @override
  Future<CreationRecordObservation> pinActivating(
    CreationActivationBinding value,
  ) async {
    _step('pinActivating');
    phase = CreationRecordPhase.activating;
    binding = value;
    return _seen();
  }

  @override
  Future<CreationRecordObservation> commitSqlActivated() async {
    _step('commitSqlActivated');
    sql = CreationSqlPhase.activated;
    return _seen();
  }

  @override
  Future<CreationRecordObservation> persistExternalActivated() async {
    _step('persistExternalActivated');
    phase = CreationRecordPhase.activated;
    return _seen();
  }

  @override
  Future<void> release() async {
    log.add('release');
    frozen = false;
  }
}

Future<CreationActivationBinding> _binding({String? db}) async {
  final native = ControlV2TestNative()..boundDbUuid = null;
  final status = (await native.invoke('status', {
    'protocol': 2,
  }))!.cast<String, Object?>();
  return NeverBoundLedgerBinding.fromNativeStatus(
    status,
    creationOperationId: _op,
    dbUuid: db ?? _db,
  );
}

void main() {
  late CreationActivationBinding binding;
  setUp(() async => binding = await _binding());

  Future<List<String>> run(_Owner owner, {List<FirstBindActivation>? seen}) =>
      activateThenFirstBind(
        owner: owner,
        logicalStore: 'community.db',
        controlBootstrap: _cap,
        binding: binding,
        firstBind: (activation) async {
          expect(activation.frozen, isTrue);
          expect(owner.frozen, isTrue, reason: 'bind inside the freeze');
          expect(owner.phase, CreationRecordPhase.activated);
          expect(owner.sql, CreationSqlPhase.activated);
          seen?.add(activation);
          owner.log.add('firstBind');
          return owner.log;
        },
      );

  test(
    'published record: ACTIVATING → SQL activated → external ACTIVATED → bind → release',
    () async {
      final owner = _Owner(
        CreationRecordPhase.published,
        CreationSqlPhase.beforeActivated,
        null,
      );
      final seen = <FirstBindActivation>[];
      await run(owner, seen: seen);
      expect(owner.log, [
        'acquire:community.db:$_cap',
        'observe',
        'pinActivating',
        'commitSqlActivated',
        'persistExternalActivated',
        'firstBind',
        'release',
      ]);
      expect(owner.binding, binding);
      expect(seen.single.frozen, isFalse, reason: 'released after the bind');
    },
  );

  group('§5 cuts resume the same record forward', () {
    test('ACTIVATING before SQL activated resumes the SQL step', () async {
      final owner = _Owner(
        CreationRecordPhase.activating,
        CreationSqlPhase.beforeActivated,
        binding,
      );
      await run(owner);
      expect(owner.log.sublist(1), [
        'observe',
        'commitSqlActivated',
        'persistExternalActivated',
        'firstBind',
        'release',
      ]);
    });

    test(
      'SQL activated before external ACTIVATED persists external only',
      () async {
        final owner = _Owner(
          CreationRecordPhase.activating,
          CreationSqlPhase.activated,
          binding,
        );
        await run(owner);
        expect(owner.log.sublist(1), [
          'observe',
          'persistExternalActivated',
          'firstBind',
          'release',
        ]);
      },
    );

    test(
      'ACTIVATED is sticky: bind reply loss re-enters with no transition',
      () async {
        final owner = _Owner(
          CreationRecordPhase.activated,
          CreationSqlPhase.activated,
          binding,
        );
        await run(owner);
        await run(owner);
        expect(owner.log.where((e) => e.contains('Activ')), isEmpty);
        expect(owner.log.where((e) => e == 'firstBind'), hasLength(2));
      },
    );

    test(
      'failed external persist: no bind, released, re-entry resumes',
      () async {
        final owner = _Owner(
          CreationRecordPhase.published,
          CreationSqlPhase.beforeActivated,
          null,
        )..failOn = 'persistExternalActivated';
        await expectLater(run(owner), throwsStateError);
        expect(owner.log, isNot(contains('firstBind')));
        expect(owner.log.last, 'release');
        expect(owner.phase, CreationRecordPhase.activating);
        owner
          ..failOn = null
          ..log.clear();
        await run(owner);
        expect(owner.log.sublist(1), [
          'observe',
          'persistExternalActivated',
          'firstBind',
          'release',
        ]);
      },
    );
  });

  group('refusals never bind and always release', () {
    Future<void> refused(_Owner owner, String reason) async {
      await expectLater(
        run(owner),
        throwsA(
          isA<CreationActivationRefused>().having(
            (e) => e.reason,
            'reason',
            reason,
          ),
        ),
      );
      expect(owner.log, isNot(contains('firstBind')));
      expect(owner.log.last, 'release');
    }

    for (final phase in [
      CreationRecordPhase.prepared,
      CreationRecordPhase.sqlPrepared,
    ]) {
      test('$phase is creation, not activation', () async {
        await refused(
          _Owner(phase, CreationSqlPhase.beforeActivated, null),
          'creation_not_published',
        );
      });
    }

    test('ACTIVATING/ACTIVATED with another binding is not rebound', () async {
      final other = await _binding(db: '33333333-3333-4333-8333-333333333333');
      for (final phase in [
        CreationRecordPhase.activating,
        CreationRecordPhase.activated,
      ]) {
        final owner = _Owner(phase, CreationSqlPhase.activated, other);
        await refused(owner, 'activation_binding_changed');
        expect(owner.log, isNot(contains('pinActivating')));
      }
    });

    test(
      'SQL activated while record is only PUBLISHED: order unknown',
      () async {
        await refused(
          _Owner(
            CreationRecordPhase.published,
            CreationSqlPhase.activated,
            null,
          ),
          'activation_order_unknown',
        );
      },
    );

    test('external ACTIVATED ahead of SQL: order unknown', () async {
      await refused(
        _Owner(
          CreationRecordPhase.activated,
          CreationSqlPhase.beforeActivated,
          binding,
        ),
        'activation_order_unknown',
      );
    });

    test('other creation operation or D is a different record', () async {
      await refused(
        _Owner(
          CreationRecordPhase.published,
          CreationSqlPhase.beforeActivated,
          null,
          op: '44444444-4444-4444-8444-444444444444',
        ),
        'creation_operation_changed',
      );
      await refused(
        _Owner(
          CreationRecordPhase.activated,
          CreationSqlPhase.activated,
          binding,
          db: '55555555-5555-4555-8555-555555555555',
        ),
        'creation_operation_changed',
      );
    });

    test('a bind error is returned unchanged after release', () async {
      final owner = _Owner(
        CreationRecordPhase.activated,
        CreationSqlPhase.activated,
        binding,
      );
      await expectLater(
        activateThenFirstBind<void>(
          owner: owner,
          logicalStore: 'community.db',
          controlBootstrap: _cap,
          binding: binding,
          firstBind: (_) async => throw StateError('native_bind_lost'),
        ),
        throwsA(isA<StateError>()),
      );
      expect(owner.log.last, 'release');
    });
  });

  test('binding comes from a never-bound native status only', () async {
    final native = ControlV2TestNative();
    final bound = (await native.invoke('status', {
      'protocol': 2,
    }))!.cast<String, Object?>();
    expect(
      () => NeverBoundLedgerBinding.fromNativeStatus(
        bound,
        creationOperationId: _op,
        dbUuid: _db,
      ),
      throwsA(isA<CreationActivationRefused>()),
    );
    final value = binding as NeverBoundLedgerBinding;
    expect(value.ledgerEpoch, bound['ledgerEpoch']);
    expect(
      value.toRecordValue().keys,
      {'kind', 'ledgerEpoch', 'creationOperationId', 'dbUuid'},
      reason: 'no capability/session/checkId is persisted',
    );
  });

  group('a persisted binding is read back only in its exact shape', () {
    test('round trip of the native-observed binding', () {
      final value = binding.toRecordValue();
      final read = NeverBoundLedgerBinding.fromRecordValue(value);
      expect(read, binding);
      expect(read.toRecordValue(), value);
    });
    for (final (name, mutate)
        in <(String, Map<String, Object?> Function(Map<String, Object?>))>[
          ('another kind', (v) => {...v, 'kind': 'recovery'}),
          (
            'an extra key (capability is never persisted)',
            (v) => {...v, 'capability': _cap},
          ),
          ('a missing key', (v) => {...v}..remove('dbUuid')),
          ('a non-UUID epoch', (v) => {...v, 'ledgerEpoch': 'epoch-1'}),
          ('a non-string D', (v) => {...v, 'dbUuid': 7}),
        ]) {
      test('$name is creation_malformed', () {
        expect(
          () => NeverBoundLedgerBinding.fromRecordValue(
            mutate(binding.toRecordValue()),
          ),
          throwsA(
            isA<CreationActivationRefused>().having(
              (e) => e.reason,
              'reason',
              'creation_malformed',
            ),
          ),
        );
      });
    }
    test('not a map is creation_malformed', () {
      expect(
        () => NeverBoundLedgerBinding.fromRecordValue('{}'),
        throwsA(isA<CreationActivationRefused>()),
      );
    });
  });
}
