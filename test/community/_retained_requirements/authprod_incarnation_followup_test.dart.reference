import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/catchup/auth_fence_port.dart';
import 'package:safetyreport/community/catchup/catchup_model.dart';
import 'package:sqflite/sqflite.dart' show DatabaseExecutor;

import 'catchup_harness.dart';

/// Fault injection surrounds the actual product/core guard; it never supplies
/// authority. Observing the callback error distinguishes M2's explicit reread
/// from the core post-check, even though both ultimately roll the SQL back.
class _RereadProbe implements AuthFencePort {
  _RereadProbe(this.inner);
  final AuthFencePort inner;
  int captures = 0, checks = 0;
  Object? callbackFailure;

  @override
  Future<AuthTicket> captureTicket(
    AuthSessionReader reader, {
    required AuthExecutionContext execution,
    required Map<String, Object?> scope,
  }) {
    captures++;
    return inner.captureTicket(reader, execution: execution, scope: scope);
  }

  @override
  Future<T> withAuthWrite<T>({
    required AuthTicket ticket,
    required AuthExecutionContext execution,
    required AuthSqlAction<T> action,
  }) => inner.withAuthWrite<T>(
    ticket: ticket,
    execution: execution,
    action: (tx, wc) async {
      try {
        return await action(tx, wc);
      } catch (e) {
        callbackFailure = e;
        rethrow;
      }
    },
  );

  @override
  Future<void> checkInTx(
    DatabaseExecutor tx,
    AuthTicket ticket,
    AuthWriteContext wc,
  ) async {
    await inner.checkInTx(tx, ticket, wc);
    if (++checks == 1) {
      // Core precheck just validated dbX. The next statement in _wtx must
      // independently reread the canonical marker before any business SQL.
      await tx.update(
        'meta',
        {'value': 'replacement'},
        where: 'key=?',
        whereArgs: ['db_incarnation'],
      );
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Harness h;
  setUp(() async => h = await Harness.create());
  tearDown(() => h.dispose());

  test(
    'P3-2 prepared ticket then DB replacement immediately before writer',
    () async {
      await h.schedule();
      await h.journal('r-1', 1, grant: 'g0');
      final before = await h.immutableProjection();
      final authority = await h.rows('SELECT * FROM auth_authority');
      final probe = HookFence(
        h.fence,
        beforeWrite: (n) async {
          expect(n, 1);
          await h.store.setMeta('db_incarnation', 'replacement');
        },
      );
      final result = await h.run(eng: h.engine(fenceOverride: probe));
      expect(result.outcome, CatchupOutcome.wait);
      expect(result.reason, 'write_denied');
      expect(result.detail, 'db_mismatch|replacement');
      expect(probe.writes, 1);
      expect(
        probe.checks,
        0,
        reason: 'actual core precheck rejects before M2 SQL',
      );
      expect(await h.store.meta('db_incarnation'), 'replacement');
      expect(await h.immutableProjection(), before);
      expect(await h.rows('SELECT * FROM auth_authority'), authority);
      expect(await h.passOf(), isNull);
      expect(await h.rows('SELECT * FROM campaign_runs'), isEmpty);
    },
  );

  test(
    'P3-2 _wtx rereads incarnation after core check and rolls back before body',
    () async {
      await h.schedule();
      await h.journal('r-1', 1, grant: 'g0');
      final before = await h.immutableProjection();
      final authority = await h.rows('SELECT * FROM auth_authority');
      final probe = _RereadProbe(h.fence);
      final result = await h.run(eng: h.engine(fenceOverride: probe));
      expect(probe.captures, 1);
      expect(probe.checks, 1, reason: 'reject before body and post-check');
      expect(
        probe.callbackFailure,
        isA<DbIdentityDenied>().having(
          (e) => e.observed,
          'observed',
          'replacement',
        ),
      );
      expect(result.outcome, CatchupOutcome.wait);
      expect(result.reason, 'write_denied');
      expect(result.detail, 'db_mismatch|replacement');
      expect(
        await h.store.meta('db_incarnation'),
        'dbX',
        reason: 'fault rolled back',
      );
      expect(await h.immutableProjection(), before);
      expect(await h.rows('SELECT * FROM auth_authority'), authority);
      expect(await h.passOf(), isNull);
      expect(await h.rows('SELECT * FROM campaign_runs'), isEmpty);
    },
  );
}
