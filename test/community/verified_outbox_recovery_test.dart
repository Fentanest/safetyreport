import 'sharing_fixture.dart';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:safetyreport/community/capture/raw_ingest.dart';
import 'package:safetyreport/community/capture/reconnect_outbox.dart';
import 'package:safetyreport/community/capture/server_completed.dart'
    show beginDeletion;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/community/upload_hooks.dart';
import 'package:safetyreport/community/v3/legacy_outbox.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/services/community_auth_service.dart';

import 'fake_account.dart';
import 'uploader_test.dart' as u;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late CommunityStore store;
  late CommunityGate gate;
  late Map<String, Object?> status;
  late FakeAccountServer server;
  late Map<String, Object?> context;
  final dataset = datasetKeyForOfficialId('official');
  final wakes = <String>[];
  var owner = 'ok';

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    setUpSecureStorage();
    store = await u.openStore();
    context = (await store.activeContext())!;
    await store.setContext({
      for (final field in contextFields) field: context[field],
      'contributor_fingerprint': 'fp-32hex',
      'dataset_key': dataset,
      'consent_grant_id': 'grant-1',
      'consent_text_sha256': fakePolicyHash,
    });
    context = (await store.activeContext())!;
    await const FlutterSecureStorage().write(
      key: CommunityGate.connectionStorageKey,
      value: jsonEncode({
        'connection_id': context['connection_id'],
        'connection_secret': 'synthetic-secret',
        'dataset_key': dataset,
        'writer_epoch': context['writer_epoch'],
      }),
    );
    status = statusJson()
      ..['official_account'] = {'dataset_key': dataset}
      ..['connection'] = {
        'status': 'active',
        'bound_to_current_session': true,
        'writer_epoch': context['writer_epoch'],
      }
      ..['ingest'] = {
        'contracts': [1, 2],
        'raw_policy_version': context['policy_version'],
      };
    server = FakeAccountServer(status: () => status);
    owner = 'ok';
    wakes.clear();
    CommunityUploadHooks.wakeUpload = wakes.add;
    gate = CommunityGate(
      config: testAuthConfig(),
      auth: StubAuthService()..setPhase(CommunityAccountPhase.connected),
      store: store,
      accountClient: server.accountClient(),
      configStatus: () => 'ok',
      appMode: () => 'standalone',
      officialAccountId: () async => 'official',
      projectNamespace: () => u.kNs,
      checkDataOwner: (_) async => owner,
    );
  });
  tearDown(() async {
    gate.dispose();
    CommunityUploadHooks.wakeUpload = null;
    await u.closeStore(store);
  });

  // No private data: one older stored event and one newer blocked raw event
  // per report, in the same account/grant/dataset but an unconfigured namespace.
  Future<void> seed({int count = 1}) async {
    await store.setMeta('ingest_status', jsonEncode(status));
    final result = await capture(
      u.adapter('수용'),
      scope: await UploadScope.read(projectNamespace: u.kNs, store: store),
      sourceReportId: 'template',
      trigger: 'raw_backfill',
      store: store,
      rawDetailSnapshot: rawSnapshot(
        '{"result":{"C_NO":"synthetic"}}',
        '2026-10-26T00:00:00Z',
        'synthetic',
        {},
      ),
    );
    await markPersonalSave(result.eventId!, true, store: store);
    final template = (await store.db.query('source_journal')).single;
    final pointer = (await store.db.query('report_latest')).single;
    await store.transaction((tx) async {
      await tx.delete('outbox');
      await tx.delete('report_latest');
      await tx.delete('source_journal');
      for (var i = 0; i < count; i++) {
        await tx.insert('source_journal', {
          ...template,
          'event_id': 'stored-$i',
          'source_report_id': 'report-$i',
          'source_revision': 2 * i + 1,
          'connection_id': 'old-connection',
          'ack_status': 'stored',
          'receipt_id': u.kReceipt,
        });
        await tx.insert('source_journal', {
          ...template,
          'event_id': 'blocked-$i',
          'source_report_id': 'report-$i',
          'source_revision': 2 * i + 2,
          'connection_id': 'old-connection',
          'project_namespace': 'unconfigured',
        });
        await tx.insert('outbox', {
          'event_id': 'blocked-$i',
          'state': 'blocked',
          'last_error_code': 'context_mismatch',
          'enqueued_trigger': 'raw_backfill',
          'enqueued_at': 't',
        });
        await tx.insert('report_latest', {
          ...pointer,
          'source_report_id': 'report-$i',
          'event_id': 'blocked-$i',
        });
      }
    });
    await store.raiseRevisionFloor(2 * count);
  }

  test(
    'banner counts current latest unsent reports, not historical journal',
    () async {
      await seed();
      expect(
        await gate.pendingUploads(),
        0,
        reason: 'unconfigured is not the current scope',
      );
      await store.db.update('source_journal', {
        'project_namespace': u.kNs,
      }, where: "event_id='blocked-0'");
      expect(await gate.pendingUploads(), 1);
      await store.db.update('report_latest', {'event_id': 'stored-0'});
      expect(
        await gate.pendingUploads(),
        0,
        reason: 'older unsent journal is retained evidence',
      );
    },
  );

  // D528: 표시용 최신 저장 보고 집계도 완료 여부(eligible)로 거르지 않는다.
  test('pending banner counts an eligible=0 latest saved report', () async {
    await seed();
    await store.db.update(
      'source_journal',
      {'project_namespace': u.kNs},
      where: "event_id='blocked-0'",
    );
    await store.db.update(
      'source_journal',
      {'eligible': 0},
      where: "event_id='blocked-0'",
    );
    expect(await gate.pendingUploads(), 1);
  });

  test(
    'banner excludes the sealed event and retains live and completed evidence',
    () async {
      await seed(count: 4);
      await store.db.update('source_journal', {'project_namespace': u.kNs});
      final live = (await store.db.query(
        'source_journal',
        where: "event_id='blocked-0'",
      )).single;
      await store.db.update(
        'report_latest',
        {'event_id': 'stored-3'},
        where:
            "source_report_id=(SELECT source_report_id FROM source_journal WHERE event_id='stored-3')",
      );
      expect(await gate.pendingUploads(), 3);
      const ownerId = 'synthetic-owner';
      final legacy = LegacyOutbox(
        db: store.db,
        scope: LegacyScope(
          owner: ownerId,
          dataset: dataset,
          local: live['local_dataset_id'] as String,
          fingerprint: context['contributor_fingerprint'] as String,
          binding: {
            for (final key in [
              'connection_id',
              'consent_grant_id',
              'writer_epoch',
            ])
              key: context[key],
          },
        ),
        sqlState: (tx, scope) => SqlV3State(tx, scope),
        current: (_) async => true,
      );
      await store.setMeta('v3_activation:$ownerId/$dataset', '{}');
      await legacy.initialize();
      final sealed =
          (await store.db.rawQuery(
                "SELECT rowid FROM outbox WHERE event_id='blocked-0'",
              )).single['rowid']
              as int;
      expect(await legacy.process(sealed), 'sealed');
      expect(await gate.pendingUploads(), 2);
      expect(
        (await store.db.query(
          'outbox',
          where: "event_id='blocked-0'",
        )).single['state'],
        'blocked',
      );
      // Reuse the physical rowid for a different event. Only its own
      // disposition can remove the new event from the banner.
      final newRow = (await store.db.query(
        'outbox',
        where: "event_id='blocked-1'",
      )).single;
      await store.db.delete(
        'outbox',
        where: "event_id IN ('blocked-0','blocked-1')",
      );
      await store.db.insert('outbox', {...newRow, 'rowid': sealed});
      expect(await gate.pendingUploads(), 2);
    },
  );

  test(
    '851 blocked latest events recover on verified status and drain with real ACK handling',
    () async {
      await seed(count: 851);
      final before = await store.db.query(
        'source_journal',
        orderBy: 'source_revision',
      );
      expect((await gate.refreshNow()).canEnter, true);
      final statusRequest = server.requests.singleWhere(
        (request) => request.url.path.endsWith('/status'),
      );
      expect(statusRequest.headers['cache-control'], 'no-cache, no-store');
      expect(jsonDecode(statusRequest.body)['connection_id'], context['connection_id']);
      final fresh = await store.db.rawQuery(
        'SELECT j.* FROM report_latest l JOIN source_journal j ON j.event_id=l.event_id',
      );
      expect(fresh, hasLength(851));
      expect(
        fresh.every(
          (j) =>
              j['connection_id'] == context['connection_id'] &&
              j['project_namespace'] == u.kNs &&
              j['event_type'] == 'reshare',
        ),
        true,
      );
      expect(await gate.pendingUploads(), 851);
      expect(wakes, contains('recovery'));
      final after = await store.db.query(
        'source_journal',
        where: 'source_revision<=1702',
        orderBy: 'source_revision',
      );
      expect(
        after,
        before,
        reason: 'original evidence must remain byte-for-byte unchanged',
      );
      await gate.refreshNow();
      expect(
        await store.db.query('source_journal'),
        hasLength(2553),
        reason: 'no repeated reissue',
      );

      var requests = 0, ackIndex = 0;
      final seen = <String>{};
      final client = MockClient((req) async {
        final text = utf8.decode(
          req.headers['content-encoding'] == 'gzip'
              ? gzip.decode(req.bodyBytes)
              : req.bodyBytes,
        );
        final body = jsonDecode(text) as Map;
        final events = body['events'] as List;
        expect(events.length, lessThanOrEqualTo(maxEventsPerRequest));
        for (final e in events) {
          expect(
            seen.add(e['event_id'] as String),
            true,
            reason: 'ACKed event must not be sent again',
          );
        }
        requests++;
        return http.Response(
          jsonEncode({
            'protocol': 2,
            'request_id': 'synthetic-$requests',
            'results': [
              for (final e in events)
                {
                  ...u.ackFor(
                    e['event_id'] as String,
                    ['stored', 'duplicate', 'stale_ignored'][ackIndex++ % 3],
                  ),
                  'original_status': 'stored',
                },
            ],
          }),
          200,
        );
      });
      final uploader = CommunityUploader(
        sharing: AllowedSharing(),
        gate: u.FakeGate(),
        tokens: u.FakeTokens(),
        appMode: () async => AppMode.standalone,
        supabaseUrl: 'https://example.supabase.co',
        publishableKey: 'synthetic',
        clientVersion: '2.7.0',
        httpClient: client,
        openStore: () async => store,
        sleep: (_) async {},
      );
      for (var run = 0; run < 100 && await gate.pendingUploads() > 0; run++) {
        final beforeRequests = requests;
        await uploader.requestCommunityUpload('recovery');
        expect(requests - beforeRequests, lessThanOrEqualTo(runMaxRequests));
      }
      expect(ackIndex, 851);
      expect(await gate.pendingUploads(), 0);
      expect(await store.db.query('outbox'), isEmpty);
      expect((await uploader.uploadStatus()).pending, 0);
      await gate.refreshNow();
      expect(await store.db.query('source_journal'), hasLength(2553));
      final acked = await store.db.rawQuery(
        'SELECT ack_status FROM source_journal WHERE source_revision>1702',
      );
      expect(acked.map((j) => j['ack_status']).toSet(), {
        'stored',
        'duplicate',
        'stale_ignored',
      });
      final requestsBefore = requests;
      await uploader.requestCommunityUpload('recovery');
      expect(requests, requestsBefore);
      expect(seen, hasLength(851));
    },
    // This fixture checks 851 durable reissues and ACKs, not a 30s performance
    // target. Allow the complete round trip under the full suite's CPU load.
    timeout: const Timeout(Duration(minutes: 2)),
  );
  for (final (field, value) in <(String, Object?)>[
    ('contributor_fingerprint', 'foreign-account'),
    ('consent_grant_id', 'foreign-grant'),
    ('dataset_key', 'foreign-dataset'),
    ('local_dataset_id', 'foreign-local'),
    ('project_namespace', 'foreign-server'),
    ('blocked_reason', 'deleted_by_user'),
    ('blocked_reason', 'blocked:ownership_excluded'),
    ('personal_save_state', 'failed'),
    ('ack_status', 'stored'),
    ('ack_status', 'duplicate'),
  ]) {
    test('automatic recovery preserves protected $field=$value', () async {
      await seed();
      await store.db.update('source_journal', {
        field: value,
      }, where: "event_id='blocked-0'");
      final before = await store.db.query('source_journal');
      final boxes = await store.db.query('outbox');
      await gate.refreshNow();
      expect(await store.db.query('source_journal'), before);
      expect(await store.db.query('outbox'), boxes);
    });
  }

  // D528·D542: eligible 은 지도 공개 적격 로컬 메타일 뿐이므로, 자동 복구도
  // 비완료(0) 행을 같은 원문 증거로 새 연결에 재발급한다.
  test('automatic recovery reissues an eligible=0 backup row', () async {
    await seed();
    await store.db.update(
      'source_journal',
      {'eligible': 0},
      where: "event_id='blocked-0'",
    );
    await gate.refreshNow();
    final rows = await store.db.query(
      'source_journal',
      orderBy: 'source_revision',
    );
    expect(rows, hasLength(3));
    expect(rows.last['eligible'], 0);
    expect(rows.last['connection_id'], context['connection_id']);
  });

  for (final queue in [
    'in_flight',
    'pending',
    'retry_wait',
    'auth_required',
    'dead_letter',
  ]) {
    test(
      'automatic recovery only reissues blocked mismatch, never $queue',
      () async {
        await seed();
        await store.db.update('outbox', {'state': queue});
        final before = await store.db.query('source_journal');
        final boxes = await store.db.query('outbox');
        await gate.refreshNow();
        expect(await store.db.query('source_journal'), before);
        expect(await store.db.query('outbox'), boxes);
      },
    );
  }

  for (final hold in [
    'deletion_pending',
    'deleted_history',
    'sticky_v3',
    'other_error',
  ]) {
    test('automatic recovery preserves $hold', () async {
      await seed();
      switch (hold) {
        case 'deletion_pending':
          await beginDeletion(store: store);
        case 'deleted_history':
          await store.db.update('source_journal', {
            'blocked_reason': 'deleted_by_user',
          }, where: "event_id='stored-0'");
        case 'sticky_v3':
          await store.setMeta(
            'v3_activation:owner/$dataset',
            jsonEncode({'contributor_fingerprint': 'fp-32hex'}),
          );
        case 'other_error':
          await store.db.update('outbox', {
            'last_error_code': 'ownership_excluded',
          });
      }
      final before = await store.db.query('source_journal');
      final boxes = await store.db.query('outbox');
      await gate.refreshNow();
      expect(await store.db.query('source_journal'), before);
      expect(await store.db.query('outbox'), boxes);
    });
  }

  for (final unverified in [
    'server_error',
    'revoked',
    'wrong_owner',
    'wrong_account',
    'missing_connection',
    'wrong_connection',
    'wrong_epoch',
    'unbound',
    'missing_dataset',
    'wrong_dataset',
  ]) {
    test(
      'automatic recovery requires fresh verified status: $unverified',
      () async {
        await seed();
        switch (unverified) {
          case 'server_error':
            server.statusFailures = 1;
          case 'revoked':
            (status['consent'] as Map)['state'] = 'revoked';
          case 'wrong_owner':
            owner = 'mismatch';
          case 'wrong_account':
            (status['account'] as Map)['fingerprint'] = 'someone-else';
          case 'missing_connection':
            status['connection'] = null;
          case 'wrong_connection':
            (status['connection'] as Map)['connection_id'] =
                'another-connection';
          case 'wrong_epoch':
            (status['connection'] as Map)['writer_epoch'] = 999;
          case 'unbound':
            (status['connection'] as Map)['bound_to_current_session'] = false;
          case 'missing_dataset':
            status.remove('official_account');
          case 'wrong_dataset':
            (status['official_account'] as Map)['dataset_key'] =
                datasetKeyForOfficialId('other');
        }
        final before = await store.db.query('source_journal');
        final boxes = await store.db.query('outbox');
        await gate.refreshNow();
        expect(await store.db.query('source_journal'), before);
        expect(await store.db.query('outbox'), boxes);
      },
    );
  }

  test('same operational namespace mismatch is also recovered', () async {
    await seed();
    await store.db.update('source_journal', {
      'project_namespace': u.kNs,
    }, where: "event_id='blocked-0'");
    await gate.refreshNow();
    expect(await store.db.query('source_journal'), hasLength(3));
    expect((await store.db.query('outbox')).single['state'], 'pending');
  });

  test(
    'inactive or changed verified context and unconfigured destination fail closed',
    () async {
      await seed();
      final snapshot = {
        ...context,
        'local_dataset_id': await store.localDatasetId(),
      };
      final before = await store.db.query('source_journal');
      Future<int> recover(String ns) => recoverVerifiedOutbox(
        store,
        current: () {},
        projectNamespace: ns,
        verifiedContext: snapshot,
      );
      expect(await recover('unconfigured'), 0);
      expect(await recover(''), 0);
      await store.deactivateContext('cloud_unavailable');
      expect(await recover(u.kNs), 0);
      await store.db.update('context', {'state': 'active', 'writer_epoch': 99});
      expect(await recover(u.kNs), 0);
      expect(await store.db.query('source_journal'), before);
    },
  );

  test(
    'scope cancellation during reissue rolls back all fresh events and pointers',
    () async {
      await seed(count: 3);
      final before = await store.db.query('source_journal');
      final boxes = await store.db.query('outbox');
      final pointers = await store.db.query('report_latest');
      final snapshot = {
        ...context,
        'local_dataset_id': await store.localDatasetId(),
      };
      var checks = 0;
      await expectLater(
        recoverVerifiedOutbox(
          store,
          projectNamespace: u.kNs,
          verifiedContext: snapshot,
          current: () {
            if (++checks == 3) throw StateError('scope_changed');
          },
        ),
        throwsStateError,
      );
      expect(await store.db.query('source_journal'), before);
      expect(await store.db.query('outbox'), boxes);
      expect(await store.db.query('report_latest'), pointers);
    },
  );
  test(
    'recovery runs do not resurrect an old event in the same connection and namespace',
    () async {
      await seed();
      await store.db.update('source_journal', {
        'project_namespace': u.kNs,
        'connection_id': context['connection_id'],
      }, where: "event_id='blocked-0'");
      await gate.refreshNow();
      final latest = (await store.db.query('report_latest')).single['event_id'];
      final seen = <String>[];
      final uploader = u.makeUploader(
        store: store,
        gate: u.FakeGate(),
        tokens: u.FakeTokens(),
        httpClient: MockClient((req) async {
          final text = utf8.decode(
            req.headers['content-encoding'] == 'gzip'
                ? gzip.decode(req.bodyBytes)
                : req.bodyBytes,
          );
          final events = (jsonDecode(text) as Map)['events'] as List;
          seen.addAll(events.map((e) => e['event_id'] as String));
          return http.Response(
            jsonEncode({
              'protocol': 2,
              'request_id': 'synthetic',
              'results': [
                for (final e in events)
                  u.ackFor(e['event_id'] as String, 'stored'),
              ],
            }),
            200,
          );
        }),
      );
      await uploader.requestCommunityUpload('recovery');
      await uploader.requestCommunityUpload('recovery');
      expect(seen, [latest]);
      // A subsequent capture moves report_latest again. The durable reissue
      // evidence must still prevent the retired event being resurrected.
      final next = await capture(
        {...u.adapter('수용'), 'processing_agency': 'synthetic changed'},
        scope: await UploadScope.read(projectNamespace: u.kNs, store: store),
        sourceReportId: 'report-0',
        trigger: 'realtime',
        store: store,
        rawDetailSnapshot: rawSnapshot(
          '{"result":{"C_NO":"new synthetic"}}',
          '2026-11-08T00:00:00Z',
          'synthetic',
          {},
        ),
      );
      expect(next.eventId, isNotNull);
      await markPersonalSave(next.eventId!, true, store: store);
      await uploader.requestCommunityUpload('recovery');
      expect(seen, [latest, next.eventId]);
      final old = (await store.db.query(
        'source_journal',
        where: "event_id='blocked-0'",
      )).single;
      expect(
        old['ack_status'],
        isNull,
        reason: 'retired original must remain unmodified evidence',
      );
      expect(await store.db.query('outbox'), isEmpty);
    },
  );
}
