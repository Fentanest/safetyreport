import 'dart:async';
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/shared_scope_assessment.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:sqflite/sqflite.dart' show ConflictAlgorithm;
import 'auth_fence_fixture.dart';

class StrictReader implements SharedScopeSessionReader {
  SharedSessionKind kind = SharedSessionKind.absent;
  bool fail = false;
  String stamp = 'original';
  @override
  Future<SharedSessionInspection> inspectSharedSessionStrict() async {
    if (fail) throw Exception('private_source_failure');
    return SharedSessionInspection(
      kind: kind,
      sourceStamp: stamp,
      ownerId: kind == SharedSessionKind.absent ? null : 'A',
      loginInstance: kind == SharedSessionKind.usable ? 'A-1' : null,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FenceFixture f;
  late StrictReader source;
  late SharedScopeReader reader;
  var activity = SharedOwnedActivity.none;
  var revision = 'r1';
  var phase = PersonalChangeState.none;
  var calls = 0;
  const channel = MethodChannel(
    'com.fentanest.mysafetyreport/campaign_control_v2',
  );
  setUp(() async {
    f = FenceFixture();
    await f.open(seed: false);
    source = StrictReader();
    activity = SharedOwnedActivity.none;
    revision = 'r1';
    phase = PersonalChangeState.none;
    calls = 0;
    await f.store.setMeta('local_dataset_id', 'local');
    reader = SharedScopeReader(
      store: f.store,
      sessions: source,
      readLocal: () async => SharedLocalEvidence(
        memberId: 'member',
        ownerRevision: revision,
        databasePath: '/verified/personal.db',
        databaseIdentity: 'file-1',
        configurationRevision: 1,
        personalChangeState: phase,
        personalChangeId: phase == PersonalChangeState.pending
            ? 'change-1'
            : null,
        personalTargetDigest: phase == PersonalChangeState.pending
            ? 'a' * 64
            : null,
      ),
      readSelection: () async => const SharedSelectionEvidence(
        mayQueryServer: false,
        hadValidConsent: false,
      ),
      readOwnedActivity: () async => activity,
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) async {
          calls++;
          throw StateError('native_forbidden');
        });
  });
  tearDown(() async {
    expect(calls, 0);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    await f.close();
  });
  Future<T?> change<T>(Future<T> Function(AccountChangeGuard) body) =>
      SyncOperationAdmission.runAccountChange<T?>(
        body,
        null,
        refreshScope: () async {},
        checkMemory: () {},
        openStore: () async => f.store,
      );
  Future<LocalOfficialScopeReceipt?> fence(
    SharedScopeAssessment expected, {
    String id = 'change-1',
    String? target,
  }) => change(
    (guard) => prepareLocalOfficialScopeChange(
      guard: guard,
      expectedAssessment: expected,
      changeId: id,
      targetDigest: target ?? 'a' * 64,
    ),
  );
  Future<void> context() => f.store.setContext({
    'contributor_fingerprint': sha256
        .convert(utf8.encode('sr-community-account|v1|A'))
        .toString()
        .substring(0, 32),
    'connection_id': 'connection',
    'writer_epoch': 1,
    'consent_grant_id': 'grant',
    'dataset_key': 'dataset',
  });

  test(
    'all successful reads and true absence allow local work without auth row or incarnation creation',
    () async {
      await f.store.db.delete(
        'meta',
        where: 'key=?',
        whereArgs: ['db_incarnation'],
      );
      final a = await reader.assess();
      expect(a.kind, SharedScopeKind.provenAbsent);
      var effects = 0;
      await change((guard) async {
        final result = await prepareLocalOfficialScopeChange(
          guard: guard,
          expectedAssessment: a,
          changeId: 'change-1',
          targetDigest: 'a' * 64,
        );
        expect(
          result.remoteDisposition,
          RemoteBindingDisposition.notApplicable,
        );
        await result.requireCurrent(guard);
        effects++;
      });
      expect(effects, 1);
      expect(await f.store.meta('db_incarnation'), isNull);
      expect(
        await f.store.db.rawQuery(
          "SELECT 1 FROM sqlite_master WHERE name='auth_authority'",
        ),
        isEmpty,
      );
    },
  );

  for (final reason in [
    'mode_change',
    'dataset_change',
    'database_exchange',
    'database_exchange_recovery',
  ]) {
    test(
      'empty $reason context records no remote obligation or denial',
      () async {
        await f.store.deactivateContext(reason);
        final before = await f.store.context();
        final assessment = await reader.assess();
        expect(assessment.kind, SharedScopeKind.provenAbsent);
        final receipt = await fence(assessment);
        expect(
          receipt?.remoteDisposition,
          RemoteBindingDisposition.notApplicable,
        );
        final raw = (await f.store.meta(sharedScopeChangeRecordKey))!;
        expect(
          jsonDecode(raw),
          containsPair('remote_disposition', 'not_applicable'),
        );
        expect(jsonDecode(raw), containsPair('remote_scopes', isEmpty));
        expect(await f.store.meta('access_explicit_denial_v1'), isNull);
        expect(await f.store.meta('access_denial_revision_v1'), isNull);
        expect(await f.store.context(), before);
      },
    );

    test(
      '$reason with a saved identity still counts as shared evidence',
      () async {
        await f.store.db.insert('context', {
          'id': 1,
          'state': 'inactive',
          'inactive_reason': reason,
          'dataset_key': 'fixture-dataset',
        });
        expect((await reader.assess()).kind, SharedScopeKind.presentStable);
      },
    );
  }

  for (final kind in [
    SharedSessionKind.legacy,
    SharedSessionKind.inactive,
    SharedSessionKind.expired,
  ]) {
    test('${kind.name} is present even when sharing choice is false', () async {
      source.kind = kind;
      expect((await reader.assess()).kind, SharedScopeKind.presentStable);
    });
  }
  for (final kind in [
    SharedSessionKind.invalid,
    SharedSessionKind.unreadable,
  ]) {
    test('${kind.name} cannot authorize local mutation', () async {
      await f.seedAuthority();
      source.kind = kind;
      await expectLater(
        fence(await reader.assess()),
        throwsA(waitCode('shared_scope_unavailable')),
      );
      expect((await f.fence.readAuthority())!.generation, 1);
      expect(await f.store.meta(sharedScopeChangeRecordKey), isNull);
    });
  }
  test('throwing strict source never becomes absent', () async {
    source.fail = true;
    final a = await reader.assess();
    expect(a.kind, SharedScopeKind.unavailable);
    await expectLater(fence(a), throwsA(waitCode('shared_scope_unavailable')));
  });

  test(
    'ordinary shared work keeps an unresolved fence even without IDs',
    () async {
      await f.store.deactivateContext('gate:kakao_required');
      activity = SharedOwnedActivity.ordinary;
      final assessed = await reader.assess();
      expect(assessed.kind, SharedScopeKind.presentStable);
      final receipt = (await fence(assessed))!;
      expect(receipt.remoteDisposition, RemoteBindingDisposition.pending);
      final record =
          jsonDecode((await f.store.meta(sharedScopeChangeRecordKey))!) as Map;
      expect(
        (record['remote_scopes'] as List).single,
        containsPair('unresolved', true),
      );
      activity = SharedOwnedActivity.none;
      await expectLater(
        f.store.transaction(
          (tx) => requirePrivateOwnerChangeScope(f.store, tx),
        ),
        throwsA(waitCode('owner_change_shared_history')),
      );
    },
  );
  test(
    'ordinary immutable HTTP does not require upload completion; no-reset old SQL is fenced',
    () async {
      await f.seedAuthority();
      await context();
      final ready = Completer<void>(), raw = Completer<void>();
      final http = AuthExecutionContext.run(f.native, (execution) async {
        final ticket = await f.ticket(execution);
        ready.complete();
        await raw.future;
        await f.fence.withAuthWrite(
          ticket: ticket,
          action: (tx, _) => f.put(tx, 'late'),
        );
      });
      final rejected = expectLater(http, throwsA(isA<AuthFenceWait>()));
      await ready.future;
      activity = SharedOwnedActivity.ordinary;
      final a = await reader.assess();
      expect(a.kind, SharedScopeKind.presentStable);
      try {
        final result = await fence(a);
        expect(result!.remoteDisposition, RemoteBindingDisposition.pending);
        expect((await f.fence.readAuthority())!.generation, 2);
        expect(
          (await f.fence.readAuthority())!.phase,
          AuthPhase.reauthRequired,
        );
        expect((await f.store.db.query('context')).single['state'], 'inactive');
        expect(await f.store.meta('local_dataset_id'), 'local');
        expect(
          await f.store.meta('access_explicit_denial_v1'),
          'reauth_required',
        );
        final receipt = jsonDecode(
          (await f.store.meta(sharedScopeChangeRecordKey))!,
        );
        expect(
          receipt['remote_scopes'][0]['context']['connection_id'],
          'connection',
        );
        expect(receipt['remote_disposition'], 'pending');
      } finally {
        raw.complete();
      }
      await rejected;
      expect(await f.keys, isEmpty);
    },
  );
  test(
    'same change resumes with no second generation or access revision; different target denied',
    () async {
      await f.seedAuthority();
      await context();
      await fence(await reader.assess());
      phase = PersonalChangeState.pending;
      final recovery = await reader.assess();
      expect(recovery.kind, SharedScopeKind.pending);
      await fence(recovery);
      expect((await f.fence.readAuthority())!.generation, 2);
      expect(await f.store.meta('access_denial_revision_v1'), '1');
      await expectLater(
        fence(await reader.assess(), target: 'b' * 64),
        throwsA(waitCode('local_scope_descriptor_changed')),
      );
    },
  );
  test(
    'assessment cannot adopt changed auth, local owner ABA revision or session source',
    () async {
      await f.seedAuthority();
      final a = await reader.assess();
      revision = 'r3';
      await expectLater(fence(a), throwsA(waitCode('local_scope_changed')));
      revision = 'r1';
      source.stamp = 'changed';
      await expectLater(fence(a), throwsA(waitCode('local_scope_changed')));
      source.stamp = 'original';
      await f.seedAuthority(g: 2);
      await expectLater(fence(a), throwsA(waitCode('local_scope_changed')));
      expect(await f.store.meta(sharedScopeChangeRecordKey), isNull);
    },
  );
  test('real identity transition remains pending and untouched', () async {
    await f.seedAuthority();
    await f.store.db.update('auth_authority', {
      'phase': 'transitioning',
      'pending_op_id': 'original',
      'transition_kind': 'logout',
      'target_descriptor': 'original-target',
    }, where: 'id=1');
    final before = (await f.fence.readAuthority())!.stamp;
    final a = await reader.assess();
    expect(a.kind, SharedScopeKind.pending);
    await expectLater(
      fence(a),
      throwsA(waitCode('local_scope_transition_pending')),
    );
    expect((await f.fence.readAuthority())!.stamp, before);
  });
  test('corrupt canonical authority and context fail closed', () async {
    await f.seedAuthority();
    await f.store.db.update('auth_authority', {
      'auth_generation': 0,
    }, where: 'id=1');
    expect((await reader.assess()).kind, SharedScopeKind.unavailable);
    await f.seedAuthority();
    await context();
    await f.store.db.update('context', {'writer_epoch': 0}, where: 'id=1');
    expect((await reader.assess()).kind, SharedScopeKind.unavailable);
  });
  test(
    'corrupt access revision rolls back auth CAS and context deactivation',
    () async {
      await f.seedAuthority();
      await context();
      await f.store.setMeta('access_denial_revision_v1', 'broken');
      await expectLater(
        fence(await reader.assess()),
        throwsA(waitCode('access_revision_invalid')),
      );
      expect((await f.fence.readAuthority())!.generation, 1);
      expect((await f.store.db.query('context')).single['state'], 'active');
      expect(await f.store.meta(sharedScopeChangeRecordKey), isNull);
    },
  );

  group('preparation superseded by completed officialScope', () {
    Future<void> seedAuthAndPrep({
      required int authGen,
      required int completedGen,
      required String completedDescriptor,
      required int prepGen,
      required String prepDescriptor,
      String owner = 'A',
      String login = 'A-1',
    }) async {
      await f.store.db.execute(AuthCommitFence.schema);
      await f.store.db.insert('auth_authority', {
        'id': 1,
        'format_version': 1,
        'db_incarnation': 'db-1',
        'auth_generation': authGen,
        'phase': 'stable',
        'owner_id': owner,
        'login_instance': login,
        'last_completed_op_id': 'op-completed-$completedGen',
        'last_completed_descriptor': completedDescriptor,
        'last_completed_generation': completedGen,
        'last_completed_phase': 'stable',
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      await f.store.db.execute('''
        CREATE TABLE IF NOT EXISTS auth_transition_preparation(
          id INTEGER PRIMARY KEY CHECK(id=1),
          producer_version INTEGER NOT NULL,
          db_incarnation TEXT NOT NULL,
          auth_generation INTEGER NOT NULL,
          operation_id TEXT NOT NULL,
          descriptor TEXT NOT NULL
        )
      ''');
      await f.store.db.insert('auth_transition_preparation', {
        'id': 1,
        'producer_version': 1,
        'db_incarnation': 'db-1',
        'auth_generation': prepGen,
        'operation_id': 'op-prep-$prepGen',
        'descriptor': prepDescriptor,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }

    test(
      'completed officialScope supersedes earlier login preparation (prepGen < completedGen, same owner/login)',
      () async {
        await seedAuthAndPrep(
          authGen: 2,
          completedGen: 2,
          completedDescriptor: AuthTransitionTarget.officialScope(
            'A',
            'A-1',
            'a' * 64,
          ).descriptor,
          prepGen: 1,
          prepDescriptor: AuthTransitionTarget.login('A', 'A-1').descriptor,
        );
        final assessment = await reader.assess();
        expect(assessment.kind, SharedScopeKind.presentStable);
        expect(assessment.reason, isNull);
      },
    );

    test(
      'preparation with prepGen >= completedGen remains identity_preparation_pending',
      () async {
        final officialDesc = AuthTransitionTarget.officialScope(
          'A',
          'A-1',
          'a' * 64,
        ).descriptor;
        final loginDesc = AuthTransitionTarget.login('A', 'A-1').descriptor;

        // prepGen == completedGen
        await seedAuthAndPrep(
          authGen: 2,
          completedGen: 2,
          completedDescriptor: officialDesc,
          prepGen: 2,
          prepDescriptor: loginDesc,
        );
        final equalGen = await reader.assess();
        expect(equalGen.kind, SharedScopeKind.pending);
        expect(equalGen.reason, 'identity_preparation_pending');

        // prepGen > completedGen
        await seedAuthAndPrep(
          authGen: 3,
          completedGen: 2,
          completedDescriptor: officialDesc,
          prepGen: 3,
          prepDescriptor: loginDesc,
        );
        final greaterGen = await reader.assess();
        expect(greaterGen.kind, SharedScopeKind.pending);
        expect(greaterGen.reason, 'identity_preparation_pending');
      },
    );

    test(
      'preparation for different owner or loginInstance remains identity_preparation_pending',
      () async {
        final officialDesc = AuthTransitionTarget.officialScope(
          'A',
          'A-1',
          'a' * 64,
        ).descriptor;

        // Different owner
        await seedAuthAndPrep(
          authGen: 2,
          completedGen: 2,
          completedDescriptor: officialDesc,
          prepGen: 1,
          prepDescriptor: AuthTransitionTarget.login('B', 'A-1').descriptor,
        );
        final diffOwner = await reader.assess();
        expect(diffOwner.kind, SharedScopeKind.pending);
        expect(diffOwner.reason, 'identity_preparation_pending');

        // Different loginInstance
        await seedAuthAndPrep(
          authGen: 2,
          completedGen: 2,
          completedDescriptor: officialDesc,
          prepGen: 1,
          prepDescriptor: AuthTransitionTarget.login('A', 'A-2').descriptor,
        );
        final diffLogin = await reader.assess();
        expect(diffLogin.kind, SharedScopeKind.pending);
        expect(diffLogin.reason, 'identity_preparation_pending');
      },
    );

    test(
      'non-login preparation descriptor remains identity_preparation_pending',
      () async {
        final officialDesc = AuthTransitionTarget.officialScope(
          'A',
          'A-1',
          'a' * 64,
        ).descriptor;

        for (final nonLoginDesc in [
          AuthTransitionTarget.reauth('A', 'A-1').descriptor,
          AuthTransitionTarget.logout().descriptor,
        ]) {
          await seedAuthAndPrep(
            authGen: 2,
            completedGen: 2,
            completedDescriptor: officialDesc,
            prepGen: 1,
            prepDescriptor: nonLoginDesc,
          );
          final assessment = await reader.assess();
          expect(assessment.kind, SharedScopeKind.pending);
          expect(assessment.reason, 'identity_preparation_pending');
        }
      },
    );
  });
}
