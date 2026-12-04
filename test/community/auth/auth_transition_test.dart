import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'auth_fence_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FenceFixture f;
  setUp(() async {
    f = FenceFixture();
    await f.open();
  });
  tearDown(() async => f.close());
  for (final boundary in ['before-effect', 'after-effect', 'preparation']) {
    test(
      'A12 crash/reopen $boundary remains pending, no auto stable',
      () async {
        final target = AuthTransitionTarget.login('B', 'B-1');
        final r = await f.controller.prepare(target);
        await expectLater(
          f.controller.run(
            r,
            effect: (cap) async {
              expect(AuthCommitFence.sqlActive, isFalse);
              expect(
                (await f.fence.readAuthority())!.phase,
                AuthPhase.transitioning,
              );
              if (boundary != 'before-effect') {
                f.session = const ExternalAuthSession(
                  ownerId: 'B',
                  loginInstance: 'B-1',
                  usable: true,
                );
              }
              if (boundary == 'preparation') {
                await cap.writeSql((tx) async {
                  await f.put(tx, 'rolled-back');
                  throw StateError('sql-crash');
                });
              }
              throw StateError('storage-crash');
            },
            readSession: f.readSession,
          ),
          throwsA(anyOf(isStateError, isA<AuthStorageWait>())),
        );
        final other = await databaseFactoryFfi.openDatabase(
          f.store.db.path,
          options: OpenDatabaseOptions(singleInstance: false),
        );
        expect(
          (await other.query('auth_authority')).single['phase'],
          'transitioning',
        );
        await other.close();
        final snapshot = (await f.fence.readAuthority())!;
        f.controller = AuthTransitionController(
          fence: f.fence,
          protection: f.protection,
        );
        final observation = await f.controller.run(
          r,
          effect: (_) async {
            fail('effect replay');
          },
          readSession: f.readSession,
        );
        expect(observation.status, AuthTransitionStatus.pending);
        expect((await f.fence.readAuthority())!.stamp, snapshot.stamp);
        expect(await f.keys, isEmpty);
      },
    );
  }
  test(
    'A12 missing protection fails before bootstrap or secure effects',
    () async {
      await f.store.db.delete('auth_authority');
      f.session = null;
      final c = AuthTransitionController(fence: f.fence, protection: null);
      final r = await c.prepare(
        AuthTransitionTarget.logout(bootstrap: true),
        bootstrap: true,
      );
      await expectLater(
        c.run(
          r,
          effect: (_) async {
            fail('effect');
          },
          readSession: f.readSession,
        ),
        throwsA(waitCode('transition_protection_unavailable')),
      );
      expect(await f.fence.readAuthority(), isNull);
      final result = await f.controller.run(
        r,
        effect: (_) async {},
        readSession: f.readSession,
      );
      expect(result.complete, isTrue);
      expect((await f.fence.readAuthority())!.generation, 1);
      expect((await f.fence.readAuthority())!.phase, AuthPhase.loggedOut);
    },
  );
  test(
    'A13 explicit pending CAS recovery increments; old finalizer cannot clear it',
    () async {
      final old = await f.controller.prepare(
        AuthTransitionTarget.login('B', 'B-1'),
      );
      await expectLater(
        f.controller.run(
          old,
          effect: (_) async {
            throw StateError('crash');
          },
          readSession: f.readSession,
        ),
        throwsStateError,
      );
      final prior = (await f.fence.readAuthority())!;
      final recovery = await f.controller.prepare(
        AuthTransitionTarget.logout(),
        recoverPending: prior,
      );
      await expectLater(
        f.controller.run(
          recovery,
          effect: (_) async {
            f.session = null;
            throw StateError('next-crash');
          },
          readSession: f.readSession,
        ),
        throwsStateError,
      );
      final next = (await f.fence.readAuthority())!;
      expect(next.generation, prior.generation + 1);
      await expectLater(
        f.controller.finishObservedPending(
          old,
          readSession: f.readSession,
          verifyPreparation: (_) async {},
        ),
        throwsA(waitCode('stale_transition')),
      );
      expect((await f.fence.readAuthority())!.stamp, next.stamp);
      final done = await f.controller.finishObservedPending(
        recovery,
        readSession: f.readSession,
        verifyPreparation: (_) async {},
      );
      expect(done.complete, isTrue);
      expect((await f.fence.readAuthority())!.phase, AuthPhase.loggedOut);
    },
  );
  test(
    'A14 begin reply uncertainty observation does not repeat effect; finish receipt idempotent',
    () async {
      final r = await f.controller.prepare(
        AuthTransitionTarget.login('B', 'B-1'),
        operationId: 'same-op',
      );
      var effects = 0;
      await expectLater(
        f.controller.run(
          r,
          effect: (_) async {
            effects++;
            f.session = const ExternalAuthSession(
              ownerId: 'B',
              loginInstance: 'B-1',
              usable: true,
            );
            throw StateError('lost finish request');
          },
          readSession: f.readSession,
        ),
        throwsStateError,
      );
      expect(
        (await f.controller.run(
          r,
          effect: (_) async {
            effects++;
          },
          readSession: f.readSession,
        )).status,
        AuthTransitionStatus.pending,
      );
      await f.controller.finishObservedPending(
        r,
        readSession: f.readSession,
        verifyPreparation: (_) async {},
      );
      final g = (await f.fence.readAuthority())!.generation;
      expect(
        (await f.controller.run(
          r,
          effect: (_) async {
            effects++;
          },
          readSession: f.readSession,
        )).status,
        AuthTransitionStatus.alreadyCompleted,
      );
      expect(effects, 1);
      expect((await f.fence.readAuthority())!.generation, g);
      final wrong = await f.controller.prepare(
        AuthTransitionTarget.logout(),
        operationId: 'same-op',
      );
      await expectLater(
        f.controller.run(
          wrong,
          effect: (_) async {
            effects++;
          },
          readSession: f.readSession,
        ),
        throwsA(waitCode('operation_reused')),
      );
      expect(effects, 1);
    },
  );
  test(
    'A14 completed receipt with mismatched external session never opens authority',
    () async {
      final r = await f.controller.prepare(
        AuthTransitionTarget.login('B', 'B-1'),
      );
      await f.change(r.target, request: r);
      f.session = null;
      await expectLater(
        f.controller.run(
          r,
          effect: (_) async {
            fail('replay');
          },
          readSession: f.readSession,
        ),
        throwsA(waitCode('auth_session_mismatch')),
      );
    },
  );
  test(
    'A16 actual storage outlives observer timeout; latch/protection not reclaimed',
    () async {
      final entered = Completer<void>(), release = Completer<void>();
      final transition = f.change(
        AuthTransitionTarget.login('B', 'B-1'),
        effect: (_) async {
          entered.complete();
          await release.future;
        },
      );
      await entered.future;
      await expectLater(
        transition.timeout(Duration.zero),
        throwsA(isA<TimeoutException>()),
      );
      expect(f.protection.open, 1);
      expect(f.latch, isNotNull);
      await expectLater(
        f.controller.run(
          await f.controller.prepare(AuthTransitionTarget.logout()),
          effect: (_) async {
            fail('second writer');
          },
          readSession: f.readSession,
        ),
        throwsA(isA<AuthTransitionRequired>()),
      );
      expect(f.protection.ends, 0);
      release.complete();
      await transition;
      expect(f.protection.ends, 1);
      expect(f.latchRelease, 1);
    },
  );
  test(
    'A17 account-change never reenters an existing sync or account zone',
    () async {
      final r = await f.controller.prepare(AuthTransitionTarget.logout());
      await SyncOperationAdmission.run(
        () async {
          await expectLater(
            f.controller.run(
              r,
              effect: (_) async => fail('transition entered during sync'),
              readSession: f.readSession,
            ),
            throwsA(isA<AuthTransitionRequired>().having(
              (error) => error.blockedByLocalAdmission,
              'blocked by local admission',
              isTrue,
            )),
          );
          expect(
            await SyncOperationAdmission.runAccountChange(
              (g) async => true,
              false,
              refreshScope: () async {},
              checkMemory: () {},
              openStore: () async => f.store,
            ),
            isFalse,
          );
        },
        false,
        openStore: () async => f.store,
      );
      expect(f.protection.enters, 0);
    },
  );
  test('A17 lost #23 lease denies pending finish', () async {
    final r = await f.controller.prepare(AuthTransitionTarget.logout());
    await expectLater(
      f.controller.run(
        r,
        effect: (_) async {
          await f.store.db.delete('leases');
          f.session = null;
        },
        readSession: f.readSession,
      ),
      throwsA(waitCode('transition_ownership_lost')),
    );
    expect((await f.fence.readAuthority())!.phase, AuthPhase.transitioning);
  });
  test(
    'A23 transition SQL cannot perform external IO; false preparation rolls back',
    () async {
      final r = await f.controller.prepare(AuthTransitionTarget.logout());
      await f.controller.run(
        r,
        effect: (cap) async {
          await cap.writeSql((tx) async {
            expect(
              () => AuthCommitFence.requireOutsideSql(),
              throwsA(waitCode('external_io_inside_auth_sql')),
            );
          });
          await expectLater(
            cap.writeSql((tx) async {
              await f.put(tx, 'bad');
              return false;
            }),
            throwsA(waitCode('preparation_declined')),
          );
          f.session = null;
        },
        readSession: f.readSession,
      );
      expect(await f.keys, isEmpty);
    },
  );
  test(
    'A25 entered unit defers controller before admission/protection',
    () async {
      final r = await f.controller.prepare(AuthTransitionTarget.logout());
      await AuthExecutionContext.run(f.native, (e) async {
        await expectLater(
          f.controller.run(r, effect: (_) async {}, readSession: f.readSession),
          throwsA(isA<AuthTransitionRequired>().having(
            (error) => error.blockedByLocalAdmission,
            'blocked by local admission',
            isFalse,
          )),
        );
        expect(f.protection.enters, 0);
      });
      await f.change(r.target, request: r);
      expect(f.protection.enters, 1);
    },
  );
  test(
    'A26 generation upper bound never wraps or touches secure storage',
    () async {
      await f.seedAuthority(g: authGenerationMax);
      await expectLater(
        f.change(AuthTransitionTarget.logout()),
        throwsA(isA<AuthCapacityWait>()),
      );
      expect((await f.fence.readAuthority())!.generation, authGenerationMax);
      expect(f.effects, 0);
      await f.store.db.update('auth_authority', {
        'auth_generation': 'corrupt',
      }, where: 'id=1');
      await expectLater(
        f.fence.readAuthority(),
        throwsA(waitCode('auth_row_invalid')),
      );
    },
  );
  test(
    'A27 all identity changes begin before effect, official scope strict drain',
    () async {
      for (final target in [
        AuthTransitionTarget.login('B', 'B-1'),
        AuthTransitionTarget.reauth('B', 'B-1'),
        AuthTransitionTarget.logout(modeClear: true),
      ]) {
        await f.change(
          target,
          effect: (cap) async {
            expect(
              (await f.fence.readAuthority())!.phase,
              AuthPhase.transitioning,
            );
            expect(f.protection.open, 1);
            expect(f.latch, isNotNull);
            await cap.writeSql((tx) => f.put(tx, target.kind.name));
          },
        );
      }
      await f.change(AuthTransitionTarget.login('A', 'A-2'));
      final transitions = ControllerSessionTransitions(f.controller);
      await SyncOperationAdmission.runAccountChange(
        (guard) async {
          await transitions.officialScope(
            guard,
            'a' * 64,
            readSession: f.readSession,
            effect: () async {
              expect(
                (await f.fence.readAuthority())!.phase,
                AuthPhase.transitioning,
              );
              await guard.write('scope', (tx) async {
                await guard.deactivate(tx);
              });
            },
          );
          return true;
        },
        false,
        refreshScope: () async {},
        checkMemory: () {},
        openStore: () async => f.store,
      );
      expect((await f.fence.readAuthority())!.generation, 6);
      f.protection.strict = false;
      final r = await f.controller.prepare(
        AuthTransitionTarget.officialScope('A', 'A-2', 'b' * 64),
      );
      await expectLater(
        f.controller.run(
          r,
          effect: (_) async {
            fail('effect');
          },
          readSession: f.readSession,
        ),
        throwsA(waitCode('protected_observation_only')),
      );
      // Denied adapter evidence does not confer ownership; fixture owns cleanup.
      f.protection.open = 0;
    },
  );
}
