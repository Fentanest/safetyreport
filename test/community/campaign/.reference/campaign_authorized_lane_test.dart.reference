import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart' as core;
import 'package:safetyreport/community/campaign/campaign_coordinator.dart';
import 'package:safetyreport/community/campaign/campaign_sender.dart';
import 'package:safetyreport/community/campaign/campaign_store.dart';
import 'package:safetyreport/community/campaign/manifest.dart';
import 'package:safetyreport/community/capture/raw_capture_source.dart';
import 'package:safetyreport/community/v3/wire.dart';
import '../../support/product_unit_harness.dart';
import 'campaign_lane_test.dart' as data;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'U-N real product writer reaches W4, envelope, manifest and commit; HTTP holds no permit',
    () async {
      final lane = await data.openLane(
        intercept: (_) async {
          expect(core.AuthWriteContext.current, isNull);
          return null;
        },
      );
      final h = ProductUnitHarness();
      await h.openBorrowed(
        lane.store.db,
        owner: lane.key.accountId,
        context: data.liveCtx(),
        local: lane.key.localDatasetId,
      );
      addTearDown(h.close);
      var seq = 0;
      final result = await h.run(
        'U-N',
        (session, fence) => runCampaignLane(
          store: h.store,
          writeRunner: session.write,
          key: lane.key,
          status: const CampaignStatusInput(
            generation: 1,
            state: 'pending',
            operation: 'collect',
            uploadAllowed: 'allowed',
          ),
          liveAdvertisement: const {
            'ingest': {
              'contracts': [3],
            },
          },
          isStaging: false,
          listItems: () => [
            CampaignItem(
              sourceReportKey: v3SourceKey('r-camp-1'),
              rawSha256: (lane.snapshot['raw'] as Map)['sha256'] as String,
              supplementSha256: lane.snapshot['supplement_sha256'] as String?,
              contentRevision: 1,
              state: 'candidate',
              exclusionReason: null,
            ),
          ],
          now: DateTime.now().toUtc(),
          sessionFactory: () async => data.testSession(),
          sign: (_) async => data.fakeDer(),
          sequenceAllocator: () async => ++seq,
          loadRaw: (_) async =>
              RawSnapshotLoad(RawSnapshotState.ready, lane.snapshot),
          api: lane.api,
          sessionOwner: () async => lane.key.accountId,
          sessionLoginEpoch: () async => 'A-1',
          current: () async =>
              (await h.client.heartbeat(fence.handle)).code == 'Running',
        ),
      );
      expect(result.decision, CampaignSendDecision.sent, reason: result.fault);
      expect(result.committed, isTrue);
      final run = await CampaignStore(h.store.db).loadRun(lane.key);
      expect(run!.checkpoint['commit_acked'], isTrue);
      expect(run.leaseOwner, isNull);
      expect(await h.store.leaseRow('upload'), isNull);
      final permits = await h.native.l.rows('permit');
      expect(permits, isNotEmpty);
      expect(
        permits.every(
          (r) => r['holder_handle'] == h.unitHandle && r['state'] == 'closed',
        ),
        isTrue,
      );
    },
  );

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
