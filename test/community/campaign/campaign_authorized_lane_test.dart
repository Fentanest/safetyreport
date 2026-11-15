import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/campaign_coordinator.dart';
import 'package:safetyreport/community/campaign/campaign_sender.dart';
import '../../support/product_unit_harness.dart';
import 'campaign_lane_test.dart' as data;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'Fenced U-N cannot initialize schema or request a session; driver remains Running',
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
      var sessions = 0;
      await expectLater(
        h.run('U-N', (session, fence) async {
          await h.native.l.revoke(fence.handle, h.native.req());
          expect((await h.client.heartbeat(h.driverHandle!)).code, 'Running');
          return runCampaignLane(
            store: h.store,
            writeRunner: session.write,
            key: lane.key,
            status: const CampaignStatusInput(
              generation: 1,
              state: 'pending',
              operation: 'collect',
              uploadAllowed: 'allowed',
            ),
            liveAdvertisement: null,
            isStaging: true,
            listItems: () => [],
            now: DateTime.now(),
            sessionFactory: () async {
              sessions++;
              return data.testSession();
            },
            sign: (_) async => data.fakeDer(),
            current: () async => true,
          );
        }),
        throwsA(anything),
      );
      expect(sessions, 0);
      expect(lane.requests, isEmpty);
      expect(await h.native.count('permit'), 0);
      expect(
        (await lane.store.db.query(
          'sqlite_master',
          where: 'name=?',
          whereArgs: ['campaign_runs'],
        )),
        isEmpty,
      );
    },
  );
}
