// D221 RECOVERY-PLAN v2 §1.3/§1.4 (D1): the control-only private source over a REAL community store
// (CommunityStore.open), a real personal DB and the real raw secure/prefs readers. Native is a scripted
// invoker answering the frozen recoveryReply/recoverySequenceReply shapes; the lease runner records which
// checkId each validation ran under. Expected values never enter the source: each refusal case changes one
// actual record from the healthy fixture, whose own approval is asserted first.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pointycastle/asn1.dart';
import 'package:pointycastle/export.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:safetyreport/community/auth/recovery/control_recovery_program_record.dart';
import 'package:safetyreport/community/auth/recovery/control_recovery_source.dart';
import 'package:safetyreport/community/auth/recovery/recovery_source_io_scope.dart';
import 'package:safetyreport/community/campaign/control/control_recovery_types.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/creation_scope_record.dart';
import 'package:safetyreport/community/installation_identity_port.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../v3/upload_test.dart' as production;

const _session = '11111111-1111-4111-8111-111111111111';
const _recovery = '22222222-2222-4222-8222-222222222222';
const _epoch = '33333333-3333-4333-8333-333333333333';
const _challenge1 = '44444444-4444-4444-8444-444444444444';
const _challenge2 = '44444444-4444-4444-8444-444444444445';
const _consumer = '55555555-5555-4555-8555-555555555555';
const _check1 = '66666666-6666-4666-8666-666666666661';
const _check2 = '66666666-6666-4666-8666-666666666662';
const _install = '99999999-9999-4999-8999-999999999999';
const _nativeKeys = [
  'nativeValidControlRow',
  'creatorReceipt',
  'activationTrace',
  'currentGenerationTrace',
];

Map<String, Object?> _reply({
  String state = 'recovering',
  String phase = 'awaiting_source',
  String challenge = _challenge1,
  String check = _check1,
  String reason = 'none',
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
    'phase': phase,
    'reason': reason,
    'origin': 'verified_control_only',
    'recoveryId': _recovery,
    'candidateEpoch': _epoch,
    'challenge': recovering ? challenge : null,
    'recoveryConsumerOwner': recovering ? _consumer : null,
    'sourceCheckId': recovering ? check : null,
    'nativeIntake': {
      'version': 1,
      'reads': {for (final k in _nativeKeys) k: 'absent'},
    },
  };
}

/// Scripted native: sourceVerified → awaiting_pending (next challenge/check), pendingResolved → approved.
final class _Native {
  final notices = <Map<String, Object?>>[];
  final inspections = <String>[];
  Map<String, Object?> Function(Map<String, Object?> args)? onPending;
  Future<Map<String, Object?>> Function(String scopeHash)? sequence;
  Future<void> Function(Map<String, Object?> args)? onSourceVerified;

  Future<Map<Object?, Object?>?> invoke(
    String method,
    Map<String, Object?> args,
  ) async {
    if (method != 'recoverControl') throw StateError('unexpected $method');
    switch (args['action']) {
      case 'inspectSequence':
        inspections.add(args['scopeHash'] as String);
        final read = sequence;
        if (read == null) throw StateError('no frozen scope in this fixture');
        return read(args['scopeHash'] as String);
      case 'sourceVerified':
        notices.add(args);
        await onSourceVerified?.call(args);
        return _reply(
          phase: 'awaiting_pending',
          challenge: _challenge2,
          check: _check2,
        );
      case 'pendingResolved':
        notices.add(args);
        return onPending?.call(args) ??
            _reply(state: 'recovered', phase: 'approved');
    }
    throw StateError('unexpected action ${args['action']}');
  }
}

/// The app-support root the account-recovery artifact reader lists (file.exchange).
final class _SupportPaths extends PathProviderPlatform
    with MockPlatformInterfaceMixin {
  _SupportPaths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async {
    await _duringInspection?.call();
    return root;
  }
}

/// Runs inside the original-source inspection after it read D: the inspection reads the community meta (D) first
/// and lists the account-recovery artifacts under the app-support root afterwards (file.exchange).
Future<void> Function()? _duringInspection;

final class _Continuation implements ControlRecoveryContinuation {
  final resumed = <(String, String?)>[];
  String? waiting;
  Future<void> Function()? during;
  @override
  Future<String?> resume({
    required RecoveryProgram program,
    required ControlRecoveryReply applied,
  }) async {
    resumed.add((program.kind.wire, applied.sourceCheckId));
    await during?.call();
    return waiting;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late String scopeRoot;
  late String communityPath;
  late _Native native;
  late _Continuation continuation;
  late List<String> leases;

  late PathProviderPlatform previousPaths;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('sr_d221_source_');
    await databaseFactory.setDatabasesPath(dir.path);
    scopeRoot = (await Directory('${dir.path}/iso-scope').create()).path;
    previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _SupportPaths(
      (await Directory('${dir.path}/support').create()).path,
    );
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    LocalDbService.currentKakaoId = () async => '910001';
    await LocalDbService.closeDb();
    final personal = await LocalDbService.db;
    await personal.insert('sync_meta', {
      'key': LocalDbService.kakaoMemberMetaKey,
      'value': '910001',
    });
    await LocalDbService.closeDb();
    final previousGenesis = InstallationIdentityPort.genesisReadForTest;
    addTearDown(() => InstallationIdentityPort.genesisReadForTest = previousGenesis);
    InstallationIdentityPort.genesisReadForTest =
        () async => const InstallationIdentityRead.present(_install);
    communityPath = '${dir.path}/community.db';
    await CommunityStore.open(
      path: communityPath,
      factory: databaseFactoryFfi,
      scopeRoot: scopeRoot,
    );
    await CommunityStore.closeForTest(communityPath);
    native = _Native();
    continuation = _Continuation();
    leases = [];
    _duringInspection = null;
    RecoverySourceIoScope.debugRunner = <T>(checkId, path, body) {
      expect(path, communityPath);
      leases.add(checkId);
      return body();
    };
  });

  tearDown(() async {
    RecoverySourceIoScope.debugRunner = null;
    PathProviderPlatform.instance = previousPaths;
    await LocalDbService.closeDb();
    await dir.delete(recursive: true);
  });

  ControlRecoverySource source() => ControlRecoverySource(
    transport: ControlV2Transport(native.invoke, newNonce: controlV2NewNonce),
    communityPath: communityPath,
    continuation: continuation,
    scopeRoot: scopeRoot,
    installPort: () async => const InstallationIdentityRead.present(_install),
  );

  Future<ControlRecoveryOutcome> run([Map<String, Object?>? observed]) =>
      source().run(ControlRecoveryReply.fromWire(observed ?? _reply()));

  Future<T> withCommunity<T>(Future<T> Function(Database db) body) async {
    final db = await databaseFactoryFfi.openDatabase(communityPath);
    try {
      return await body(db);
    } finally {
      await db.close();
    }
  }

  Future<String> dbIncarnation() => withCommunity(
    (db) async =>
        (await db.query(
              'meta',
              where: 'key=?',
              whereArgs: ['db_incarnation'],
            )).single['value']
            as String,
  );

  Future<void> seedAuthority({
    required String phase,
    String? pending,
    String? kind,
    String? descriptor,
    int generation = 4,
  }) async {
    final d = await dbIncarnation();
    await withCommunity((db) async {
      await db.execute('''CREATE TABLE IF NOT EXISTS auth_authority(
        id INTEGER PRIMARY KEY CHECK(id=1),format_version INTEGER NOT NULL,
        db_incarnation TEXT NOT NULL,auth_generation INTEGER NOT NULL,
        phase TEXT NOT NULL,owner_id TEXT,login_instance TEXT,
        pending_op_id TEXT,transition_kind TEXT,target_descriptor TEXT,
        last_completed_op_id TEXT,last_completed_descriptor TEXT,
        last_completed_generation INTEGER,last_completed_phase TEXT)''');
      await db.insert('auth_authority', {
        'id': 1,
        'format_version': 1,
        'db_incarnation': d,
        'auth_generation': generation,
        'phase': phase,
        'owner_id': phase == 'logged_out' ? null : 'owner-1',
        'login_instance': phase == 'logged_out' ? null : 'login-1',
        'pending_op_id': pending,
        'transition_kind': kind,
        'target_descriptor': descriptor,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    });
  }

  String loginDescriptor() => jsonEncode({
    'v': 1,
    'kind': 'login',
    'phase': 'stable',
    'owner': 'owner-2',
    'login': 'login-2',
    'scope': null,
  });

  group('healthy original source', () {
    test(
      'bootstrap_only: verify → sourceVerified → continuation → re-verify → pendingResolved',
      () async {
        final d = await dbIncarnation();
        final outcome = await run();
        expect(outcome, isA<ControlRecoveryApproved>());
        expect(leases, [
          _check1,
          _check2,
        ], reason: 'each step under its own checkId lease');
        expect(native.notices.map((n) => n['action']), [
          'sourceVerified',
          'pendingResolved',
        ]);
        final first = native.notices.first;
        expect(first['sourceCheckId'], _check1);
        expect(first['challenge'], _challenge1);
        expect(first['sourceEvidence'], {'kind': 'verified_control_only'});
        expect(first['program'], {
          'kind': 'bootstrap_only',
          'dbUuid': d,
          'pendingOperationId': null,
          'targetDigest': null,
          'authGeneration': null,
          'targetDbUuid': null,
        });
        final last = native.notices.last;
        expect(last['sourceCheckId'], _check2);
        expect(last['challenge'], _challenge2);
        expect(last['program'], first['program']);
        expect(
          last['sourceRevision'],
          isNot(first['sourceRevision']),
          reason: 'one revision per validation run',
        );
        expect(continuation.resumed, [('bootstrap_only', _check2)]);
        expect(await dbIncarnation(), d, reason: 'the source never writes D');
      },
    );

    test('stable authority is still bootstrap_only (no pending)', () async {
      await seedAuthority(phase: 'stable');
      expect(await run(), isA<ControlRecoveryApproved>());
      expect(
        (native.notices.first['program'] as Map)['kind'],
        'bootstrap_only',
      );
    });

    test(
      'original auth pending → auth_pending with the original op/target/generation',
      () async {
        final descriptor = loginDescriptor();
        await seedAuthority(
          phase: 'transitioning',
          pending: 'op-original-1',
          kind: 'login',
          descriptor: descriptor,
          generation: 9,
        );
        expect(await run(), isA<ControlRecoveryApproved>());
        final program = native.notices.first['program'] as Map;
        expect(program['kind'], 'auth_pending');
        expect(program['pendingOperationId'], 'op-original-1');
        expect(program['authGeneration'], 9);
        expect(
          program['targetDigest'],
          controlRecoveryTargetDigest(descriptor),
        );
        expect(program['targetDbUuid'], isNull);
        expect(continuation.resumed.single.$1, 'auth_pending');
      },
    );

    test(
      'awaiting_pending (same process, new binding) with this recovery\'s record: validate, no sourceVerified',
      () async {
        await ControlRecoveryProgramRecord(
          communityPath: communityPath,
          scopeRoot: scopeRoot,
        ).write(
          recoveryId: _recovery,
          candidateEpoch: _epoch,
          program: RecoveryProgram.fromWire({
            'kind': 'bootstrap_only',
            'dbUuid': await dbIncarnation(),
            'pendingOperationId': null,
            'targetDigest': null,
            'authGeneration': null,
            'targetDbUuid': null,
          }),
        );
        final outcome = await run(
          _reply(
            phase: 'awaiting_pending',
            challenge: _challenge2,
            check: _check2,
          ),
        );
        expect(outcome, isA<ControlRecoveryApproved>());
        expect(native.notices.map((n) => n['action']), ['pendingResolved']);
        expect(leases, [_check2, _check2]);
        expect(continuation.resumed.single.$1, 'bootstrap_only');
      },
    );

    test(
      'awaiting_pending without a record is a lost record: typed failure, no notice',
      () async {
        final outcome = await run(
          _reply(
            phase: 'awaiting_pending',
            challenge: _challenge2,
            check: _check2,
          ),
        );
        expect(
          outcome,
          isA<ControlRecoveryRefused>().having(
            (r) => r.reason,
            'reason',
            'recovery_record_absent',
          ),
        );
        expect(native.notices, isEmpty);
        expect(continuation.resumed, isEmpty);
      },
    );

    test('a waiting original obligation sends no pendingResolved', () async {
      continuation.waiting = 'official_scope_pending';
      final outcome = await run();
      expect(
        outcome,
        isA<ControlRecoveryWaiting>().having(
          (w) => w.reason,
          'reason',
          'official_scope_pending',
        ),
      );
      expect(native.notices.map((n) => n['action']), ['sourceVerified']);
    });

    test(
      'native fault on pendingResolved is a refusal with the native reason',
      () async {
        native.onPending = (_) =>
            _reply(state: 'fault', phase: 'blocked', reason: 'source_changed');
        final outcome = await run();
        expect(
          outcome,
          isA<ControlRecoveryRefused>().having(
            (r) => r.reason,
            'reason',
            'native_source_changed',
          ),
        );
      },
    );

    test(
      'phases this run does not answer are waiting, never a notice',
      () async {
        for (final phase in ['preserving', 'candidate', 'approving']) {
          expect(
            await run(_reply(phase: phase)),
            isA<ControlRecoveryWaiting>(),
          );
        }
        expect(native.notices, isEmpty);
        expect(leases, isEmpty);
      },
    );
  });

  group('unverifiable original source → no notice', () {
    Future<void> expectRefused(String reason) async {
      final outcome = await run();
      expect(
        outcome,
        isA<ControlRecoveryRefused>().having((r) => r.reason, 'reason', reason),
      );
      expect(native.notices, isEmpty, reason: 'no sourceVerified');
      expect(continuation.resumed, isEmpty);
    }

    test('community file absent', () async {
      File(communityPath).deleteSync();
      await expectRefused('source_community_absent');
    });

    test('community file unreadable (not a database)', () async {
      File(communityPath).writeAsStringSync('not a database');
      await expectRefused('source_unreadable');
    });

    test('D missing is never minted (uuid_missing)', () async {
      await withCommunity(
        (db) =>
            db.delete('meta', where: 'key=?', whereArgs: ['db_incarnation']),
      );
      await expectRefused('source_uuid_absent');
    });

    test('D empty value is unreadable, not absent', () async {
      await withCommunity(
        (db) => db.update(
          'meta',
          {'value': ''},
          where: 'key=?',
          whereArgs: ['db_incarnation'],
        ),
      );
      await expectRefused('source_unreadable');
    });

    test('invalid auth row (auth_invalid)', () async {
      await seedAuthority(phase: 'stable');
      await withCommunity(
        (db) => db.update('auth_authority', {'format_version': 2}),
      );
      final outcome = await run();
      expect(
        outcome,
        isA<ControlRecoveryRefused>().having(
          (r) => r.reason,
          'reason',
          'auth_unreadable',
        ),
      );
      expect(native.notices, isEmpty);
    });

    test('auth row bound to another D', () async {
      await seedAuthority(phase: 'stable');
      await withCommunity(
        (db) => db.update('auth_authority', {
          'db_incarnation': '12121212-1212-4121-8121-121212121212',
        }),
      );
      final outcome = await run();
      expect(
        outcome,
        isA<ControlRecoveryRefused>().having(
          (r) => r.reason,
          'reason',
          'auth_scope_inconsistent',
        ),
      );
      expect(native.notices, isEmpty);
    });

    test(
      'preparation receipt without an authority row (authority_required_but_absent)',
      () async {
        final d = await dbIncarnation();
        await withCommunity((db) async {
          await db.execute(
            '''CREATE TABLE IF NOT EXISTS auth_transition_preparation(
            id INTEGER PRIMARY KEY CHECK(id=1),producer_version INTEGER NOT NULL,
            db_incarnation TEXT NOT NULL,auth_generation INTEGER NOT NULL,
            operation_id TEXT NOT NULL,descriptor TEXT NOT NULL)''',
          );
          await db.insert('auth_transition_preparation', {
            'id': 1,
            'producer_version': 1,
            'db_incarnation': d,
            'auth_generation': 4,
            'operation_id': 'op-prepared',
            'descriptor': loginDescriptor(),
          });
        });
        await expectRefused('authority_required_but_absent');
      },
    );

    test('unsupported original pending is never replaced', () async {
      await seedAuthority(
        phase: 'transitioning',
        pending: 'op-1',
        kind: 'login',
        descriptor: jsonEncode({'v': 1, 'kind': 'future_kind'}),
      );
      await expectRefused('auth_pending_unsupported');
    });

    test('in-progress personal account change', () async {
      final personal = await LocalDbService.db;
      await personal.insert('sync_meta', {
        'key': LocalDbService.officialChangePendingKey,
        'value': 'true',
      });
      await LocalDbService.closeDb();
      await expectRefused('personal_change_pending');
    });

    test('malformed personal phase is malformed, not absent', () async {
      final personal = await LocalDbService.db;
      await personal.insert('sync_meta', {
        'key': LocalDbService.officialChangePhaseKey,
        'value': '{"v":1,"stage":',
      });
      await LocalDbService.closeDb();
      await expectRefused('source_malformed');
    });

    test('personal DB exchange in progress', () async {
      final personal = await LocalDbService.getDbPath();
      File('$personal.exchange.json').writeAsStringSync('{}');
      await expectRefused('exchange_in_progress');
    });

    test(
      'unknown retained community table is malformed (unknown is never absence)',
      () async {
        await withCommunity(
          (db) => db.execute('CREATE TABLE mystery_obligation(id INTEGER)'),
        );
        await expectRefused('source_malformed');
      },
    );

    test('empty secure session slot is malformed, not absent', () async {
      FlutterSecureStorage.setMockInitialValues({'community_session_v1': ''});
      final outcome = await run();
      expect(
        outcome,
        isA<ControlRecoveryRefused>().having(
          (r) => r.reason,
          'reason',
          'source_malformed',
        ),
      );
      expect(native.notices, isEmpty);
    });

    test('lease port missing: body never starts, no read, no notice', () async {
      RecoverySourceIoScope.debugRunner = <T>(checkId, path, body) =>
          throw const RecoverySourceIoUnregistered('helper_missing');
      final outcome = await run();
      expect(
        outcome,
        isA<ControlRecoveryWaiting>().having(
          (w) => w.reason,
          'reason',
          'helper_missing',
        ),
      );
      expect(native.notices, isEmpty);
    });
  });

  test(
    'D replaced after the inspection read it, before the snapshot: source_changed, no notice (review P3-1)',
    () async {
      var replaced = false;
      _duringInspection = () async {
        if (replaced) return;
        replaced = true;
        await withCommunity(
          (db) => db.update(
            'meta',
            {'value': '14141414-1414-4141-8141-141414141414'},
            where: 'key=?',
            whereArgs: ['db_incarnation'],
          ),
        );
      };
      expect(
        await run(),
        isA<ControlRecoveryRefused>().having(
          (r) => r.reason,
          'reason',
          'source_changed',
        ),
      );
      expect(replaced, isTrue);
      expect(native.notices, isEmpty);
    },
  );

  group('current source re-validated before pendingResolved', () {
    test(
      'A changed between the two notices → source_changed, no pendingResolved',
      () async {
        continuation.during = () => seedAuthority(
          phase: 'transitioning',
          pending: 'op-new',
          kind: 'login',
          descriptor: loginDescriptor(),
        );
        final outcome = await run();
        expect(
          outcome,
          isA<ControlRecoveryRefused>().having(
            (r) => r.reason,
            'reason',
            'source_changed',
          ),
        );
        expect(native.notices.map((n) => n['action']), ['sourceVerified']);
      },
    );

    test('D changed between the two notices → no pendingResolved', () async {
      continuation.during = () => withCommunity(
        (db) => db.update(
          'meta',
          {'value': '13131313-1313-4131-8131-131313131313'},
          where: 'key=?',
          whereArgs: ['db_incarnation'],
        ),
      );
      final outcome = await run();
      expect(
        outcome,
        isA<ControlRecoveryRefused>().having(
          (r) => r.reason,
          'reason',
          'source_changed',
        ),
      );
      expect(native.notices.map((n) => n['action']), ['sourceVerified']);
    });
  });

  group(
    'auth_pending: only the original op finishing is the expected transition',
    () {
      late String descriptor;
      setUp(() async {
        descriptor = loginDescriptor();
        await seedAuthority(
          phase: 'transitioning',
          pending: 'op-original-1',
          kind: 'login',
          descriptor: descriptor,
          generation: 9,
        );
      });

      /// The row `AuthTransitionController._finish` leaves for a completed op.
      Future<void> finish({
        String op = 'op-original-1',
        int generation = 9,
        String? completedDescriptor,
      }) => withCommunity(
        (db) => db.update('auth_authority', {
          'phase': 'stable',
          'owner_id': 'owner-2',
          'login_instance': 'login-2',
          'pending_op_id': null,
          'transition_kind': null,
          'target_descriptor': null,
          'auth_generation': generation,
          'last_completed_op_id': op,
          'last_completed_descriptor': completedDescriptor ?? descriptor,
          'last_completed_generation': generation,
          'last_completed_phase': 'stable',
        }),
      );

      test(
        'the original op finished → pendingResolved re-sends the original program',
        () async {
          continuation.during = finish;
          expect(await run(), isA<ControlRecoveryApproved>());
          final sent = native.notices.map((n) => n['program']).toList();
          expect(sent, hasLength(2));
          expect(sent.last, sent.first);
          expect((sent.last as Map)['kind'], 'auth_pending');
          expect((sent.last as Map)['pendingOperationId'], 'op-original-1');
        },
      );

      for (final (name, change) in <(String, Future<void> Function())>[
        ('another op finished', () => finish(op: 'op-other')),
        ('another generation', () => finish(generation: 10)),
        (
          'another target',
          () => finish(
            completedDescriptor: jsonEncode({
              'v': 1,
              'kind': 'login',
              'phase': 'stable',
              'owner': 'owner-3',
              'login': 'login-3',
              'scope': null,
            }),
          ),
        ),
      ]) {
        test('$name → source_changed, no pendingResolved', () async {
          continuation.during = change;
          expect(
            await run(),
            isA<ControlRecoveryRefused>().having(
              (r) => r.reason,
              'reason',
              'source_changed',
            ),
          );
          expect(native.notices.map((n) => n['action']), ['sourceVerified']);
        });
      }
    },
  );

  group(
    'durable program record (K1 회신 2): recorded before sourceVerified, reused by a new process',
    () {
      Future<File> recordFile() async => File(
        '$scopeRoot/${CreationScopeRecord.keyFor(await CreationScopeRecord.canonicalize(communityPath))}'
        '${ControlRecoveryProgramRecord.suffix}',
      );

      Future<void> seedPending() => seedAuthority(
        phase: 'transitioning',
        pending: 'op-original-1',
        kind: 'login',
        descriptor: loginDescriptor(),
        generation: 9,
      );

      /// The row AuthTransitionController._finish leaves when [op] finished.
      Future<void> finish(String op) => withCommunity(
        (db) => db.update('auth_authority', {
          'phase': 'stable',
          'owner_id': 'owner-2',
          'login_instance': 'login-2',
          'pending_op_id': null,
          'transition_kind': null,
          'target_descriptor': null,
          'last_completed_op_id': op,
          'last_completed_descriptor': loginDescriptor(),
          'last_completed_generation': 9,
          'last_completed_phase': 'stable',
        }),
      );

      test(
        'the record holds the exact program before native sees sourceVerified',
        () async {
          await seedPending();
          Map<String, Object?>? recordedAtNotice;
          final original = native.onSourceVerified;
          native.onSourceVerified = (args) async {
            recordedAtNotice =
                jsonDecode(await (await recordFile()).readAsString())
                    as Map<String, Object?>;
            return original?.call(args);
          };
          expect(await run(), isA<ControlRecoveryApproved>());
          expect(recordedAtNotice, {
            'formatVersion': 1,
            'recoveryId': _recovery,
            'candidateEpoch': _epoch,
            'program': native.notices.first['program'],
          });
        },
      );

      test(
        'process killed after the original pending finished: the next process re-sends the original program',
        () async {
          await seedPending();
          continuation.during = () async {
            await finish('op-original-1');
            throw StateError('process_killed_before_pendingResolved');
          };
          await expectLater(run(), throwsStateError);
          expect(native.notices.map((n) => n['action']), ['sourceVerified']);
          final first = native.notices.single['program'] as Map;
          expect(first['kind'], 'auth_pending');

          // New OS process: native reports awaiting_source again (its journal keeps the applied program).
          native = _Native();
          continuation = _Continuation();
          leases.clear();
          expect(await run(), isA<ControlRecoveryApproved>());
          expect(native.notices.map((n) => n['action']), [
            'sourceVerified',
            'pendingResolved',
          ]);
          for (final notice in native.notices) {
            expect(
              notice['program'],
              first,
              reason: 'the same original program',
            );
          }
        },
      );

      test(
        'next process where ANOTHER op finished: source_changed, no notice',
        () async {
          await seedPending();
          continuation.during = () async {
            await finish('op-other');
            throw StateError('process_killed_before_pendingResolved');
          };
          await expectLater(run(), throwsStateError);
          native = _Native();
          continuation = _Continuation();
          expect(
            await run(),
            isA<ControlRecoveryRefused>().having(
              (r) => r.reason,
              'reason',
              'source_changed',
            ),
          );
          expect(native.notices, isEmpty);
        },
      );

      for (final (name, content, reason) in [
        ('malformed JSON', '{"formatVersion":1,', 'recovery_record_malformed'),
        (
          'unknown format',
          '{"formatVersion":2,"recoveryId":"x","candidateEpoch":"y","program":{}}',
          'recovery_record_malformed',
        ),
      ]) {
        test('record $name: typed failure, no notice', () async {
          final file = await recordFile();
          await file.parent.create(recursive: true);
          await file.writeAsString(content);
          expect(
            await run(),
            isA<ControlRecoveryRefused>().having(
              (r) => r.reason,
              'reason',
              reason,
            ),
          );
          expect(native.notices, isEmpty);
        });
      }

      test(
        'a record of an earlier recovery is replaced by this recovery\'s program',
        () async {
          await ControlRecoveryProgramRecord(
            communityPath: communityPath,
            scopeRoot: scopeRoot,
          ).write(
            recoveryId: '99999999-0000-4000-8000-000000000001',
            candidateEpoch: _epoch,
            program: RecoveryProgram.fromWire({
              'kind': 'auth_pending',
              'dbUuid': await dbIncarnation(),
              'pendingOperationId': 'op-ancient',
              'targetDigest': 'a' * 64,
              'authGeneration': 1,
              'targetDbUuid': null,
            }),
          );
          expect(await run(), isA<ControlRecoveryApproved>());
          expect(
            (native.notices.first['program'] as Map)['kind'],
            'bootstrap_only',
          );
          final saved =
              jsonDecode(await (await recordFile()).readAsString()) as Map;
          expect(saved['recoveryId'], _recovery);
        },
      );
    },
  );

  group('frozen original requests: A/F rechecked before the notice', () {
    final domain = ECDomainParameters('prime256v1');
    Uint8List fixed(BigInt n) => Uint8List.fromList(
      List<int>.generate(
        32,
        (i) => ((n >> ((31 - i) * 8)) & BigInt.from(255)).toInt(),
      ),
    );
    final key = <String, Object?>{
      'kty': 'EC',
      'crv': 'P-256',
      'x': base64UrlEncode(
        fixed(domain.G.x!.toBigInteger()!),
      ).replaceAll('=', ''),
      'y': base64UrlEncode(
        fixed(domain.G.y!.toBigInteger()!),
      ).replaceAll('=', ''),
    };

    Map<String, Object?> sequenceReply(String scope, {int? counter = 20}) => {
      'kind': 'controlRecoverySequence',
      'state': counter == null ? 'absent' : 'present',
      'current': counter,
      'recoveryId': _recovery,
      'scopeHash': scope,
      'keyState': 'present',
      'existingKeyId': v3Hash(key),
      'existingPublicKeyJwk': key,
    };

    late List<Map<String, Object?>> stateBefore;

    setUp(() async {
      // One retained signed batch whose remote effect is unknown (case 52), written by the production signer
      // with the synthetic published test key, into the real community store.
      final signer = ECDSASigner(SHA256Digest(), HMac(SHA256Digest(), 64))
        ..init(true, PrivateKeyParameter(ECPrivateKey(BigInt.one, domain)));
      final result = await signV3Batch(
        v3Envelope(
          session: production.issued(),
          events: [
            {
              ...production.input(),
              'event_id': '00000000-0000-4000-8000-000000000001',
              'source_revision': 1,
            },
          ],
          sequence: 12,
          runId: 'synthetic-run',
          version: '2.7.6',
          trigger: 'manual',
        ),
        (bytes) async {
          final sig = signer.generateSignature(bytes) as ECSignature;
          return ASN1Sequence(
            elements: [ASN1Integer(sig.r), ASN1Integer(sig.s)],
          ).encode();
        },
      );
      await withCommunity((db) async {
        final state = SqlV3State(db, 'original-scope');
        await state.initialize();
        await state.write(
          'batch:${(result.body['events'] as List).first['event_id']}',
          result.body,
        );
        stateBefore = await db.query('v3_client_state');
      });
      native.sequence = (scope) async => sequenceReply(scope);
    });

    test(
      'coherent remote-unknown original: verified without sign/allocate, bytes unchanged',
      () async {
        expect(await run(), isA<ControlRecoveryApproved>());
        expect(
          native.inspections,
          isNotEmpty,
          reason: 'native existing sequence read',
        );
        expect(native.notices.map((n) => n['action']), [
          'sourceVerified',
          'pendingResolved',
        ]);
        expect(
          await withCommunity((db) => db.query('v3_client_state')),
          stateBefore,
          reason: 'original frozen request preserved',
        );
      },
    );

    test('A changes during the native read → no notice', () async {
      var first = true;
      native.sequence = (scope) async {
        if (first) {
          first = false;
          await seedAuthority(phase: 'stable');
        }
        return sequenceReply(scope);
      };
      final outcome = await run();
      expect(
        outcome,
        isA<ControlRecoveryRefused>().having(
          (r) => r.reason,
          'reason',
          'frozen_sourceChanged',
        ),
      );
      expect(native.notices, isEmpty);
    });

    test('F changes during the native read → no notice', () async {
      var first = true;
      native.sequence = (scope) async {
        if (first) {
          first = false;
          await withCommunity(
            (db) => db.update('v3_client_state', {'value': '{}'}),
          );
        }
        return sequenceReply(scope);
      };
      final outcome = await run();
      expect(
        outcome,
        isA<ControlRecoveryRefused>().having(
          (r) => r.reason,
          'reason',
          'frozen_sourceChanged',
        ),
      );
      expect(native.notices, isEmpty);
    });

    test('sequence missing → no notice (never read as 0)', () async {
      native.sequence = (scope) async => sequenceReply(scope, counter: null);
      expect(
        await run(),
        isA<ControlRecoveryRefused>().having(
          (r) => r.reason,
          'reason',
          'frozen_signatureRejected',
        ),
      );
      expect(native.notices, isEmpty);
    });

    test(
      'sequence regressed between the two native reads → no notice',
      () async {
        var reads = 0;
        native.sequence = (scope) async =>
            sequenceReply(scope, counter: reads++ == 0 ? 20 : 19);
        expect(
          await run(),
          isA<ControlRecoveryRefused>().having(
            (r) => r.reason,
            'reason',
            'frozen_counterChanged',
          ),
        );
        expect(native.notices, isEmpty);
      },
    );
  });
}
