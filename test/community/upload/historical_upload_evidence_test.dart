import 'dart:async';
import 'dart:typed_data';
import 'package:safetyreport/community/v3/upload.dart';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/utils/utils.dart' show setLockWarningInfo;
import 'package:safetyreport/community/upload/historical_upload_evidence.dart';
import 'package:safetyreport/community/upload/share_full_sync_job.dart';
import 'package:safetyreport/community/upload/share_job_progress.dart';
import 'package:safetyreport/community/upload/share_upload_service.dart';
import 'package:safetyreport/community/v3/persistence.dart' show v3StateScope;
import 'package:safetyreport/community/v3/source_queue.dart';
import '../v3/normal_source_fixture.dart';
import '../v3/upload_test.dart' as wire;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late NormalSourceFixture f;
  late ShareFullSyncJobs jobs;
  late V3SourceQueue legacy;
  setUp(() async {
    f = NormalSourceFixture();
    await f.open();
    await f.seed(2);
    jobs = ShareFullSyncJobs(db: f.store.db, write: f.store.transaction);
    legacy = V3SourceQueue(
      f.store.db,
      '${f.scope.ownerId}/${f.scope.datasetKey}/${f.scope.localDatasetId}',
      current: f.queue.current,
      writeExecutor: f.store.transaction,
    );
    await legacy.initialize();
    await legacy.captureNext(f.source);
    await f.store.db.update(
      'v3_source_queue',
      {'delivery': 'delivered'},
      where: 'scope=?',
      whereArgs: [legacy.scope],
    );
  });
  tearDown(() => f.close());
  Future<ShareUploadProgress> progress() async => readShareJobProgress(
    db: f.store.db,
    scope: f.scope,
    job: (await jobs.read(f.scope))!,
  );
  test(
    'legacy delivered is not a receipt or silent zero when new queue/job is empty',
    () async {
      final rows = await f.store.db.query(
        'v3_source_queue',
        where: 'scope=?',
        whereArgs: [legacy.scope],
      );
      await jobs.request(
        f.scope,
        ShareUploadStartReason.existingConsentAfterUpdate,
      );
      final attempt = (await jobs.claim(f.scope))!;
      await jobs.finish(attempt, collectionComplete: true);
      final p = await progress();
      expect(
        [
          p.checkedReports,
          p.completedReports,
          p.pendingReports,
          p.unconfirmedReports,
        ],
        [0, 0, 0, 2],
      );
      expect(p.collectionComplete, isTrue);
      expect(p.isComplete, isFalse);
      expect(p.phase, ShareUploadPhase.blocked);
      expect(p.waitReason, ShareUploadWaitReason.historicalEvidenceUnconfirmed);
      expect(
        await f.store.db.query(
          'v3_source_queue',
          where: 'scope=?',
          whereArgs: [legacy.scope],
        ),
        rows,
      );
      expect(f.server.sent, isEmpty);
      expect(await f.state.entries('ack:'), isEmpty);
    },
  );
  test(
    'fresh original observations classify history without altering N/M/K or old evidence',
    () async {
      await jobs.request(f.scope, ShareUploadStartReason.consentGranted);
      final attempt = (await jobs.claim(f.scope))!;
      final original = jsonEncode(
        await f.store.db.query(
          'v3_source_queue',
          where: 'scope=?',
          whereArgs: [legacy.scope],
        ),
      );
      await f.observe(1, 'fresh-1');
      await f.store.transaction((tx) => jobs.checkedIn(tx, attempt, f.id(1)));
      expect((await progress()).unconfirmedReports, 1);
      await f.observe(2, 'fresh-2');
      await f.store.transaction((tx) => jobs.checkedIn(tx, attempt, f.id(2)));
      await jobs.finish(attempt, collectionComplete: true);
      final pending = await progress();
      expect(
        [
          pending.checkedReports,
          pending.completedReports,
          pending.pendingReports,
          pending.unconfirmedReports,
        ],
        [2, 0, 2, 0],
      );
      await f.drainAll();
      final complete = await progress();
      expect(
        [
          complete.checkedReports,
          complete.completedReports,
          complete.pendingReports,
          complete.unconfirmedReports,
        ],
        [2, 2, 0, 0],
      );
      expect(complete.isComplete, isTrue);
      expect(
        jsonEncode(
          await f.store.db.query(
            'v3_source_queue',
            where: 'scope=?',
            whereArgs: [legacy.scope],
          ),
        ),
        original,
      );
    },
  );
  test(
    'original request from a different grant is classified outside, never reused as M',
    () async {
      final old = {...f.context, 'consent_grant_id': '88888888-8888-4888-8888-888888888888'};
      final server = wire.Api()..receiptState = 'published';
      await V3Upload(state:f.state,api:server,session:() async=>wire.issued(overrides:old),sequence:(_) async=>1,sign:(_) async=>Uint8List.fromList([0x30,6,2,1,1,2,1,1]),runId:() async=>'11111111-1111-4111-8111-111111111111',current:() async=>true)
          .run(
            inputs: [wire.input(f.id(2))],
            version: '2.7.5',
            trigger: 'realtime',
            datasetKey: f.scope.datasetKey,
            binding: {
              for (final k in [
                'connection_id',
                'consent_grant_id',
                'writer_epoch',
              ])
                k: old[k],
            },
          );
      final proof = jsonEncode(await f.state.entries('tracking:'));
      expect(await unconfirmedHistoricalSources(f.store.db, f.scope), 1);
      await jobs.request(f.scope, ShareUploadStartReason.consentGranted);
      final attempt = (await jobs.claim(f.scope))!;
      await jobs.finish(attempt, collectionComplete: true);
      final p = await progress();
      expect(
        [
          p.checkedReports,
          p.completedReports,
          p.pendingReports,
          p.unconfirmedReports,
        ],
        [0, 0, 0, 1],
      );
      expect(jsonEncode(await f.state.entries('tracking:')), proof);
      expect(f.server.sent, isEmpty);
    },
  );

  // ---- 분류 계약·성능 ------------------------------------------------------
  // 기존 상관 EXISTS 쿼리와 같은 행 단위 결과를 MATERIALIZED 집계로 낸다.
  const otherGrant = '88888888-8888-4888-8888-888888888888';
  String legacyScope() =>
      '${f.scope.ownerId}/${f.scope.datasetKey}/${f.scope.localDatasetId}';
  String stateScope() => v3StateScope(
    owner: f.scope.ownerId,
    dataset: f.scope.datasetKey,
    local: f.scope.localDatasetId,
  );
  var item = 0;
  Future<void> queue(String source, {String delivery = 'delivered'}) async {
    item++;
    await f.store.db.insert('v3_source_queue', {
      'scope': legacyScope(),
      'item_id': 'item-$item',
      'source_id': source,
      'identity': 'identity-$item',
      'source_state': 'ready',
      'delivery': delivery,
    });
  }

  Future<void> proof(String key, Map<String, Object?> value) =>
      f.store.db.insert('v3_client_state', {
        'scope': stateScope(),
        'key': key,
        'value': jsonEncode(value),
      });
  Future<void> batch(
    String key,
    Object? source, {
    Object? grant,
    String purpose = 'upload',
    Object? account,
    Object? dataset,
    bool noEvents = false,
  }) => proof('batch:$key', {
    'account_id': account ?? f.scope.ownerId,
    'dataset_key': dataset ?? f.scope.datasetKey,
    'consent_grant_id': grant,
    'purpose': purpose,
    if (!noEvents) 'events': [{'source_report_id': source}],
  });
  Future<void> tracking(
    String key,
    Object? source, {
    Object? grant,
    String purpose = 'upload',
    Object? account,
    Object? dataset,
  }) => proof('tracking:$key', {
    'account_id': account ?? f.scope.ownerId,
    'dataset_key': dataset ?? f.scope.datasetKey,
    'purpose': purpose,
    'event': {'source_report_id': source},
    'binding': {'consent_grant_id': grant},
  });
  Future<void> clearLegacy() async {
    await f.store.db.delete('v3_source_queue');
    await f.store.db.delete('v3_client_state');
    await f.store.db.delete('source_journal');
  }

  test('classification matches the previous contract on every edge case', () async {
    await clearLegacy();
    final included = <String>{};
    // 증거 없는 pending·delivered, 같은 source의 중복 행은 한 번만 센다.
    await queue('acc-pending', delivery: 'pending');
    await queue('acc-delivered');
    await queue('acc-duplicate', delivery: 'pending');
    await queue('acc-duplicate');
    included.addAll(['acc-pending', 'acc-delivered', 'acc-duplicate']);
    // 다른 grant의 증거는 이 작업 밖이다(batch·tracking 모두).
    await queue('acc-other-batch');
    await batch('other-batch', 'acc-other-batch', grant: otherGrant);
    await queue('acc-other-tracking');
    await tracking('other-tracking', 'acc-other-tracking', grant: otherGrant);
    // 다른 grant 증거 + 현 grant upload가 함께 있으면 밖으로 빼지 않는다.
    await queue('acc-other-and-current');
    await batch('oac-other', 'acc-other-and-current', grant: otherGrant);
    await batch(
      'oac-current',
      'acc-other-and-current',
      grant: f.scope.consentGrantId,
    );
    included.add('acc-other-and-current');
    // 현 grant upload 증거만 있고 v3_source_queue에는 없는 경우.
    await batch(
      'current-only-batch',
      'acc-current-only-batch',
      grant: f.scope.consentGrantId,
    );
    await tracking(
      'current-only-tracking',
      'acc-current-only-tracking',
      grant: f.scope.consentGrantId,
    );
    included.addAll(['acc-current-only-batch', 'acc-current-only-tracking']);
    // Campaign 단독은 밖, campaign + upload는 안.
    await queue('acc-campaign-only');
    await batch(
      'co-campaign',
      'acc-campaign-only',
      grant: f.scope.consentGrantId,
      purpose: 'campaign',
    );
    await queue('acc-campaign-upload');
    await batch(
      'cu-campaign',
      'acc-campaign-upload',
      grant: f.scope.consentGrantId,
      purpose: 'campaign',
    );
    await batch(
      'cu-upload',
      'acc-campaign-upload',
      grant: f.scope.consentGrantId,
    );
    included.add('acc-campaign-upload');
    // 현 scope의 source_journal이 이미 있는 신고는 따로 분류한다.
    await f.observe(1, 'journal-acc');
    await queue(f.id(1));
    // 깨진 JSON, 다른 account_id/dataset_key, 빈·비문자 source_id.
    await queue('acc-broken');
    await f.store.db.insert('v3_client_state', {
      'scope': stateScope(),
      'key': 'batch:broken',
      'value': '{"Broken"',
    });
    included.add('acc-broken');
    await queue('acc-other-account');
    await batch(
      'oa',
      'acc-other-account',
      grant: otherGrant,
      account: 'other-account',
    );
    included.add('acc-other-account');
    await queue('acc-other-dataset');
    await tracking(
      'od',
      'acc-other-dataset',
      grant: otherGrant,
      dataset: 'b' * 64,
    );
    included.add('acc-other-dataset');
    await queue('acc-empty-proof');
    await batch('ep', '', grant: otherGrant);
    included.add('acc-empty-proof');
    await queue('acc-null-proof');
    await batch('np', null, grant: otherGrant, noEvents: true);
    included.add('acc-null-proof');
    await queue('acc-numeric-proof');
    await batch('num', 12345, grant: otherGrant);
    included.add('acc-numeric-proof');
    await queue('');
    // 다른 grant의 campaign 단독도 다른 grant 규칙으로 밖이다.
    await queue('acc-campaign-other');
    await tracking(
      'cooth',
      'acc-campaign-other',
      grant: otherGrant,
      purpose: 'campaign',
    );
    expect(
      await unconfirmedHistoricalSources(f.store.db, f.scope),
      included.length,
    );
  });

  test('no v3_client_state table behaves like the previous contract', () async {
    await clearLegacy();
    await f.store.db.execute('DROP TABLE v3_client_state');
    await queue('no-state-pending', delivery: 'pending');
    await queue('no-state-delivered');
    expect(await unconfirmedHistoricalSources(f.store.db, f.scope), 2);
  });

  test(
    'no v3_source_queue table still classifies current-grant upload evidence',
    () async {
      await clearLegacy();
      await f.store.db.execute('DROP TABLE v3_source_queue');
      await batch('u1', 'no-queue-1', grant: f.scope.consentGrantId);
      await batch('u2', 'no-queue-2', grant: f.scope.consentGrantId);
      await tracking('u3', 'no-queue-3', grant: f.scope.consentGrantId);
      await batch(
        'c1',
        'no-queue-campaign',
        grant: f.scope.consentGrantId,
        purpose: 'campaign',
      );
      await batch('o1', 'no-queue-other', grant: otherGrant);
      await f.store.db.insert('v3_client_state', {
        'scope': stateScope(),
        'key': 'batch:no-queue-broken',
        'value': 'not-json',
      });
      expect(await unconfirmedHistoricalSources(f.store.db, f.scope), 3);
    },
  );

  test(
    '3,268 historical rows and old-grant state finish in O(N) without lock warnings',
    () async {
      const rows = 3268;
      // 상한 근거: 수리 전 호스트 실측 단일 호출 ~57,000ms, 수리 후 ~35~100ms.
      // 느린 CI 러너를 20배 이상 허용해도 2,000ms면 충분하다. 잠금 경고
      // 기준(2초)도 같은 상한에 맞춰 실제 경합이면 시험이 실패하게 한다.
      const budget = Duration(milliseconds: 2000);
      await clearLegacy();
      final seed = f.store.db.batch();
      for (var i = 0; i < rows; i++) {
        seed.insert('v3_source_queue', {
          'scope': legacyScope(),
          'item_id': 'perf-item-$i',
          'source_id': 'old-${i.toString().padLeft(5, '0')}',
          'identity': 'perf-identity-$i',
          'source_state': 'ready',
          'delivery': 'delivered',
        });
        // 옛 grant의 증거. source가 queue 행과 겹치지 않아 이 grant의
        // 작업에서는 3,268건 모두 미확인으로 남는다.
        final source = 'proof-${i.toString().padLeft(5, '0')}';
        seed.insert('v3_client_state', {
          'scope': stateScope(),
          'key': '${i.isEven ? 'batch' : 'tracking'}:perf-$i',
          'value': jsonEncode(
            i.isEven
                ? {
                    'account_id': f.scope.ownerId,
                    'dataset_key': f.scope.datasetKey,
                    'consent_grant_id': otherGrant,
                    'purpose': 'upload',
                    'events': [
                      {'source_report_id': source},
                    ],
                  }
                : {
                    'account_id': f.scope.ownerId,
                    'dataset_key': f.scope.datasetKey,
                    'purpose': 'upload',
                    'event': {'source_report_id': source},
                    'binding': {'consent_grant_id': otherGrant},
                  },
          ),
        });
      }
      await seed.commit(noResult: true);
      expect(
        (await f.store.db.rawQuery('SELECT COUNT(*) n FROM v3_source_queue'))
            .single['n'],
        rows,
      );
      expect(
        (await f.store.db.rawQuery('SELECT COUNT(*) n FROM v3_client_state'))
            .single['n'],
        rows,
      );
      setLockWarningInfo(duration: const Duration(seconds: 2));
      addTearDown(() => setLockWarningInfo(duration: const Duration(seconds: 10)));
      final warnings = <String>[];
      late int found;
      final elapsed = await runZoned(
        () async {
          final watch = Stopwatch()..start();
          final heavy = unconfirmedHistoricalSources(f.store.db, f.scope);
          // 진행 화면·수집기처럼 같은 DB를 쓰는 다른 경로가 뒤에서 기다리는
          // 상황을 만든다. sqflite는 잠금을 2초 넘게 기다린 호출에 경고를
          // 남기므로, 수리 전에는 이 대기가 경고를 찍는다.
          await Future<void>.delayed(const Duration(milliseconds: 50));
          final competing = await f.store.db.rawQuery(
            'SELECT COUNT(*) n FROM v3_source_queue',
          );
          expect(competing.single['n'], rows);
          found = await heavy;
          watch.stop();
          return watch.elapsed;
        },
        zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) => warnings.add(line),
        ),
      );
      expect(found, rows);
      expect(
        warnings.where((line) => line.contains('Warning database has been locked')),
        isEmpty,
      );
      expect(elapsed, lessThan(budget), reason: 'elapsed: $elapsed');
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
