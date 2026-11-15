// CREATION-SCOPE §4 preparation: the gateway's first bind through Opus-dart's `activateThenFirstBind`, with the OWNER
// identity reader REQUIRED. The port/guard fakes implement the CONTROL declarations (OWNER's creation_activation_port.dart
// declares the same names/signatures for those); `_Reader` stands in for `CreationIdentityReader`, a NEW interface OWNER
// has not implemented yet. They are transition recorders, not the actual OWNER files/fsync.
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/bootstrap_first_bind.dart';
import 'package:safetyreport/community/campaign/control/creation_activation.dart';
import '../../support/control_v2_test_native.dart';

const _op = '11111111-1111-4111-8111-111111111111';
const _db = '22222222-2222-4222-8222-222222222222';
const _store = '/data/databases/community.db';

/// A real observationReply from the test native (schema-valid), with boundDbUuid set as needed.
Future<Map<String, Object?>> _status({String? bound}) async {
  final native = ControlV2TestNative()..boundDbUuid = bound;
  return (await native.invoke('status', {
    'protocol': 2,
  }))!.cast<String, Object?>();
}

class _Guard implements OwnerCreationGuard {
  _Guard(this.log);
  final List<String> log;
  var phase = CreationRecordPhase.published;
  var sql = CreationSqlPhase.beforeActivated;
  CreationActivationBinding? binding;
  CreationRecordObservation get _seen => CreationRecordObservation(
    phase: phase,
    sqlPhase: sql,
    binding: binding,
    creationOperationId: _op,
    dbUuid: _db,
  );
  @override
  Future<CreationRecordObservation> observe() async =>
      (log..add('observe'), _seen).$2;
  @override
  Future<CreationRecordObservation> pinActivating(
    CreationActivationBinding b,
  ) async {
    log.add('pinActivating');
    binding = b;
    phase = CreationRecordPhase.activating;
    return _seen;
  }

  @override
  Future<CreationRecordObservation> commitSqlActivated() async {
    log.add('commitSqlActivated');
    sql = CreationSqlPhase.activated;
    return _seen;
  }

  @override
  Future<CreationRecordObservation> persistExternalActivated() async {
    log.add('persistExternalActivated');
    phase = CreationRecordPhase.activated;
    return _seen;
  }

  @override
  Future<void> release() async => log.add('release');
}

class _Port implements CreationActivationPort {
  _Port(this.log);
  final List<String> log;
  late final guard = _Guard(log);
  String? store, bootstrap;
  @override
  Future<OwnerCreationGuard> acquire({
    required String logicalStore,
    required String controlBootstrap,
  }) async {
    log.add('acquire');
    store = logicalStore;
    bootstrap = controlBootstrap;
    return guard;
  }
}

class _Reader implements CreationIdentityReader {
  _Reader(this.read);
  final CreationIdentityRead read;
  @override
  Future<CreationIdentityRead> readCurrent() async => read;
}

void main() {
  late List<String> log;
  late _Port port;
  setUp(() {
    log = [];
    port = _Port(log);
  });
  Future<String> bind(CreationIdentityRead read, {String? bound}) =>
      ActivationFirstBind(owner: port, identity: _Reader(read)).bind<String>(
        capability: 'cap-1',
        dbUuid: _db,
        nativeStatus: () => _status(bound: bound),
        verify: () async => (log..add('verify'), 'Ready').$2,
      );
  const present = CreationIdentityPresent(
    logicalStore: _store,
    creationOperationId: _op,
    dbUuid: _db,
  );

  test(
    'present identity: SQL and external ACTIVATED before the one verify, guard released after',
    () async {
      expect(await bind(present), 'Ready');
      expect(log, [
        'acquire',
        'observe',
        'pinActivating',
        'commitSqlActivated',
        'persistExternalActivated',
        'verify',
        'release',
      ]);
      expect(port.store, _store);
      expect(
        port.bootstrap,
        'cap-1',
        reason:
            'the guard is bound to this operation\'s controlBootstrap lease',
      );
      expect(
        (port.guard.binding as NeverBoundLedgerBinding).ledgerEpoch,
        (await _status())['ledgerEpoch'],
        reason: 'the candidate is the original native ledgerEpoch',
      );
      expect(
        port.guard.binding!.creationOperationId,
        _op,
        reason: 'from the OWNER record, never synthesized',
      );
    },
  );

  for (final (name, read, reason) in <(String, CreationIdentityRead, String)>[
    ('absent', const CreationIdentityAbsent(), 'creation_record_absent'),
    (
      'unreadable',
      CreationIdentityUnreadable(StateError('io')),
      'creation_record_unreadable',
    ),
    (
      'malformed',
      const CreationIdentityMalformed('v1'),
      'creation_record_malformed',
    ),
    (
      'another D',
      const CreationIdentityPresent(
        logicalStore: _store,
        creationOperationId: _op,
        dbUuid: '66666666-6666-4666-8666-666666666666',
      ),
      'creation_db_mismatch',
    ),
  ]) {
    test('$name identity: typed refusal, no guard, no verify', () async {
      await expectLater(
        bind(read),
        throwsA(
          isA<CreationActivationRefused>().having(
            (e) => e.reason,
            'reason',
            reason,
          ),
        ),
      );
      expect(log, isEmpty);
    });
  }

  test(
    'an already bound native ledger is not a first activation: refused before any guard',
    () async {
      await expectLater(
        bind(present, bound: _db),
        throwsA(
          isA<CreationActivationRefused>().having(
            (e) => e.reason,
            'reason',
            'native_already_bound',
          ),
        ),
      );
      expect(log, isEmpty);
    },
  );

  test(
    "today's product strategy is the direct verify only (product path unchanged until integration)",
    () async {
      var verified = 0;
      final out = await const DirectFirstBind().bind<String>(
        capability: 'cap-1',
        dbUuid: _db,
        nativeStatus: () => throw StateError('not read'),
        verify: () async {
          verified++;
          return 'Ready';
        },
      );
      expect((out, verified), ('Ready', 1));
    },
  );
}
