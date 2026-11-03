import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart' as core;
import 'package:safetyreport/community/auth/authorized_sql.dart' as auth;
import 'package:safetyreport/community/campaign/slice/product_slice_units.dart';
import '../../../support/product_unit_harness.dart';
import '../campaign_lane_test.dart' as data;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'session delegation preserves original unit, store, reader and HTTP current without acquiring a writer',
    () async {
      final lane = await data.openLane();
      final h = ProductUnitHarness();
      await h.openBorrowed(
        lane.store.db,
        owner: lane.key.accountId,
        context: data.liveCtx(),
        local: lane.key.localDatasetId,
      );
      addTearDown(h.close);
      var calls = 0;
      final issued = data.testSession();
      await h.run<void>('U-N', (originalUnit, fence) async {
        final expectedContext = data.liveCtx();
        Future<bool> expectedCurrent() async => true;
        final io = SliceProductIo(
          sessionReader: h.auth.reader,
          issueSession:
              ({
                required store,
                required unit,
                required key,
                required context,
                required client,
                required api,
                required current,
                required readIdentity,
              }) async {
                calls++;
                expect(identical(unit, originalUnit), isTrue);
                expect(identical(store, h.store), isTrue);
                expect(identical(key, lane.key), isTrue);
                expect(identical(context, expectedContext), isTrue);
                expect(identical(client, lane.mockClient), isTrue);
                expect(identical(api, lane.api), isTrue);
                expect(identical(current, expectedCurrent), isTrue);
                expect((await readIdentity())!.owner, unit.ticket.ownerId);
                expect(
                  (await readIdentity())!.loginInstance,
                  unit.ticket.loginInstance,
                );
                expect(core.AuthWriteContext.current, isNull);
                expect(await h.native.count('permit'), 0);
                return issued;
              },
        );
        expect(calls, 0); // constructing the descriptor/service does no I/O
        final result = await io.issue(
          store: h.store,
          unit: originalUnit,
          key: lane.key,
          context: expectedContext,
          client: lane.mockClient,
          api: lane.api,
          current: expectedCurrent,
        );
        expect(identical(result, issued), isTrue);
      });
      expect(calls, 1);
      expect(lane.requests, isEmpty);
      expect(await h.native.count('permit'), 0);
    },
  );

  test('missing issuer is unavailable before session, HTTP or SQL', () async {
    final lane = await data.openLane();
    final h = ProductUnitHarness();
    await h.openBorrowed(
      lane.store.db,
      owner: lane.key.accountId,
      context: data.liveCtx(),
      local: lane.key.localDatasetId,
    );
    addTearDown(h.close);
    await h.run<void>('U-N', (unit, fence) async {
      final io = SliceProductIo(sessionReader: h.auth.reader);
      await expectLater(
        io.issue(
          store: h.store,
          unit: unit,
          key: lane.key,
          context: data.liveCtx(),
          client: lane.mockClient,
          api: lane.api,
          current: () async => true,
        ),
        throwsA(
          isA<auth.AuthUnavailable>().having(
            (e) => e.reason,
            'reason',
            'slice_session_issuer_unavailable',
          ),
        ),
      );
    });
    expect(lane.requests, isEmpty);
    expect(await h.native.count('permit'), 0);
  });
}
