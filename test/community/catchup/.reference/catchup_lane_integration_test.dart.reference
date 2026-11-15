// M2 + 실제 runCampaignLane 통합: 재동의 뒤 rebind한 journal 행이 resolver에 이어져
// observations 없이 전송되고, takeover는 a2 namespace로 이어진다 (M1c-A + M2).
import 'dart:typed_data';
import 'package:safetyreport/community/auth/auth_commit_fence.dart' as core;
import 'package:safetyreport/community/auth/product_auth_fence.dart';
import '../../support/authorized_sql_fixture.dart' show NamedWritePort;

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/campaign_coordinator.dart';
import 'package:safetyreport/community/campaign/campaign_sender.dart';
import 'package:safetyreport/community/capture/raw_capture_source.dart';
import 'package:safetyreport/community/catchup/catchup_model.dart';
import 'package:safetyreport/community/catchup/catchup_v3.dart';
import 'package:safetyreport/community/consent_catchup.dart';
import 'package:safetyreport/community/campaign/campaign_store.dart';
import 'package:safetyreport/community/catchup/auth_fence_port.dart';
import 'test_auth_fence.dart';
import 'package:safetyreport/community/attestation/session_contract.dart'
    show IssuedUploadSession;
import 'package:safetyreport/community/v3/persistence.dart';

import '../campaign/campaign_lane_test.dart' as fixture;

IssuedUploadSession sessionFor(String grant) => IssuedUploadSession.fromJson({
  'protocol': 3,
  'purpose': 'upload',
  'session_id': '11111111-1111-4111-8111-111111111111',
  'key_id': '22222222-2222-4222-8222-222222222222',
  'account_id': '33333333-3333-4333-8333-333333333333',
  'policy_version': 'p1',
  'issued_at': '2026-10-28T00:00:00Z',
  'renew_after': '2026-10-28T00:50:00Z',
  'expires_at': '2026-10-28T01:00:00Z',
  'upload_scope': {
    'account_id': '33333333-3333-4333-8333-333333333333',
    'dataset_key': 'a' * 64,
    'connection_id': '55555555-5555-4555-8555-555555555555',
    'consent_grant_id': grant,
    'consent_epoch': 3,
    'writer_epoch': 7,
    'policy_version': 'p1',
  },
});

void main() {
  for (final preserveBoundary in [true, false]) {
    test('재동의 → rebind → board → 실제 lane 전송 → takeover → a2 namespace 전송 '
        '(frozen boundary=$preserveBoundary)', () async {
      final lane = await fixture.openLane();
      final store = lane.store;
      final owner = lane.key.accountId;
      var sequence = 5000;
      await store.db.update('source_journal', {'personal_save_state': 'saved'});
      Future<void> reconsent(String grant) async {
        final ctx = {...fixture.liveCtx(), 'consent_grant_id': grant};
        await store.setContext(ctx);
        await ConsentCatchup(store).schedule(ctx);
        await Future<void>.delayed(const Duration(milliseconds: 3));
      }

      await store.setMeta('db_incarnation', 'dbX');
      await FixtureAuthState(
        store,
      ).initializeStable(owner: owner, loginInstance: 'li-1');
      final authority = ProductAuthFence(store, 'dbX');
      Future<T> laneBody<T>(Future<T> Function(UnitAuthSession) body) =>
          core.AuthExecutionContext.run(
            NamedWritePort('lane-n')..uuid = 'dbX',
            (execution) async {
              final ticket = await authority.captureTicket(
                _FixedReader(owner),
                execution: execution,
                scope: const {},
              );
              return UnitAuthSession.run(
                authority: authority,
                ticket: ticket,
                execution: execution,
                children: <Future<Object?>>[],
                body: body,
              );
            },
          );
      await laneBody(
        (session) =>
            session.write<void>((tx, wc) => CampaignStore(store.db).init(tx)),
      );

      CatchupEngine engine() => CatchupEngine(
        store: store,
        fence: authority,
        sessionReader: _FixedReader(owner),
        loadRaw: (_) async =>
            RawSnapshotLoad(RawSnapshotState.ready, lane.snapshot),
      );
      Future<CatchupResult> runEngine(CatchupDirective directive) =>
          core.AuthExecutionContext.run(
            NamedWritePort('lane-m2')..uuid = 'dbX',
            (execution) {
              final selected = engine();
              return selected.run(
                protocol: CatchupProtocol.v3,
                directive: directive,
                verify: () async => true,
                execution: execution,
                expectedDbUuid: 'dbX',
                write: <T>(ticket, action) => UnitAuthSession.run(
                  authority: authority,
                  ticket: ticket,
                  execution: execution,
                  children: <Future<Object?>>[],
                  body: (session) => session.write<T>(action),
                ),
              );
            },
          );
      final directive = CatchupDirective(
        key: lane.key,
        status: CampaignStatusInput(
          generation: 1,
          state: 'pending',
          operation: 'collect',
          uploadAllowed: 'allowed',
        ),
      );

      Future<CampaignSendResult> sendSlice(
        String grant,
        List items,
        int attempt,
      ) => laneBody(
        (session) => runCampaignLane(
          writeRunner: session.write,
          key: lane.key,
          status: directive.status,
          liveAdvertisement: const {
            'ingest': {
              'contracts': [3],
            },
          },
          isStaging: false,
          listItems: () => items.cast(),
          now: DateTime.now().toUtc().add(Duration(minutes: 16 * attempt)),
          // Warm status saves one request on takeover. One variant keeps
          // the frozen-commit boundary; the other keeps the default cap.
          budget: preserveBoundary && attempt >= 2
              ? const CampaignSliceBudget(maxRequests: 3)
              : null,
          sessionFactory: () async => sessionFor(grant),
          sign: (bytes) async => fixture.fakeDer(),
          sequenceAllocator: () async => ++sequence,
          loadRaw: (_) async =>
              RawSnapshotLoad(RawSnapshotState.ready, lane.snapshot),
          store: store,
          httpClient: lane.counting,
          token: ({rejected}) async => 'tok-test',
          sessionOwner: () async => owner,
          sessionLoginEpoch: () async => 'e1',
          current: () async => true,
        ),
      );

      var snapshotRead = false;
      Future<CampaignSendResult> send(
        String grant,
        List items,
        int attempt,
      ) async {
        final start = lane.requests.length;
        final partial = await sendSlice(grant, items, attempt * 2);
        final requestsInSlice = lane.requests.skip(start).toList();
        final control = requestsInSlice.where(
          (r) => r.url.path.endsWith('/community-ingest-v3/ownership-status'),
        );
        final business = requestsInSlice.where(
          (r) => !r.url.path.endsWith('/community-ingest-v3/ownership-status'),
        );
        final maxRequests = preserveBoundary && snapshotRead ? 3 : 4;
        // D88/D90 retain the business cap; D100 separately caps own-snapshot
        // reads at eight (total <= maxRequests + 8). A cache hit spends no wire
        // request, so takeover can finish in the unchanged default slice.
        expect(business, hasLength(maxRequests));
        expect(control, hasLength(snapshotRead ? 0 : 1));
        expect(requestsInSlice.length, lessThanOrEqualTo(maxRequests + 8));
        expect(
          business.where(
            (r) => r.url.path.endsWith('/community-account/status'),
          ),
          hasLength(snapshotRead ? 0 : 1),
        );
        final finishesInSlice = snapshotRead && !preserveBoundary;
        snapshotRead = true;
        if (finishesInSlice) {
          expect(partial.decision, CampaignSendDecision.sent);
          expect(partial.committed, isTrue);
          expect(
            requestsInSlice.last.url.path,
            endsWith('/campaign/manifest/commit'),
          );
          return partial;
        }
        expect(partial.decision, CampaignSendDecision.budgetExhausted);
        final fixed = (await CampaignStore(
          store.db,
        ).loadRun(lane.key))!.checkpoint;
        expect(fixed['commit_acked'], isNot(true));
        final evidence = await store.db.rawQuery(
          "SELECT scope,key,value FROM v3_client_state WHERE key LIKE 'ack:%' OR key LIKE 'receipt:%' ORDER BY scope,key",
        );
        expect(evidence, isNotEmpty);
        final next = lane.requests.length;
        final complete = await sendSlice(grant, items, attempt * 2 + 1);
        expect(complete.committed, isTrue);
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
        expect(requests.single.url.path, endsWith('/campaign/manifest/commit'));
        expect(
          fixture.decodeBody(requests.single)['request_id'],
          fixed['commit_request_id'],
        );
        return complete;
      }

      // 재동의 1: 옛 grant 행(rev 1) → 새 grant 로 rebind
      await reconsent('77777777-7777-4777-8777-777777777777');
      final r1 = await runEngine(directive);
      expect(r1.trace, containsAllInOrder(['X1', 'X2', 'X3']), reason: '$r1');
      expect(await store.db.query('outbox'), isEmpty);
      final binding1 = CatchupBinding(
        ownerId: owner,
        fingerprint: 'fp1',
        dataset: 'a' * 64,
        local: 'local-1',
        connection: '55555555-5555-4555-8555-555555555555',
        epoch: 7,
        grant: '77777777-7777-4777-8777-777777777777',
      );
      final items1 = await engine().board.items(lane.key, binding1);
      expect(items1.single.state, 'candidate');
      expect(items1.single.contentRevision, greaterThan(1));
      final first = await send(
        '77777777-7777-4777-8777-777777777777',
        items1,
        0,
      );
      expect(first.committed, isTrue, reason: 'fault=${first.fault}');
      final ingests1 = lane.requests
          .where((r) => r.url.path.endsWith('/community-ingest-v3'))
          .length;
      expect(
        ingests1,
        1,
        reason: 'observation 없이 rebind 행이 resolver에 이어져 1건 전송',
      );
      final scope = v3StateScope(
        owner: owner,
        dataset: 'a' * 64,
        local: 'local-1',
      );
      var state = SqlV3State(store.db, scope);
      final head1 = await state.read('head:campaign:1:r-camp-1');
      expect(head1, isNotNull);

      // 동결 판 재생: 이후 raw 상태가 바뀌어도 items()는 같은 판
      final replay = await engine().board.items(lane.key, binding1);
      expect(
        replay.map((e) => e.toJson()).toList().toString(),
        items1.map((e) => e.toJson()).toList().toString(),
      );

      // 재동의 2(takeover): run 은 그대로, 새 attempt(a2)
      await reconsent('88888888-8888-4888-8888-888888888888');
      final r2 = await runEngine(directive);
      expect(r2.trace, containsAllInOrder(['X1', 'X2', 'X3']), reason: '$r2');
      final attempts = await CampaignStoreFacade(store).attempts(lane.key);
      expect(attempts, [false, true]);
      final binding2 = CatchupBinding(
        ownerId: owner,
        fingerprint: 'fp1',
        dataset: 'a' * 64,
        local: 'local-1',
        connection: binding1.connection,
        epoch: 7,
        grant: '88888888-8888-4888-8888-888888888888',
      );
      final items2 = await engine().board.items(lane.key, binding2);
      final second = await send(
        '88888888-8888-4888-8888-888888888888',
        items2,
        1,
      );
      expect(second.committed, isTrue, reason: 'fault=${second.fault}');
      state = SqlV3State(store.db, scope);
      expect(await state.read('head:campaign:1:a2:r-camp-1'), isNotNull);
      expect(
        await state.read('head:campaign:1:r-camp-1'),
        head1,
        reason: 'attempt 1 head 바이트 불변',
      );
      expect(await store.db.query('outbox'), isEmpty);
      expect(await store.db.query('report_latest'), isEmpty);
    });
  }
}

class CampaignStoreFacade {
  CampaignStoreFacade(this.store);
  final dynamic store;
  Future<List<bool>> attempts(Object key) async {
    final rows = await store.db.query(
      'campaign_attempts',
      orderBy: 'attempt_seq',
    );
    return [for (final r in rows) r['state'] == 'open'];
  }
}

// ignore: unused_element
Uint8List _unused() => Uint8List(0);

class _FixedReader implements AuthSessionReader {
  _FixedReader(this.owner);
  final String owner;
  @override
  Future<AuthSessionIdentity?> readIdentity() async =>
      AuthSessionIdentity(owner: owner, loginInstance: 'li-1');
}
