import '../../support/campaign_lane_sql_fixture.dart';
import 'dart:async';
import 'package:safetyreport/community/campaign/campaign_store.dart';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/campaign/campaign_coordinator.dart';
import 'package:safetyreport/community/campaign/campaign_sender.dart';
import 'package:safetyreport/community/campaign/manifest.dart';
import 'package:safetyreport/community/capture/raw_capture_source.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'campaign_lane_test.dart' as fixture;

void main() {
  for (final cached in [false, true]) {
    test(
      'I10 real runCampaignLane preserves target after head loss cached=$cached',
      () async {
        var fail = true, ingestSigns = 0, sequence = 1000;
        final lane = await fixture.openLane(
          intercept: (request) async {
            if (fail &&
                (cached
                    ? request.url.path.endsWith('/receipts')
                    : request.url.path.endsWith('/community-ingest-v3'))) {
              fail = false;
              throw TimeoutException(
                'synthetic interrupted production campaign',
              );
            }
            return null;
          },
        );
        var store = lane.store;
        Future<CampaignSendResult> send(int attempt) => algorithmCampaignLane(
          key: lane.key,
          status: CampaignStatusInput(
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
          now: DateTime.now().toUtc().add(Duration(minutes: 16 * attempt)),
          // Exercise the frozen-commit boundary explicitly: shared status now
          // leaves enough wire budget to finish in the old default slice.
          budget: !cached && attempt == 1
              ? const CampaignSliceBudget(maxRequests: 3)
              : const CampaignSliceBudget(),
          sessionFactory: () async => fixture.testSession(),
          sign: (bytes) async {
            if ((jsonDecode(utf8.decode(bytes)) as Map)['route'] ==
                '/community-ingest-v3') {
              ingestSigns++;
            }
            return fixture.fakeDer();
          },
          sequenceAllocator: () async => ++sequence,
          loadRaw: (_) async =>
              RawSnapshotLoad(RawSnapshotState.ready, lane.snapshot),
          store: store,
          httpClient: lane.counting,
          token: ({rejected}) async => 'tok-test',
          sessionOwner: () async => lane.key.accountId,
          sessionLoginEpoch: () async => 'e1',
          current: () async => true,
        );
        final first = await send(0);
        expect(first.committed, false);
        final ingests = lane.requests
            .where((r) => r.url.path.endsWith('/community-ingest-v3'))
            .toList();
        expect(ingests, hasLength(1));
        final body = fixture.decodeBody(ingests.single);
        final id =
            ((body['events'] as List).single as Map)['event_id'] as String;
        final scope = v3StateScope(
          owner: lane.key.accountId,
          dataset: lane.key.datasetKey,
          local: 'local-1',
        );
        var state = SqlV3State(store.db, scope);
        if (cached) {
          expect(await state.read('ack:$id'), isNotNull);
          // Model the valid ACK+pending boundary as well as headless tracking.
          await state.write('batch:$id', body);
        } else {
          expect(await state.read('batch:$id'), body);
        }
        await state.remove('head:campaign:1:r-camp-1');
        final path = store.path;
        await CommunityStore.closeForTest(path);
        store = await CommunityStore.open(scopeRoot: '$path.scope', 
          path: path,
          factory: databaseFactoryFfi,
        );
        addTearDown(() => CommunityStore.closeForTest(path));
        state = SqlV3State(store.db, scope);
        final before = lane.requests
            .where((r) => r.url.path.endsWith('/community-ingest-v3'))
            .length;
        final signs = ingestSigns;
        var resumed = await send(1);
        if (!cached) {
          expect(resumed.decision, CampaignSendDecision.budgetExhausted);
          final fixed = (await CampaignStore(
            store.db,
          ).loadRun(lane.key))!.checkpoint;
          expect(fixed['commit_acked'], isNot(true));
          final evidence = await store.db.rawQuery(
            "SELECT scope,key,value FROM v3_client_state WHERE key LIKE 'ack:%' OR key LIKE 'receipt:%' ORDER BY scope,key",
          );
          expect(evidence, hasLength(2));
          final next = lane.requests.length;
          resumed = await send(2);
          final live = (await CampaignStore(
            store.db,
          ).loadRun(lane.key))!.checkpoint;
          for (final k in [
            'run_id',
            'manifest_version',
            'manifest_sha256',
            'page_shas',
            'page_request_ids',
            'commit_request_id',
            'reserved_sequences',
          ]) {
            expect(live[k], fixed[k], reason: 'same frozen commit $k');
          }
          expect(
            await store.db.rawQuery(
              "SELECT scope,key,value FROM v3_client_state WHERE key LIKE 'ack:%' OR key LIKE 'receipt:%' ORDER BY scope,key",
            ),
            evidence,
          );
          final requests = lane.requests.skip(next).toList();
          expect(requests, hasLength(1));
          expect(
            requests.single.url.path,
            endsWith('/campaign/manifest/commit'),
          );
          expect(
            fixture.decodeBody(requests.single)['request_id'],
            fixed['commit_request_id'],
          );
        }
        expect(resumed.committed, true, reason: 'fault=${resumed.fault}');
        final replay = lane.requests
            .where((r) => r.url.path.endsWith('/community-ingest-v3'))
            .skip(before)
            .toList();
        expect(replay, hasLength(cached ? 0 : 1));
        for (final request in replay) {
          expect(fixture.decodeBody(request), body);
        }
        expect(
          ingestSigns,
          signs,
          reason: 'no new event/envelope signature on production resume',
        );
        expect(
          (await state.entries('campaign_target:')).values.single['event_id'],
          id,
        );
        expect(await state.read('head:campaign:1:r-camp-1'), isNull);
        expect(await v3NextDue(state, now: DateTime.now().toUtc()), isNull);
      },
    );
  }
}
