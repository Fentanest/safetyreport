// M1d 시험 하니스: 실제 SQLite(file DB, reopen) + 가짜 transport/서명.
import '../../support/algorithm_sql_runner.dart';
import '../../support/campaign_sql_fixture.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:safetyreport/community/campaign/campaign_store.dart';
import 'package:safetyreport/community/campaign/manifest.dart';
import 'package:safetyreport/community/campaign/reconcile_cert.dart';
import 'package:safetyreport/community/campaign/reconcile_model.dart';
import 'package:safetyreport/community/campaign/reconcile_rec_store.dart';
import 'package:safetyreport/community/campaign/reconcile_sender.dart';
import 'package:safetyreport/community/campaign/reconcile_transport.dart';
import 'package:safetyreport/community/campaign/run_key.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const owner = 'lease-token-1';
const accountId = '11111111-1111-4111-8111-111111111111';
const runId = '22222222-2222-4222-8222-222222222222';
final t0 = DateTime.utc(2026, 11, 2, 12);
const bindConn = '44444444-4444-4444-8444-444444444444';
const bindGrant = '55555555-5555-4555-8555-555555555555';

/// 시험이 다른 물리 범위(local)의 run을 만들 때 바꾼다(끝나면 되돌린다).
String testLocalId = 'local-1';
String testDatasetKey = 'd' * 64;

CampaignRunKey keyOf({int generation = 1}) => CampaignRunKey(
      accountId: accountId,
      datasetKey: testDatasetKey,
      localDatasetId: testLocalId,
      generation: generation,
    );

const sessionScope = <String, Object?>{
  'session_id': '33333333-3333-4333-8333-333333333333',
  'key_id': '44444444-4444-4444-8444-444444444444',
  'connection_id': bindConn,
  'consent_grant_id': bindGrant,
  'consent_epoch': 1,
  'writer_epoch': 1,
};

CampaignItem item(int n, {int rev = 1}) => CampaignItem(
      sourceReportKey: n.toRadixString(16).padLeft(64, '0'),
      rawSha256: 'a' * 64,
      supplementSha256: 'b' * 64,
      contentRevision: rev,
      state: 'candidate',
      exclusionReason: null,
    );

/// 유효한 DER ECDSA 서명(r,s 각 32바이트, 최상위 비트 0).
List<int> fakeDer(List<int> bytes) {
  final r = List<int>.filled(32, 0x11)..[0] = 0x01;
  final s = List<int>.filled(32, 0x22)..[0] = 0x02;
  return [0x30, 68, 0x02, 32, ...r, 0x02, 32, ...s];
}

class FakeTransport implements ReconcileTransport {
  final bodies = <Map<String, Object?>>[];
  Future<Map<String, Object?>> Function(Map<String, Object?> body)? handler;
  int calls = 0;
  @override
  Future<Map<String, Object?>> postReconcile(Map<String, Object?> body) async {
    calls++;
    bodies.add(body);
    return handler!(body);
  }
}

class RevokedGuard implements ReconcileUnitGuard {
  bool valid_ = true;
  int checks = 0;
  @override
  Future<bool> valid(dynamic tx) async {
    checks++;
    return valid_;
  }
}

class Harness {
  Harness(this.dir, this.path);
  final Directory dir;
  final String path;
  late Database db;
  late CampaignStore store;
  int seq = 100;
  final transport = FakeTransport();
  DateTime clock = t0;
  bool scopeOk = true;

  /// 이미 열린 DB(예: CommunityStore의 실제 스키마)를 쓰는 하니스.
  Harness.fromDb(this.dir, Database existing) : path = '${dir.path}/c.db' {
    db = existing;
    store = campaignSqlFixture(db);
  }

  Future<void> initTables() async {
    await store.init();
    await RecStore.init(db);
  }

  static Future<Harness> create() async {
    sqfliteFfiInit();
    final dir = await Directory.systemTemp.createTemp('m1d_');
    final h = Harness(dir, '${dir.path}/c.db');
    await h.open();
    return h;
  }

  Future<void> open() async {
    db = await databaseFactoryFfi.openDatabase(path);
    store = campaignSqlFixture(db);
    await store.init();
    await RecStore.init(db);
  }

  Future<void> reopen() async {
    await db.close();
    await open();
  }

  Future<void> dispose() async {
    await db.close();
    await dir.delete(recursive: true);
  }

  CampaignReconcileSender sender() => CampaignReconcileSender(
        writeRunner: algorithmSqlRunner((store).db),
        store: store,
        transport: transport,
        sign: (b) async => fakeDer(b),
        sequenceAllocator: () async => ++seq,
        scopeFence: (tx, wc) async => scopeOk,
        scopeCurrent: () async => scopeOk,
        clock: () => clock,
      );

  CampaignReconcileSender senderWith(Future<bool> Function(DatabaseExecutor tx) fence) =>
      CampaignReconcileSender(
        writeRunner: algorithmSqlRunner((store).db),
        store: store,
        transport: transport,
        sign: (b) async => fakeDer(b),
        sequenceAllocator: () async => ++seq,
        scopeFence: (tx, wc) => fence(tx),
        scopeCurrent: () async => scopeOk,
        clock: () => clock,
      );

  /// run 생성 + lease + 활성화 + 판 동결 + commit_acked checkpoint.
  Future<CampaignManifestFix> start({
    List<CampaignItem>? items,
    String version = '77777777-7777-4777-8777-777777777777',
    bool commit = true,
  }) async {
    final k = keyOf();
    await store.observeSignal(k, now: clock, binding: {'connection_id': bindConn, 'consent_grant_id': bindGrant, 'writer_epoch': 1});
    await store.acquireLease(k, owner, const Duration(days: 30), now: clock);
    await store.activateRun(k, owner: owner, now: clock);
    return freezeAndCommit(items ?? [item(1), item(2)], version: version, commit: commit);
  }

  Future<CampaignManifestFix> freezeAndCommit(
    List<CampaignItem> items, {
    required String version,
    bool commit = true,
  }) async {
    final k = keyOf();
    final sorted = sortCampaignItemsAscii(items);
    final built = buildCampaignManifest(
        sortedItems: sorted, pageSize: 100, manifestVersion: version);
    final run = await store.loadRun(k);
    final a = run!.attemptSeq;
    await db.transaction((tx) async {
      await store.freezeAttemptBoard(k, a, pages: [
        for (final p in built.pages) [for (final i in p.items) i.toJson()]
      ], executor: tx);
      await store.writeCheckpoint(
        k,
        {
          'manifest_version': built.fix.manifestVersion,
          'manifest_sha256': built.fix.manifestSha256,
          'total_pages': built.fix.totalPages,
          'total_items': built.fix.totalItems,
          'page_shas': built.fix.pageShas,
          if (commit) 'commit_acked': true,
        },
        owner: owner,
        now: clock,
        expectedAttemptSeq: a,
        executor: tx,
      );
    });
    return built.fix;
  }

  Future<StepResult> step({
    bool pause = false,
    int? expected,
    ReconcileUnitGuard guard = const AlwaysValidGuard(),
    String token = owner,
  }) async {
    final run = await store.loadRun(keyOf());
    return sender().step(
      key: keyOf(),
      expectedAttemptSeq: expected ?? run!.attemptSeq,
      leaseToken: token,
      runId: runId,
      sessionScope: sessionScope,
      uploadPause: pause,
      guard: guard,
    );
  }

  // ---- 응답 빌더 --------------------------------------------------------------

  Map<String, Object?> cert(
    CampaignManifestFix fix,
    String scope, {
    required int target,
    int covered = -1,
    int approved = 0,
    String? targetSha,
    String? manifestVersion,
    String id = '88888888-8888-4888-8888-888888888888',
    String? status,
  }) {
    final cv = covered < 0 ? target - approved : covered;
    return {
      'protocol': 3,
      'certificate_id': id,
      'purpose': 'campaign',
      'account_id': accountId,
      'dataset_key': 'd' * 64,
      'campaign_generation': 1,
      'manifest_version': manifestVersion ?? fix.manifestVersion,
      'run_id': runId,
      'writer_epoch': 1,
      'target_sha256': targetSha ?? ('c' * 64),
      'manifest_sha256': fix.manifestSha256,
      'status': status ?? (approved > 0 ? 'completed_with_gaps' : 'complete'),
      'scope': scope,
      'target_count': target,
      'covered_count': cv,
      'approved_exclusion_count': approved,
      'unresolved_count': 0,
      'not_public_count': 0,
      'issued_at': '2026-11-02T12:00:00Z',
      'recovery_epoch': null,
      'dataset_revision': 'dr-1',
      'eligibility_revision': 'er-1',
    };
  }

  Map<String, Object?> base(CampaignManifestFix fix) => {
        'protocol': 3,
        'campaign_generation': 1,
        'manifest_version': fix.manifestVersion,
        'run_id': runId,
        'scope': 'account',
      };

  Map<String, Object?> accountComplete(
    CampaignManifestFix fix, {
    int target = 5,
    Map<String, Object?>? device,
    Map<String, Object?>? certOverride,
  }) =>
      {
        ...base(fix),
        'state': 'complete',
        'target_count': target,
        'covered_count': target,
        'approved_exclusion_count': 0,
        'unresolved_count': 0,
        'next_cursor': null,
        'missing': <Object?>[],
        'certificate': certOverride ?? cert(fix, 'account', target: target),
        'device': ?device,
      };

  String key64(int n) => n.toRadixString(16).padLeft(64, '0');

  Map<String, Object?> missingEntry(int n) => {
        'source_report_key': key64(n),
        'raw_sha256': null,
        'supplement_sha256': null,
        'content_revision': 1,
        'reason': 'parse_pending',
      };

  Map<String, Object?> accountPending(
    CampaignManifestFix fix, {
    required List<int> missing,
    String? next,
    int target = 5,
    int unresolved = 2,
    Map<String, Object?>? device,
  }) =>
      {
        ...base(fix),
        'state': 'pending',
        'target_count': target,
        'covered_count': target - unresolved,
        'approved_exclusion_count': 0,
        'unresolved_count': unresolved,
        'next_cursor': next,
        'missing': [for (final n in missing) missingEntry(n)],
        'certificate': null,
        'device': ?device,
      };

  Map<String, Object?> devicePending(int total, {int unresolved = 1}) => {
        'target_count': total,
        'covered_count': total - unresolved,
        'approved_exclusion_count': 0,
        'unresolved_count': unresolved,
        'certificate': null,
        'state': 'pending',
      };

  Map<String, Object?> deviceComplete(
      CampaignManifestFix fix, List<CampaignItem> items) {
    final n = items.length;
    return {
      'target_count': n,
      'covered_count': n,
      'approved_exclusion_count': 0,
      'unresolved_count': 0,
      'state': 'complete',
      'certificate': cert(fix, 'device',
          target: n,
          targetSha: deviceTargetSha256(items),
          id: '99999999-9999-4999-8999-999999999999'),
    };
  }

  Future<Map<String, Object?>?> rec(String key, {int? attempt}) async {
    final run = await store.loadRun(keyOf());
    return RecStore(db).get(keyOf().stableId, attempt ?? run!.attemptSeq, key);
  }
}

Future<Directory> newTempDir() => Directory.systemTemp.createTemp('m1d_');

Uint8List utf(String s) => Uint8List.fromList(utf8.encode(s));
