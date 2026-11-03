import 'dart:async';
import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart' as core;
import 'package:safetyreport/community/auth/authorized_sql.dart';
import 'package:safetyreport/community/auth/product_auth_fence.dart';
import 'package:safetyreport/community/auth/prepared_auth_unit.dart';
import '../../support/authorized_sql_fixture.dart';

class _Forged implements AuthTicket {
  @override
  String get dbUuid => 'db-1';
  @override
  int get authGeneration => 1;
  @override
  String get ownerId => 'A';
  @override
  String get loginInstance => 'A-1';
  @override
  Map<String, Object?> get scope => const {};
}

class _Delayed implements AuthSessionReader {
  _Delayed(this.delegate);
  final AuthSessionReader delegate;
  final entered = Completer<void>(), release = Completer<void>();
  @override
  Future<AuthSessionIdentity?> readIdentity() async {
    entered.complete();
    await release.future;
    return delegate.readIdentity();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AuthorizedSqlFixture f;
  setUp(() async {
    f = AuthorizedSqlFixture();
    await f.open();
  });
  tearDown(() => f.close());
  test(
    'AP01 prepare two live executions with no writer; Start runs original contexts in order',
    () async {
      final order = <String>[];
      final a = f.prepare<String>('a', (s) async {
        order.add('a');
        await s.write<void>((tx, wc) async {
          await s.authority.checkInTx(tx, s.ticket, wc);
          await f.base.put(tx, 'a');
        });
        return 'a';
      });
      final b = f.prepare<String>('b', (s) async {
        order.add('b');
        await s.write<void>((tx, wc) => f.base.put(tx, 'b'));
        return 'b';
      });
      final ta = await a.prepared, tb = await b.prepared;
      expect(f.active, {'a', 'b'});
      expect(f.ports.values.every((p) => p.begin == 0), isTrue);
      expect(ta.authGeneration, tb.authGeneration);
      expect(ta.scope, f.scope);
      expect(() => ta.scope['epoch'] = 2, throwsUnsupportedError);
      expect(f.actuals.length, 2);
      a.start();
      expect(await a.actual, 'a');
      expect(f.active, {'b'});
      b.start();
      expect(await b.actual, 'b');
      expect(order, ['a', 'b']);
      expect(await f.base.keys, ['a', 'b']);
      expect(f.reader.calls, 2);
    },
  );
  test(
    'AP02/AP23 Skip while capture is pending joins actual read; body and permit stay zero',
    () async {
      final reader = _Delayed(f.reader);
      var bodies = 0;
      final a = f.prepare<void>('a', (_) async {
        bodies++;
      }, sessionReader: reader);
      await reader.entered.future;
      a.skip();
      var ended = false;
      a.actual.then((_) => ended = true);
      await Future<void>.value();
      expect(ended, isFalse);
      expect(f.active, {'a'});
      reader.release.complete();
      await a.actual;
      expect(bodies, 0);
      expect(f.port('a').begin, 0);
      expect(f.active, isEmpty);
    },
  );
  test(
    'AP03 opaque ticket cannot move to another execution or adapter; DTO cannot grant',
    () async {
      final a = f.prepare<AuthTicket>('a', (s) async => s.ticket);
      final ta = await a.prepared;
      await f.inUnit('b', (e) async {
        await expectLater(
          f.authority.withAuthWrite(
            ticket: ta,
            execution: e,
            action: (tx, wc) => f.base.put(tx, 'bad'),
          ),
          throwsA(isA<AuthStale>()),
        );
        final own = await f.capture(e);
        await expectLater(
          ProductAuthFence(f.base.store, 'db-1').withAuthWrite(
            ticket: own,
            execution: e,
            action: (tx, wc) => f.base.put(tx, 'bad'),
          ),
          throwsA(isA<AuthStale>()),
        );
        await expectLater(
          f.authority.withAuthWrite(
            ticket: _Forged(),
            execution: e,
            action: (tx, wc) => f.base.put(tx, 'bad'),
          ),
          throwsA(isA<AuthStale>()),
        );
      });
      a.start();
      final expired = await a.actual;
      expect(expired, same(ta));
      await f.inUnit('c', (e) async {
        await expectLater(
          f.authority.withAuthWrite(
            ticket: expired!,
            execution: e,
            action: (tx, wc) => f.base.put(tx, 'bad'),
          ),
          throwsA(isA<AuthStale>()),
        );
      });
      expect(f.ports.values.every((p) => p.begin == 0), isTrue);
      expect(await f.base.keys, isEmpty);
    },
  );
  for (final key in ProductAuthFence.scopeKeys) {
    test(
      'AP05 six-key $key is exact typed and derives from one core snapshot',
      () async {
        await f.inUnit('a', (e) async {
          final bad = {...f.scope, key: key == 'epoch' ? 1.0 : 'other'};
          await expectLater(
            f.authority.captureTicket(f.reader, execution: e, scope: bad),
            throwsA(isA<AuthUnavailable>()),
          );
          final ticket = await f.capture(e);
          expect(ticket.scope, f.scope);
          expect(f.reader.calls, 2);
          expect(f.port('a').begin, 0);
          final field = {
            'fingerprint': 'contributor_fingerprint',
            'dataset': 'dataset_key',
            'connection': 'connection_id',
            'grant': 'consent_grant_id',
            'epoch': 'writer_epoch',
          }[key];
          if (field == null) {
            await f.base.store.setMeta('local_dataset_id', 'changed');
          } else {
            await f.base.store.db.update('context', {
              field: key == 'epoch' ? 2 : 'changed',
            }, where: 'id=1');
          }
          var calls = 0;
          await expectLater(
            f.authority.withAuthWrite(
              ticket: ticket,
              execution: e,
              action: (tx, wc) async {
                calls++;
                await f.base.put(tx, 'bad');
              },
            ),
            throwsA(isA<AuthStale>()),
          );
          expect(calls, 0);
          expect(await f.base.keys, isEmpty);
          expect(f.port('a').end, 1);
        });
      },
    );
  }
  test(
    'AP06 a caught naked/foreign executor check still poisons the original writer',
    () async {
      await f.inUnit('a', (e) async {
        final ticket = await f.capture(e);
        await expectLater(
          f.authority.withAuthWrite(
            ticket: ticket,
            execution: e,
            action: (tx, wc) async {
              try {
                await f.authority.checkInTx(f.base.store.db, ticket, wc);
              } on AuthStale {
                /*caller caught*/
              }
              await f.base.put(tx, 'bad');
            },
          ),
          throwsA(isA<AuthStale>()),
        );
      });
      expect(await f.base.keys, isEmpty);
      expect(f.port('a').begin, 1);
      expect(f.port('a').end, 1);
    },
  );
  test(
    'AP07 timeout wrapper cannot end context or Close before original SQL actually settles',
    () async {
      final started = Completer<void>(), release = Completer<void>();
      final unit = f.prepare<String>('a', (s) async {
        final actual = s.write<void>((tx, wc) async {
          started.complete();
          await release.future;
          await f.base.put(tx, 'actual');
        });
        await started.future;
        await expectLater(
          actual.timeout(Duration.zero),
          throwsA(isA<TimeoutException>()),
        );
        return 'timeout observed';
      });
      await unit.prepared;
      unit.start();
      await started.future;
      await expectLater(
        unit.actual.timeout(Duration.zero),
        throwsA(isA<TimeoutException>()),
      );
      expect(f.active, {'a'});
      expect(f.port('a').open, 1);
      expect(f.port('a').end, 0);
      release.complete();
      expect(await unit.actual, 'timeout observed');
      expect(f.active, isEmpty);
      expect(f.port('a').end, 1);
      expect(await f.base.keys, ['actual']);
    },
  );
  test(
    'AP08 false is an actual rollback then business decline; no Box(false)',
    () async {
      await f.inUnit('a', (e) async {
        final ticket = await f.capture(e);
        await expectLater(
          f.authority.withAuthWrite<bool>(
            ticket: ticket,
            execution: e,
            action: (tx, wc) async {
              await f.base.put(tx, 'bad');
              return false;
            },
          ),
          throwsA(isA<AuthBusinessWriteDeclined>()),
        );
      });
      expect(await f.base.keys, isEmpty);
      expect(f.port('a').end, 1);
    },
  );
  test(
    'AP08 cleanup failure overrides business false and retains its original type',
    () async {
      final p = f.port('a')..failClose = true;
      await f.inUnit('a', (e) async {
        final ticket = await f.capture(e);
        await expectLater(
          f.authority.withAuthWrite<bool>(
            ticket: ticket,
            execution: e,
            action: (tx, wc) async => false,
          ),
          throwsA(
            isA<core.AuthFenceWait>().having(
              (e) => e.code,
              'code',
              'permit_close_unconfirmed',
            ),
          ),
        );
      });
      expect(p.open, 1);
      expect(await f.base.keys, isEmpty);
      p.failClose = false;
      await p.actualTxnEnd('permit-1', 'cleanup');
    },
  );
  test(
    'AP09 nested runner cannot allocate permit and caught failure cannot commit',
    () async {
      final task = f.prepare<void>('a', (s) async {
        await expectLater(
          s.write<void>((tx, wc) async {
            try {
              await s.write<void>((tx, wc) => f.base.put(tx, 'nested'));
            } on AuthStale {
              /*caught*/
            }
            await f.base.put(tx, 'bad');
          }),
          throwsA(isA<AuthStale>()),
        );
      });
      await task.prepared;
      task.start();
      await task.actual;
      expect(await f.base.keys, isEmpty);
      expect(f.port('a').begin, 1);
      expect(f.port('a').end, 1);
    },
  );
  test(
    'AP18 bound V3 helper keeps same executor and original ticket; no nested writer',
    () async {
      final task = f.prepare<void>('a', (s) async {
        await s.write<void>((tx, wc) async {
          await s.requireInTx(tx, wc);
          final state = await authorizedV3State(
            tx: tx,
            writeContext: wc,
            ticket: s.ticket,
            scope: 'test',
          );
          expect(state.executor, same(tx));
          await state.initialize();
          await state.atomic((joined) async {
            await joined.write('fixture', {'v': 1});
          });
        });
      });
      await task.prepared;
      task.start();
      await task.actual;
      expect(f.port('a').begin, 1);
      expect(f.port('a').end, 1);
      expect(
        (await f.base.store.db.query('v3_client_state')).single['key'],
        'fixture',
      );
    },
  );
  test(
    'AP02 group rejects changed prepared generation before any body and joins all Skip',
    () async {
      final group = PreparedAuthGroup<void>();
      var bodies = 0;
      try {
        await group.prepare(
          () => f.prepare<void>('a', (_) async {
            bodies++;
          }),
        );
        await f.base.change(core.AuthTransitionTarget.login('A', 'A-2'));
        await expectLater(
          group.prepare(
            () => f.prepare<void>('b', (_) async {
              bodies++;
            }),
          ),
          throwsA(isA<AuthUnavailable>()),
        );
      } finally {
        await group.close();
      }
      expect(bodies, 0);
      expect(f.active, isEmpty);
      expect(f.ports.values.every((p) => p.begin == 0), isTrue);
    },
  );
  test(
    'AP01/AP10 group starts in fixed order and leaves original views for read-only due',
    () async {
      final group = PreparedAuthGroup<String>();
      final order = <String>[];
      late AuthTicket a, b;
      try {
        a = await group.prepare(
          () => f.prepare<String>('a', (s) async {
            order.add('a');
            return 'a';
          }),
        );
        b = await group.prepare(
          () => f.prepare<String>('b', (s) async {
            order.add('b');
            return 'b';
          }),
        );
        expect(order, isEmpty);
        group.seal();
        expect(await group.runNext(), 'a');
        expect(await group.runNext(), 'b');
        expect(order, ['a', 'b']);
      } finally {
        await group.close();
      }
      expect(group.tickets[0], same(a));
      expect(group.tickets[1], same(b));
      expect(f.active, isEmpty);
      expect(f.reader.calls, 2);
    },
  );
  test(
    'AP23 observer and failed registration settle decisions without a body',
    () async {
      var entered = 0;
      final observer = PreparedAuthUnit.launch<String>(
        enter: (_) async => null,
        authority: f.authority,
        reader: f.reader,
        scope: () async => f.scope,
        body: (_) async {
          fail('observer body');
        },
        track: f.actuals.add,
      );
      await expectLater(observer.prepared, throwsA(isA<AuthUnavailable>()));
      expect(await observer.actual, isNull);
      final failed = PreparedAuthUnit.launch<String>(
        enter: (_) async {
          entered++;
          return null;
        },
        authority: f.authority,
        reader: f.reader,
        scope: () async => f.scope,
        body: (_) async => 'never',
        track: (actual) {
          f.actuals.add(actual);
          throw StateError('registration');
        },
      );
      await expectLater(failed.prepared, throwsStateError);
      await expectLater(failed.actual, throwsStateError);
      expect(entered, 0);
      expect(failed.decided, isTrue);
    },
  );
  test(
    'AP06 bound domain false is latched even if the caller catches it',
    () async {
      final task = f.prepare<void>('a', (s) async {
        await expectLater(
          s.write<void>((tx, wc) async {
            final state = await authorizedV3State(
              tx: tx,
              writeContext: wc,
              ticket: s.ticket,
              scope: 'test',
              transactionCurrent: (_) async => false,
            );
            try {
              await state.atomic((_) async {});
            } on AuthStale {
              /* caught */
            }
            await f.base.put(tx, 'bad');
          }),
          throwsA(isA<AuthStale>()),
        );
      });
      await task.prepared;
      task.start();
      await task.actual;
      expect(await f.base.keys, isEmpty);
    },
  );
  test(
    'AP04/AP09 product reader uses one external snapshot and rejects SQL before secure I/O',
    () async {
      FlutterSecureStorage.setMockInitialValues({
        CommunityAuthService.sessionKey: jsonEncode({
          'user_id': 'A',
          'login_instance': 'A-1',
          'access_token': 'synthetic',
          'refresh_token': 'synthetic',
          'expires_at': 4102444800,
          'state': 'active',
          'connected_at': '2026-10-01T00:00:00Z',
        }),
      });
      final service = CommunityAuthService(
        config: CommunityAuthConfig.validate(
          url: 'https://proj.supabase.test',
          key: 'sb_publishable_test',
        ),
      );
      addTearDown(service.state.dispose);
      final reader = ProductAuthSessionReader(service);
      final session = await reader.readIdentity();
      expect(session!.owner, 'A');
      expect(session.loginInstance, 'A-1');
      await f.inUnit('a', (e) async {
        final ticket = await f.authority.captureTicket(
          reader,
          execution: e,
          scope: f.scope,
        );
        await expectLater(
          f.authority.withAuthWrite<void>(
            ticket: ticket,
            execution: e,
            action: (tx, wc) async {
              try {
                await reader.readIdentity();
              } on AuthStale {
                /* caught */
              }
              await f.base.put(tx, 'bad');
            },
          ),
          throwsA(isA<AuthStale>()),
        );
      });
      expect(await f.base.keys, isEmpty);
    },
  );
  test(
    'AP18 root V3 helper forwards each atomic to original runner without store edits',
    () async {
      final task = f.prepare<void>('a', (s) async {
        final state = authorizedV3StateRoot(
          database: f.base.store.db,
          ticket: s.ticket,
          write: s.write,
          scope: 'test',
        );
        await state.initialize();
        await state.write('one', {'v': 1});
        await state.atomic((joined) async {
          await joined.write('two', {'v': 2});
          await joined.write('three', {'v': 3});
        });
      });
      await task.prepared;
      task.start();
      await task.actual;
      expect(f.port('a').begin, 3);
      expect(f.port('a').end, 3);
      expect(await f.base.store.db.query('v3_client_state'), hasLength(3));
    },
  );
  test(
    'AP08 actual writer-open storage failure is preserved after actual Close',
    () async {
      await f.inUnit('a', (e) async {
        final ticket = await f.capture(e);
        await f.base.store.db.close();
        await expectLater(
          f.authority.withAuthWrite<void>(
            ticket: ticket,
            execution: e,
            action: (tx, wc) async {
              fail('closed writer');
            },
          ),
          throwsA(isA<core.AuthStorageWait>()),
        );
      });
      expect(f.port('a').begin, 1);
      expect(f.port('a').end, 1);
      expect(f.port('a').open, 0);
    },
  );
  test(
    'AP23 Start then immediate Skip never invokes a pre-created body Future',
    () async {
      var bodies = 0;
      final task = f.prepare<String>('a', (_) async {
        bodies++;
        return 'bad';
      });
      await task.prepared;
      task.start();
      task.skip();
      expect(await task.actual, isNull);
      expect(bodies, 0);
      expect(f.port('a').begin, 0);
    },
  );
  test(
    'AP23 controller close seals new writes and joins a running original body',
    () async {
      final group = PreparedAuthGroup<String>();
      final entered = Completer<void>(), release = Completer<void>();
      await group.prepare(
        () => f.prepare<String>('a', (s) async {
          entered.complete();
          await release.future;
          await expectLater(
            Future.sync(() => s.write<void>((tx, wc) => f.base.put(tx, 'bad'))),
            throwsA(isA<AuthStale>()),
          );
          return 'joined';
        }),
      );
      group.seal();
      final running = group.runNext();
      await entered.future;
      var closed = false;
      final closing = group.close().then((_) {
        closed = true;
      });
      await Future<void>.value();
      expect(closed, isFalse);
      expect(f.active, {'a'});
      release.complete();
      expect(await running, 'joined');
      await closing;
      expect(f.active, isEmpty);
      expect(f.port('a').begin, 0);
    },
  );
}
