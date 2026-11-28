import 'dart:async';
import 'dart:isolate';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/cloud_availability.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../fake_account.dart';
import 'auth_fence_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FenceFixture f;
  setUp(() async {
    f = FenceFixture();
    await f.open();
  });
  tearDown(() async => f.close());
  test(
    'A01 T_begin closes old ticket; pending survives storage failure',
    () async {
      late AuthTicket old;
      await AuthExecutionContext.run(f.native, (e) async {
        old = await f.ticket(e);
      });
      final r = await f.controller.prepare(
        AuthTransitionTarget.login('B', 'B-1'),
      );
      await expectLater(
        f.controller.run(
          r,
          effect: (_) async {
            throw StateError('crash');
          },
          readSession: f.readSession,
        ),
        throwsStateError,
      );
      expect((await f.fence.readAuthority())!.phase, AuthPhase.transitioning);
      await AuthExecutionContext.run(f.native, (e) async {
        await expectLater(f.ticket(e), throwsA(waitCode('auth_unavailable')));
        await expectLater(
          f.fence.withAuthWrite(
            ticket: old,
            action: (tx, w) => f.put(tx, 'bad'),
          ),
          throwsA(waitCode('auth_ticket_required')),
        );
      });
      expect(await f.keys, isEmpty);
    },
  );
  test('A03/A04 A B A changes cannot revive first A ticket', () async {
    // Hold only the trusted entered-unit adapter; transition controller refuses
    // same-zone units, so an independent root zone performs the transition.
    final go = Completer<void>(), changed = Completer<void>();
    final old = AuthExecutionContext.run(f.native, (e) async {
      final t = await f.ticket(e);
      go.complete();
      await changed.future;
      await expectLater(
        f.fence.withAuthWrite(ticket: t, action: (tx, w) => f.put(tx, 'old')),
        throwsA(waitCode('stale_auth')),
      );
    });
    await go.future;
    await f.change(AuthTransitionTarget.login('B', 'B-1'));
    await f.change(AuthTransitionTarget.login('A', 'A-2'));
    changed.complete();
    await old;
    expect((await f.fence.readAuthority())!.generation, 3);
    await AuthExecutionContext.run(f.native, (e) async {
      final t = await f.ticket(e);
      await f.fence.withAuthWrite(
        ticket: t,
        action: (tx, w) => f.put(tx, 'fresh'),
      );
    });
    expect(await f.keys, ['fresh']);
  });
  test('A05 delayed external snapshot opens no DB transaction', () async {
    final entered = Completer<void>(), release = Completer<void>();
    final capture = AuthExecutionContext.run(
      f.native,
      (e) => f.fence.captureTicket(
        execution: e,
        readSession: () async {
          expect(AuthCommitFence.sqlActive, isFalse);
          entered.complete();
          await release.future;
          return f.session;
        },
      ),
    );
    await entered.future;
    final other = await databaseFactoryFfi.openDatabase(
      f.store.db.path,
      options: OpenDatabaseOptions(singleInstance: false),
    );
    try {
      await other.insert('probe', {'k': 'independent', 'v': '1'});
      expect(await other.query('auth_authority'), hasLength(1));
    } finally {
      await other.close();
    }
    release.complete();
    await capture;
    expect(f.native.begin, 0);
  });
  test(
    'A02 actual writer precedes T_begin on a second SQLite connection',
    () async {
      final held = Completer<void>(), release = Completer<void>();
      final writer = AuthExecutionContext.run(f.native, (e) async {
        final t = await f.ticket(e);
        await f.fence.withAuthWrite(
          ticket: t,
          action: (tx, w) async {
            await f.put(tx, 'old-valid');
            held.complete();
            await release.future;
          },
        );
      });
      await held.future;
      final messages = ReceivePort();
      await Isolate.spawn(_otherWriter, (f.store.db.path, messages.sendPort));
      final stream = StreamIterator(messages);
      expect(await stream.moveNext(), isTrue);
      expect(stream.current, 'attempt');
      release.complete();
      await writer;
      expect(await stream.moveNext(), isTrue);
      expect(stream.current, 'committed');
      await stream.cancel();
      messages.close();
      expect(await f.keys, ['old-valid']);
    },
  );
  test(
    'A06 pending storage leaves DB readable and protection/latch held',
    () async {
      final held = Completer<void>(), release = Completer<void>();
      final change = f.change(
        AuthTransitionTarget.login('B', 'B-1'),
        effect: (_) async {
          held.complete();
          await release.future;
        },
      );
      await held.future;
      expect(f.protection.open, 1);
      expect(f.latch, isNotNull);
      expect((await f.fence.readAuthority())!.phase, AuthPhase.transitioning);
      await AuthExecutionContext.run(f.native, (e) async {
        await expectLater(f.ticket(e), throwsA(waitCode('auth_unavailable')));
      });
      release.complete();
      await change;
      expect(f.protection.open, 0);
    },
  );
  for (final stage in ['G5', 'G6', 'G14']) {
    test('A07 stable non-null $stage stage SQL succeeds', () async {
      await AuthExecutionContext.run(f.native, (e) async {
        final t = await f.ticket(e);
        expect(t.authGeneration, 1);
        await f.fence.withAuthWrite(
          ticket: t,
          rules: AuthWriteRules(
            before: (tx, w) async {
              expect(await tx.query('probe'), isEmpty);
            },
            after: (tx, w) async {
              expect(await tx.query('probe'), hasLength(1));
            },
          ),
          action: (tx, w) => f.put(tx, stage),
        );
      });
      expect(await f.keys, [stage]);
    });
    test('A08 auth change rejects $stage before any stage SQL', () async {
      final ready = Completer<void>(), go = Completer<void>();
      final write = AuthExecutionContext.run(f.native, (e) async {
        final t = await f.ticket(e);
        ready.complete();
        await go.future;
        await expectLater(
          f.fence.withAuthWrite(ticket: t, action: (tx, w) => f.put(tx, stage)),
          throwsA(waitCode('stale_auth')),
        );
      });
      await ready.future;
      await f.change(AuthTransitionTarget.logout());
      go.complete();
      await write;
      expect(await f.keys, isEmpty);
    });
  }
  for (final stage in [
    'X1',
    'X2',
    'X3',
    'X4',
    'X5',
    'lease-acquire',
    'lease-renew',
    'lease-release',
    'retry',
  ]) {
    test(
      'A09/A28 $stage keeps valid batch; stale next batch rolls back',
      () async {
        final ready = Completer<void>(), go = Completer<void>();
        final write = AuthExecutionContext.run(f.native, (e) async {
          final t = await f.ticket(e);
          await f.fence.withAuthWrite(
            ticket: t,
            action: (tx, w) => f.put(tx, '$stage-1'),
          );
          ready.complete();
          await go.future;
          await expectLater(
            f.fence.withAuthWrite(
              ticket: t,
              action: (tx, w) => f.put(tx, '$stage-2'),
            ),
            throwsA(waitCode('stale_auth')),
          );
        });
        await ready.future;
        await f.change(AuthTransitionTarget.logout());
        go.complete();
        await write;
        expect(await f.keys, ['$stage-1']);
        expect(f.native.open, 0);
      },
    );
  }
  test(
    'A10 absent provider/null ticket/row/missing identity never defaults',
    () async {
      await expectLater(
        AuthExecutionContext.run(null, (e) async {}),
        throwsA(waitCode('native_execution_unavailable')),
      );
      await expectLater(
        f.fence.withAuthWrite(
          ticket: null,
          action: (tx, w) => f.put(tx, 'bad'),
        ),
        throwsA(waitCode('auth_ticket_required')),
      );
      await AuthExecutionContext.run(f.native, (e) async {
        f.session = const ExternalAuthSession(ownerId: 'A', usable: true);
        await expectLater(
          f.ticket(e),
          throwsA(waitCode('auth_session_unavailable')),
        );
        f.session = const ExternalAuthSession(
          ownerId: 'A',
          loginInstance: 'A-1',
          usable: true,
        );
        await f.store.db.delete('auth_authority');
        await expectLater(f.ticket(e), throwsA(waitCode('auth_unavailable')));
      });
      expect(await f.keys, isEmpty);
    },
  );
  test(
    'A11/A22 reopen retains generation, old process/incarnation denied',
    () async {
      await f.seedAuthority(g: 7);
      final ready = Completer<void>(), go = Completer<void>();
      final old = AuthExecutionContext.run(f.native, (e) async {
        final t = await f.ticket(e);
        ready.complete();
        await go.future;
        await expectLater(
          f.fence.withAuthWrite(ticket: t, action: (tx, w) => f.put(tx, 'old')),
          throwsA(waitCode('stale_execution')),
        );
      });
      await ready.future;
      f.native.process = 'process-2';
      go.complete();
      await old;
      expect((await f.fence.readAuthority())!.generation, 7);
      await AuthExecutionContext.run(f.native, (e) async {
        final t = await f.ticket(e);
        await f.store.setMeta('db_incarnation', 'db-2');
        await expectLater(
          f.fence.withAuthWrite(
            ticket: t,
            action: (tx, w) => f.put(tx, 'copy'),
          ),
          throwsA(waitCode('db_replaced')),
        );
      });
      expect((await f.fence.readAuthority())!.dbUuid, 'db-1');
      expect(await f.keys, isEmpty);
    },
  );
  test(
    'A19 false or nth SQL failure rolls every prior mutation back',
    () async {
      await AuthExecutionContext.run(f.native, (e) async {
        final t = await f.ticket(e);
        for (final n in [1, 2, 3]) {
          await expectLater(
            f.fence.withAuthWrite(
              ticket: t,
              action: (tx, w) async {
                for (var i = 0; i < 4; i++) {
                  if (i == n) {
                    await tx.execute(
                      'INSERT INTO missing_sql_fault(value) VALUES(1)',
                    );
                  }
                  await f.put(tx, '$i');
                }
              },
            ),
            throwsA(isA<AuthStorageWait>()),
          );
          expect(await f.keys, isEmpty);
        }
        await expectLater(
          f.fence.withAuthWrite(
            ticket: t,
            action: (tx, w) async {
              await f.put(tx, 'false');
              return false;
            },
          ),
          throwsA(waitCode('write_declined')),
        );
      });
      expect(await f.keys, isEmpty);
      expect(f.native.end, 4);
    },
  );
  test('A20/A21 stop/replayed permit opens no transaction or action', () async {
    await AuthExecutionContext.run(f.native, (e) async {
      final t = await f.ticket(e);
      f.native.replay = true;
      await expectLater(
        f.fence.withAuthWrite(
          ticket: t,
          action: (tx, w) => f.put(tx, 'replay'),
        ),
        throwsA(waitCode('write_observation_only')),
      );
      f.native.replay = false;
      f.native.stop = true;
      await expectLater(
        f.fence.withAuthWrite(ticket: t, action: (tx, w) => f.put(tx, 'stop')),
        throwsA(waitCode('write_not_granted')),
      );
    });
    expect(await f.keys, isEmpty);
    expect(f.native.end, 0);
  });
  test('A21 timeout observer never closes actual write early', () async {
    final held = Completer<void>(), release = Completer<void>();
    final actual = AuthExecutionContext.run(f.native, (e) async {
      final t = await f.ticket(e);
      await f.fence.withAuthWrite(
        ticket: t,
        action: (tx, w) async {
          held.complete();
          await release.future;
          await f.put(tx, 'once');
        },
      );
    });
    await held.future;
    await expectLater(
      actual.timeout(Duration.zero),
      throwsA(isA<TimeoutException>()),
    );
    expect(f.native.end, 0);
    expect(f.native.open, 1);
    release.complete();
    await actual;
    expect(f.native.end, 1);
    expect(await f.keys, ['once']);
  });
  test(
    'A23/A24 helper shares context; external/foreign/nested rejected',
    () async {
      final other = await databaseFactoryFfi.openDatabase(
        '${f.dir.path}/other.db',
      );
      await AuthExecutionContext.run(f.native, (e) async {
        final t = await f.ticket(e);
        await f.fence.withAuthWrite(
          ticket: t,
          action: (tx, w) async {
            await f.fence.requireAuthInTx(tx, t, w);
            await expectLater(
              f.fence.requireAuthInTx(other, t, w),
              throwsA(waitCode('write_context_required')),
            );
            await expectLater(
              f.fence.withAuthWrite(ticket: t, action: (tx, w) async {}),
              throwsA(waitCode('nested_auth_write')),
            );
            expect(
              () => AuthCommitFence.requireOutsideSql(),
              throwsA(waitCode('external_io_inside_auth_sql')),
            );
            await f.put(tx, 'helper');
          },
        );
        await expectLater(
          f.fence.requireAuthInTx(f.store.db, t, null),
          throwsA(waitCode('write_context_required')),
        );
      });
      await other.close();
      expect(f.native.begin, 1);
      expect(f.native.end, 1);
    },
  );
  test('gate refresh inside auth SQL rejects through its Future', () async {
    SharedPreferences.setMockInitialValues({});
    setUpSecureStorage();
    final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
    final server = FakeAccountServer();
    final gate = CommunityGate(
      config: testAuthConfig(),
      auth: auth,
      accountClient: server.accountClient(),
      configStatus: () => 'ok',
      appMode: () => 'standalone',
      officialAccountId: () async => 'test-user',
      checkDataOwner: ownerOk,
      deviceLabel: () => 'test phone',
    );
    addTearDown(gate.dispose);
    var ran = false;

    await AuthExecutionContext.run(f.native, (e) async {
      final ticket = await f.ticket(e);
      await f.fence.withAuthWrite(
        ticket: ticket,
        action: (tx, _) async {
          Future<T> unexpectedWrite<T>(Future<T> Function(Transaction) body) {
            fail('refresh must leave before using the operation writer');
          }

          await CloudAvailability.withWriteExecutor(unexpectedWrite, () async {
            final forAwait = gate.refreshNow();
            await expectLater(
              forAwait,
              throwsA(waitCode('external_io_inside_auth_sql')),
            );
            final caught = await gate.refreshNow().then<Object>(
              (verdict) => verdict,
            ).catchError((Object error) => error);
            expect(caught, waitCode('external_io_inside_auth_sql'));
            final independent = AuthExecutionContext.runOutsideUnit(() async {
              ran = true;
            });
            await expectLater(
              independent,
              throwsA(waitCode('external_io_inside_auth_sql')),
            );
          });
          await expectLater(
            gate.refreshAfterChange(),
            throwsA(waitCode('external_io_inside_auth_sql')),
          );
          expect(server.requests, isEmpty);
        },
      );
    });
    expect(ran, isFalse);
    expect((await gate.refreshNow()).canEnter, isTrue);
    expect(server.statusCalls, 1);
  });

  test(
    'A17 same sync zone reuse only; lease and workgen both checked',
    () async {
      await SyncOperationAdmission.run(
        () async {
          await AuthExecutionContext.run(f.native, (e) async {
            final t = await f.ticket(e);
            final account = SyncOperationAdmission.accountFence(
              f.store,
              f.fence,
              t,
            )!;
            await SyncOperationAdmission.run(
              () async {},
              false,
              openStore: () async => f.store,
            );
            await f.fence.withAuthWrite(
              ticket: t,
              action: (tx, w) async {
                await account.requireInTx(tx, w);
                await f.put(tx, 'valid');
              },
            );
            await f.store.setMeta('work_generation', '99');
            await expectLater(
              f.fence.withAuthWrite(
                ticket: t,
                action: (tx, w) async {
                  await f.put(tx, 'bad');
                  await account.requireInTx(tx, w);
                },
              ),
              throwsStateError,
            );
          });
        },
        false,
        openStore: () async => f.store,
      );
      expect(await f.keys, ['valid']);
    },
  );
  test(
    'A24 helper binding expires with actual Future, including retained child zones',
    () async {
      final release = Completer<void>();
      late Future<void> child;
      await AuthExecutionContext.run(f.native, (e) async {
        final ticket = await f.ticket(e);
        await f.fence.withAuthWrite(
          ticket: ticket,
          action: (tx, w) async {
            w.requireBoundExecutor(tx, ticket);
            child = () async {
              await release.future;
              expect(
                () => w.requireBoundExecutor(tx, ticket),
                throwsA(waitCode('write_context_required')),
              );
            }();
          },
        );
        release.complete();
        await child;
      });
    },
  );
}

Future<void> _otherWriter((String, SendPort) args) async {
  sqfliteFfiInit();
  final other = await databaseFactoryFfi.openDatabase(
    args.$1,
    options: OpenDatabaseOptions(singleInstance: false),
  );
  try {
    await other.execute('PRAGMA busy_timeout=30000');
    args.$2.send('attempt');
    await other.transaction((tx) async {
      if ((await tx.query('probe')).length != 1) {
        throw StateError('old commit missing');
      }
      await tx.update('auth_authority', {
        'auth_generation': 2,
        'phase': 'transitioning',
        'pending_op_id': 'op',
        'transition_kind': 'logout',
        'target_descriptor': '{}',
      }, where: 'id=1');
    }, exclusive: true);
    args.$2.send('committed');
  } catch (e) {
    args.$2.send('error:$e');
  } finally {
    await other.close();
  }
}
