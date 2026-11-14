import '../../../support/sharing_fixture.dart';
// AP01..AP23 product composition: actual ProductAuthFence + AuthCommitFence +
// M1fAuthWritePort + file SQLite. Only Native transport/session inputs are fake.
import 'dart:async';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart' as core;
import 'package:safetyreport/community/auth/authorized_sql.dart';
import 'package:safetyreport/community/auth/product_auth_fence.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_types.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/campaign/slice/auth_product_adapters.dart';
import 'package:safetyreport/community/campaign/slice/slice_runner.dart';
import 'package:safetyreport/community/campaign/slice/slice_units.dart';
import 'package:safetyreport/community/consent_catchup.dart';
import '../../catchup/catchup_harness.dart' as m2;
import 'control_harness.dart';
import 'fake_native.dart';
import '../../../support/authorized_sql_fixture.dart' show NamedWritePort;

class _Reader implements AuthSessionReader {
  _Reader(this.inner);
  final AuthSessionReader inner;
  int calls = 0;
  Future<void> Function(int)? before;
  @override
  Future<AuthSessionIdentity?> readIdentity() async {
    calls++;
    await before?.call(calls);
    return inner.readIdentity();
  }
}

class _Scoped extends ClosureUnit {
  _Scoped({
    required super.name,
    required super.runFn,
    required super.dueFn,
    required this.requested,
    super.gateFn,
  });
  final Future<Map<String, Object?>> Function() requested;
  @override
  Future<Map<String, Object?>> authScope(SliceContext c) => requested();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late CH n;
  late m2.Harness h;
  late FakeNative native;
  late _Reader reader;
  setUp(() async {
    bindSelectedSharingFixture();
    OwnershipBroker.resetEngineForTest();
    n = await CH.create();
    native = FakeNative(n);
    h = await m2.Harness.create();
    await h.bindDbUuid('dbA');
    reader = _Reader(h.reader);
  });
  tearDown(() async {
    ConsentCatchup.authFenceFactory = null;
    ConsentCatchup.authSessionReader = null;
    ConsentCatchup.standaloneAuthEntry = null;
    await h.dispose();
    await n.dispose();
  });
  CampaignSliceRunner runner(List<SliceUnit> units, {ControlInvoker? invoke}) =>
      CampaignSliceRunner(
        client: CampaignControlClient(
          invoke ?? native.invoke,
          newRequestId: n.req,
        ),
        units: units,
        dbUuid: () async => 'dbA',
        localDbUuid: () => h.store.meta('db_incarnation'),
        authFence: h.fence,
        sessionReader: reader,
        wallMs: () => n.wall,
        newId: n.req,
      );
  Future<Map<String, Object?>> scope() => h.engine().requestedAuthScope();
  _Scoped unit(
    String name,
    Future<UnitRunResult> Function(SliceContext, dynamic, List<Future<Object?>>)
    body, {
    Future<OwnerDue> Function(SliceContext)? due,
    Future<bool> Function(SliceContext)? gate,
  }) => _Scoped(
    name: name,
    requested: scope,
    runFn: body,
    dueFn: due ?? (_) async => const OwnerDue.noWake(),
    gateFn: gate,
  );

  test(
    'AP01/AP04/AP10 each prepared child owns core execution, first body after all pins, due has original views',
    () async {
      final body = <String>[],
          dueViews = <String, AuthTicket>{},
          bodyViews = <String, AuthTicket>{};
      final handles = <String>[];
      var first = true;
      final units = [
        for (final name in ['U-M2', 'U-N'])
          unit(
            name,
            (c, f, ch) async {
              expect(reader.calls, 2);
              expect(core.AuthExecutionContext.current, same(c.execution));
              expect(c.auth, same(c.authSession!.ticket));
              expect(c.execution!.identity.handle, f.handle);
              if (first) {
                first = false;
                expect(
                  await n.count('permit', where: "kind='businessWrite'"),
                  0,
                );
              }
              body.add(name);
              handles.add(f.handle as String);
              bodyViews[name] = c.auth!;
              await c.writeRunner!<void>((tx, wc) async {
                await c.authSession!.requireInTx(tx, wc);
                await tx.insert('meta', {'key': 'product-$name', 'value': '1'});
              });
              return const UnitRunResult(UnitResultKind.progress);
            },
            due: (c) async {
              expect(c.writeRunner, isNull);
              expect(c.execution, isNull);
              dueViews[name] = c.auth!;
              return const OwnerDue.noWake();
            },
          ),
      ];
      final result = await runner(units).runSlice('foreground');
      expect(result.status, SliceStatus.ran);
      expect(body, ['U-M2', 'U-N']);
      expect(handles.toSet().length, 2);
      expect(reader.calls, 2);
      for (final name in body) {
        expect(dueViews[name], same(bodyViews[name]));
      }
      final permits = await n.l.rows('permit', where: "kind='businessWrite'");
      expect(permits, hasLength(2));
      for (final p in permits) {
        expect(p['state'], 'closed');
        expect(handles, contains(p['holder_handle']));
      }
      expect(await n.count('participant', where: "state!='ended'"), 0);
    },
  );
  test(
    'AP02 generation change while preparing prevents EVERY body and joins prepared owners',
    () async {
      var bodies = 0;
      reader.before = (count) async {
        if (count == 2) await h.switchAuth(m2.owner);
      };
      final u = unit('U-M2', (c, f, ch) async {
        bodies++;
        return const UnitRunResult(UnitResultKind.progress);
      });
      final v = unit('U-N', (c, f, ch) async {
        bodies++;
        return const UnitRunResult(UnitResultKind.progress);
      });
      final result = await runner([u, v]).runSlice('foreground');
      expect(result.status, SliceStatus.waiting);
      expect(result.reason, 'stale_auth');
      expect(bodies, 0);
      expect(await n.count('permit'), 0);
      expect(await n.count('participant', where: "state!='ended'"), 0);
    },
  );
  test(
    'AP07 original SQL/Close and unit stay alive after a body timeout wrapper',
    () async {
      final entered = Completer<void>(), release = Completer<void>();
      final r = runner([
        unit('U-N', (c, f, ch) async {
          final actual = c.writeRunner!<void>((tx, wc) async {
            entered.complete();
            await release.future;
            await tx.insert('meta', {
              'key': 'late-actual',
              'value': 'committed',
            });
          });
          await entered.future;
          await expectLater(
            actual.timeout(Duration.zero),
            throwsA(isA<TimeoutException>()),
          );
          return const UnitRunResult(UnitResultKind.noProgress);
        }),
      ]).runSlice('foreground');
      await entered.future;
      await Future<void>.value();
      try {
        expect(await n.count('permit', where: "state!='closed'"), 1);
        expect(native.calls.where((m) => m == 'actualTxnEnd'), isEmpty);
        expect(
          await n.count('participant', where: "is_driver=0 AND state='ended'"),
          0,
        );
      } finally {
        release.complete();
        await r;
      }
      expect(await h.store.meta('late-actual'), 'committed');
      expect(await n.count('permit', where: "state!='closed'"), 0);
      expect(await n.count('participant', where: "state!='ended'"), 0);
    },
  );
  test(
    'AP11 child-only revoke leaves driver live but prevents its next SQL, no driver permit',
    () async {
      final entered = Completer<void>(), release = Completer<void>();
      String? child;
      final c = CampaignControlClient(native.invoke, newRequestId: n.req);
      await c.status();
      final running = runner([
        unit('U-N', (ctx, f, ch) async {
          child = f.handle as String;
          entered.complete();
          await release.future;
          await expectLater(
            ctx.writeRunner!<void>((tx, wc) async {
              fail('fenced SQL');
            }),
            throwsA(
              isA<core.AuthFenceWait>().having(
                (e) => e.code,
                'code',
                'write_not_granted',
              ),
            ),
          );
          return const UnitRunResult(UnitResultKind.waitExternal);
        }),
      ]).runSlice('foreground');
      await entered.future;
      try {
        await c.revoke(child!);
        final drivers = await n.l.rows(
          'participant',
          where: "is_driver=1 AND state='running'",
        );
        expect(drivers, hasLength(1));
      } finally {
        release.complete();
        await running;
      }
      expect(await n.count('permit', where: "kind='businessWrite'"), 0);
      expect(await n.count('participant', where: "state!='ended'"), 0);
    },
  );
  test(
    'AP08/AP23 unknown Close leaves ancestors Pending, no premature End, original cleanup can retry',
    () async {
      var failClose = true;
      Future<Map<Object?, Object?>?> invoker(String m, Map<String, Object?> a) async {
        if (m == 'actualTxnEnd' && failClose) {
          return <Object?, Object?>{
            'protocol': 1,
            'code': 'Busy',
            'grant': false,
          };
        }
        return native.invoke(m, a);
      }
      final result = await runner([
        unit('U-N', (c, f, ch) async {
          await c.writeRunner!<void>(
            (tx, wc) => tx
                .insert('meta', {'key': 'pending-close', 'value': 'committed'})
                .then((_) {}),
          );
          return const UnitRunResult(UnitResultKind.progress);
        }),
      ], invoke: invoker).runSlice('foreground');
      expect(result.reason, 'cleanup_pending');
      expect(await h.store.meta('pending-close'), 'committed');
      expect(
        native.calls.where((m) => m == 'end'),
        isEmpty,
        reason: 'no unit End before original Close confirmation',
      );
      expect(await n.count('permit', where: "state!='closed'"), 1);
      failClose = false;
      await OwnershipBroker.engine.retryPendingCleanups();
      await OwnershipBroker.engine.retryPendingCleanups();
      expect(await n.count('permit', where: "state!='closed'"), 0);
      expect(await n.count('participant', where: "state!='ended'"), 0);
    },
  );
  test(
    'AP23 lost fresh child entry never captures or runs body; owned no-body cleanup only',
    () async {
      var lost = false, bodies = 0;
      Future<Map<Object?, Object?>?> invoke(String method, Map<String, Object?> args) async {
        final reply = await native.invoke(method, args);
        if (method == 'enterUnit' && !lost) {
          final rows = await n.l.rows(
            'participant',
            where: 'handle=?',
            args: [args['handle']],
          );
          if (rows.single['is_driver'] == 0) {
            lost = true;
            throw PlatformException(code: 'Unavailable');
          }
        }
        return reply;
      }
      final result = await runner([
        unit('U-M2', (c, f, ch) async {
          bodies++;
          return const UnitRunResult(UnitResultKind.progress);
        }),
      ], invoke: invoke).runSlice('foreground');
      expect(result.status, SliceStatus.waiting);
      expect(lost, isTrue);
      expect(bodies, 0);
      expect(reader.calls, 0);
      expect(await n.count('permit'), 0);
      expect(await n.count('participant', where: "state!='ended'"), 0);
    },
  );
  test(
    'AP21 app/Worker factories register lazily and supply the actual product delegate',
    () async {
      registerAuthProductConsumers();
      expect(native.calls, isEmpty);
      expect(ConsentCatchup.authFenceFactory, isNotNull);
      final port = ConsentCatchup.authFenceFactory!(h.store, 'dbA');
      expect(port, isA<ProductAuthFence>());
      for (final file in [
        'lib/main.dart',
        'lib/services/background_login_check.dart',
      ]) {
        final source = File(file).readAsStringSync();
        expect(
          source,
          contains(
            'registerM1fAuthProduct(openStore: openCommunityStoreForBackground)',
          ),
        );
        expect(source, contains('registerAuthProductConsumers();'));
      }
    },
  );
  test(
    'AP21 old lazy factory and opaque ticket do not adopt a replacement DB at the same generation',
    () async {
      var creates = 0;
      final lazy = LazyProductAuthFence(
        h.store,
        () => (store, uuid) {
          creates++;
          return ProductAuthFence(store, uuid);
        },
      );
      late AuthTicket original;
      final first = NamedWritePort('first')..uuid = 'dbA';
      await core.AuthExecutionContext.run(first, (e) async {
        original = await lazy.captureTicket(
          reader,
          execution: e,
          scope: await scope(),
        );
      });
      final before = await h.store.db.query('auth_authority');
      await h.store.setMeta('db_incarnation', 'replacement');
      final second = NamedWritePort('second')..uuid = 'replacement';
      await core.AuthExecutionContext.run(second, (e) async {
        await expectLater(
          lazy.captureTicket(reader, execution: e, scope: await scope()),
          throwsA(isA<AuthUnavailable>()),
        );
        await expectLater(
          lazy.withAuthWrite<void>(
            ticket: original,
            execution: e,
            action: (tx, wc) async {
              fail('old factory write');
            },
          ),
          throwsA(isA<AuthStale>()),
        );
      });
      expect(creates, 1);
      expect(first.begin, 0);
      expect(second.begin, 0);
      expect(await h.store.db.query('auth_authority'), before);
    },
  );
}
