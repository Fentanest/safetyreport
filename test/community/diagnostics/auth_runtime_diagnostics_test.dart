import 'package:flutter/foundation.dart';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../auth/auth_fence_fixture.dart';

class _Units implements AuthBusinessUnitProvider {
  _Units(this.f);
  final FenceFixture f;
  @override
  Future<T> withUnit<T>(
    String uuid,
    Future<T> Function(AuthExecutionContext) body,
  ) => AuthExecutionContext.run(f.native, body);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FenceFixture f;
  late ControllerSessionTransitions producer;
  final records = <Map<String, Object?>>[];
  const op = '123e4567-e89b-42d3-a456-426614174000';
  setUp(() async {
    RuntimeDiagnostics.enabled = true;
    RuntimeDiagnostics.sink = (line) => records.add(
      (jsonDecode(line.substring('SR_U2 '.length)) as Map)
          .cast<String, Object?>(),
    );
    records.clear();
    AuthCommitFenceBindings.productBootstrap = null;
    AuthCommitFenceBindings.sessionTransitions = null;
    AuthCommitFenceBindings.businessUnits = null;
    f = FenceFixture();
    await f.open();
    producer = ControllerSessionTransitions(f.controller);
  });
  tearDown(() async {
    AuthCommitFenceBindings.productBootstrap = null;
    AuthCommitFenceBindings.sessionTransitions = null;
    AuthCommitFenceBindings.businessUnits = null;
    await f.close();
    RuntimeDiagnostics.enabled = true;
    RuntimeDiagnostics.sink = null;
  });
  List<String> getStages() =>
      records.map((r) => '${r['event']}.${r['stage']}').toList();
  Future<void> logout({Future<void> Function()? effect}) => producer.apply(
    AuthSessionChange(AuthTransitionTarget.logout(), operationId: op),
    effect: effect ?? () async => f.session = null,
    readSession: f.readSession,
  );

  test(
    'T_begin is committed before effect; verified receipt precedes finish commit',
    () async {
      await logout(
        effect: () async {
          expect(
            (await f.fence.readAuthority())!.phase,
            AuthPhase.transitioning,
          );
          expect(getStages(), contains('authTransition.T_begin'));
          expect(getStages(), isNot(contains('authPreparation.effectDone')));
          f.session = null;
        },
      );
      expect(
        getStages(),
        containsAllInOrder([
          'authTransition.start',
          'authTransition.T_begin',
          'authTransition.effectStart',
          'authPreparation.effectStart',
          'authPreparation.effectDone',
          'authPreparation.sessionVerified',
          'authPreparation.receiptCommitted',
          'authTransition.effectDone',
          'authTransition.finishCommitted',
        ]),
      );
      expect(
        records.singleWhere((r) => r['stage'] == 'T_begin')['generation'],
        2,
      );
      final receipt = records.singleWhere(
        (r) => r['stage'] == 'receiptCommitted',
      );
      final finish = records.singleWhere(
        (r) => r['stage'] == 'finishCommitted',
      );
      expect(finish['op_ref'], receipt['op_ref']);
      expect(finish['phase'], 'logged_out');
      expect((await f.fence.readAuthority())!.phase, AuthPhase.loggedOut);
      expect(
        await f.store.db.query('auth_transition_preparation'),
        hasLength(1),
      );
      expect(jsonEncode(records), isNot(contains(op)));
      expect(jsonEncode(records), isNot(contains(f.dir.path)));
    },
  );

  test(
    'failed begin transaction never emits committed T_begin or effect',
    () async {
      await f.store.db.execute(
        """CREATE TEMP TRIGGER stop_begin BEFORE UPDATE OF phase
      ON auth_authority WHEN NEW.phase='transitioning'
      BEGIN SELECT RAISE(ABORT,'begin canary'); END""",
      );
      var effects = 0;
      await expectLater(
        logout(
          effect: () async {
            effects++;
          },
        ),
        throwsA(isA<AuthStorageWait>()),
      );
      expect(effects, 0);
      expect(getStages(), isNot(contains('authTransition.T_begin')));
      expect(getStages(), isNot(contains('authPreparation.receiptCommitted')));
      expect((await f.fence.readAuthority())!.phase, AuthPhase.stable);
      expect((await f.fence.readAuthority())!.generation, 1);
    },
  );

  test('failed receipt SQL never emits committed receipt or finish', () async {
    await logout(); // Create the real producer's receipt table, without a copied schema.
    await f.store.db.execute(
      """CREATE TEMP TRIGGER stop_receipt BEFORE INSERT
      ON auth_transition_preparation BEGIN SELECT RAISE(ABORT,'receipt canary'); END""",
    );
    records.clear();
    await expectLater(
      producer.apply(
        AuthSessionChange(
          AuthTransitionTarget.login('synthetic-account', 'synthetic-login'),
        ),
        effect: () async {
          f.session = const ExternalAuthSession(
            ownerId: 'synthetic-account',
            loginInstance: 'synthetic-login',
            usable: true,
          );
        },
        readSession: f.readSession,
      ),
      throwsA(isA<AuthStorageWait>()),
    );
    expect(getStages(), contains('authPreparation.sessionVerified'));
    expect(getStages(), isNot(contains('authPreparation.receiptCommitted')));
    expect(getStages(), isNot(contains('authTransition.finishCommitted')));
    expect((await f.fence.readAuthority())!.phase, AuthPhase.transitioning);
    expect(
      (await f.store.db.query(
        'auth_transition_preparation',
      )).single['operation_id'],
      op,
    );
    expect(jsonEncode(records), isNot(contains('synthetic-login')));
    expect(jsonEncode(records), isNot(contains('synthetic-account')));
  });

  test(
    'effect failure leaves pending; startup observes pending without replay or fake receipt',
    () async {
      final failure = StateError('synthetic-token-and-path /data/private');
      var effects = 0;
      await expectLater(
        logout(
          effect: () async {
            effects++;
            throw failure;
          },
        ),
        throwsA(same(failure)),
      );
      expect(getStages(), contains('authTransition.error'));
      expect(getStages(), isNot(contains('authPreparation.receiptCommitted')));
      records.clear();
      expect(
        await producer.recoverAtStartup(readSession: f.readSession),
        AuthStartupRecovery.pending,
      );
      expect(effects, 1);
      expect((await f.fence.readAuthority())!.phase, AuthPhase.transitioning);
      expect(getStages(), ['authRecovery.start', 'authRecovery.result']);
      expect(records.last['code'], 'pending');
      expect(records.last['phase'], 'transitioning');
      expect(jsonEncode(records), isNot(contains('synthetic-token-and-path')));
    },
  );

  test(
    'receipt committed then finish fails: reopen recovers same op without effect replay',
    () async {
      await f.store.db.execute(
        """CREATE TEMP TRIGGER stop_finish BEFORE UPDATE OF phase
      ON auth_authority WHEN NEW.phase='logged_out'
      BEGIN SELECT RAISE(ABORT,'synthetic finish crash'); END""",
      );
      var effects = 0;
      await expectLater(
        logout(
          effect: () async {
            effects++;
            f.session = null;
          },
        ),
        throwsA(isA<AuthStorageWait>()),
      );
      expect(getStages(), contains('authPreparation.receiptCommitted'));
      expect(getStages(), isNot(contains('authTransition.finishCommitted')));
      final receipt = records.singleWhere(
        (r) => r['stage'] == 'receiptCommitted',
      );
      expect((await f.fence.readAuthority())!.phase, AuthPhase.transitioning);
      final path = f.store.db.path;
      await CommunityStore.closeForTest(
        path,
      ); // TEMP trigger ends with this connection.
      f.store = await CommunityStore.open(
        scopeRoot: '$path.scope',
        path: path,
        factory: databaseFactoryFfi,
      );
      f.fence = AuthCommitFence(store: f.store, dbUuid: 'db-1');
      producer = ControllerSessionTransitions(
        AuthTransitionController(fence: f.fence, protection: f.protection),
      );
      records.clear();
      expect(
        await producer.recoverAtStartup(readSession: f.readSession),
        AuthStartupRecovery.completed,
      );
      expect(effects, 1);
      expect(
        getStages(),
        containsAllInOrder([
          'authRecovery.start',
          'authTransition.sessionVerified',
          'authTransition.finishCommitted',
          'authRecovery.result',
        ]),
      );
      expect(getStages().where((s) => s.contains('effect')), isEmpty);
      expect(records.last['code'], 'completed');
      expect(records.last['phase'], 'logged_out');
      expect(records.last['op_ref'], receipt['op_ref']);
      expect((await f.fence.readAuthority())!.pendingOpId, isNull);
    },
  );

  for (final code in [
    'native_Coalesced',
    'native_StorageWait',
    'native_Unavailable',
  ]) {
    test(
      'expected installation wait $code stays observable without error',
      () async {
        final wait = AuthFenceWait(code);
        AuthCommitFenceBindings.productBootstrap = () async => throw wait;
        await expectLater(
          AuthProductLifecycle.ensureInstalled(),
          throwsA(same(wait)),
        );
        expect(AuthCommitFenceBindings.sessionTransitions, isNull);
        expect(records.last['event'], 'authInstall');
        expect(records.last['stage'], 'observed');
        expect(records.last['code'], code);
        expect(records.last.containsKey('error'), isFalse);
      },
    );
  }

  // D221 (review P3-2): the control-only recovery stops keep their own names. A recovery still legitimately
  // waiting is an expected delay (observed); a refused/unverifiable original is an error once per start.
  test(
    'control_recovery_waiting is an expected installation wait under its own name',
    () async {
      const wait = AuthFenceWait('control_recovery_waiting');
      AuthCommitFenceBindings.productBootstrap = () async => throw wait;
      await expectLater(
        AuthProductLifecycle.ensureInstalled(),
        throwsA(same(wait)),
      );
      expect(records.last['event'], 'authInstall');
      expect(records.last['stage'], 'observed');
      expect(records.last['code'], 'control_recovery_waiting');
      expect(records.last.containsKey('code_ref'), isFalse);
    },
  );

  for (final code in [
    'control_recovery_unverified',
    'legacy_recovery_control_only',
    'recovery_origin_unsupported',
    'recovery_read_only',
    'recovery_pending_changed',
  ]) {
    test(
      '$code is recorded as an error under its own name (not a hashed ref)',
      () async {
        final wait = AuthFenceWait(code);
        AuthCommitFenceBindings.productBootstrap = () async => throw wait;
        await expectLater(
          AuthProductLifecycle.ensureInstalled(),
          throwsA(same(wait)),
        );
        expect(records.last['event'], 'authInstall');
        expect(records.last['stage'], 'error');
        expect(records.last['code'], code);
        expect(records.last.containsKey('code_ref'), isFalse);
      },
    );
  }

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    test(
      'native_Unsupported classification preserves $platform behavior',
      () async {
        debugDefaultTargetPlatformOverride = platform;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        const wait = AuthFenceWait('native_Unsupported');
        AuthCommitFenceBindings.productBootstrap = () async => throw wait;
        await expectLater(
          AuthProductLifecycle.ensureInstalled(),
          throwsA(same(wait)),
        );
        expect(
          records.last['stage'],
          platform == TargetPlatform.iOS ? 'observed' : 'error',
        );
        expect(
          records.last.containsKey('error'),
          platform == TargetPlatform.android,
        );
        expect(
          records.last['code'],
          platform == TargetPlatform.iOS ? 'native_Unsupported' : 'other',
        );
        expect(
          records.last.containsKey('code_ref'),
          platform == TargetPlatform.android,
        );
        expect(AuthCommitFenceBindings.sessionTransitions, isNull);
      },
    );
  }

  test('unknown installation wait remains a redacted error', () async {
    const code = 'native_private-token-/data/private';
    const wait = AuthFenceWait(code);
    AuthCommitFenceBindings.productBootstrap = () async => throw wait;
    await expectLater(
      AuthProductLifecycle.ensureInstalled(),
      throwsA(same(wait)),
    );
    expect(records.last['stage'], 'error');
    expect(records.last['code'], 'other');
    expect(records.last['error'], 'other');
    expect(jsonEncode(records), isNot(contains(code)));
  });

  test(
    'install error classification survives startup Wait; retry installs and recovers none',
    () async {
      var attempts = 0;
      AuthCommitFenceBindings.productBootstrap = () async {
        if (++attempts == 1) {
          await f.store.db.rawQuery('SELECT * FROM missing_bootstrap_canary');
        }
        return AuthProductResources(
          store: f.store,
          dbUuid: 'db-1',
          protection: f.protection,
          businessUnits: _Units(f),
        );
      };
      await expectLater(
        AuthProductLifecycle.start(readSession: f.readSession),
        throwsA(isA<AuthStorageWait>()),
      );
      expect(records.last['event'], 'authInstall');
      expect(records.last['error'], 'sqlite');
      expect(jsonEncode(records), isNot(contains('missing_bootstrap_canary')));
      expect(
        await AuthProductLifecycle.start(readSession: f.readSession),
        AuthStartupRecovery.none,
      );
      expect(attempts, 2);
      expect(
        getStages(),
        containsAllInOrder([
          'authInstall.start',
          'authInstall.error',
          'authInstall.start',
          'authInstall.result',
          'authRecovery.start',
          'authRecovery.result',
        ]),
      );
      expect(records.last['code'], 'none');
      expect(await f.keys, isEmpty);
      expect(f.effects, 0);
    },
  );

  for (final mode in ['enabled', 'disabled', 'throwing-sink']) {
    test(
      'same committed transition and cleanup with diagnostics $mode',
      () async {
        RuntimeDiagnostics.enabled = mode != 'disabled';
        if (mode == 'throwing-sink') {
          RuntimeDiagnostics.sink = (_) =>
              throw StateError('log storage failure');
        }
        var effects = 0;
        await logout(
          effect: () async {
            effects++;
            f.session = null;
          },
        );
        final row = (await f.fence.readAuthority())!;
        expect(row.phase, AuthPhase.loggedOut);
        expect(row.generation, 2);
        expect(row.pendingOpId, isNull);
        expect(row.row['last_completed_op_id'], op);
        expect(effects, 1);
        expect(f.protection.enters, 1);
        expect(f.protection.ends, 1);
        expect(f.protection.releases, 1);
        expect(f.latch, isNull);
        if (mode != 'enabled') expect(records, isEmpty);
      },
    );
  }
}
