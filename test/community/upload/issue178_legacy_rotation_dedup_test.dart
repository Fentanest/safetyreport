// 이슈 178: legacy 업로더의 회전(`rotateDataset('full_resync')`) 뒤 중복 전송과
// `connections-rebind` 의 epoch 계약을 고정한다.
//
// 1) 물러난 local 의 옛 사본은 지금 local 의 같은 신고가 있으면 legacy 업로더가
//    선택·집계·복구에서 뺀다. 지금 local 에 없는 신고는 계속 보낸다(유실 금지).
// 2) 같은 connection_id 에 다른 writer_epoch/connection_id 를 돌려주는 rebind 는
//    저장 연결을 덮지 않고 writer_conflict 로 거절한다.
// 3) post_bind_reapproval P1 은 같은 연결의 물러난 local·옛 epoch 행도
//    sendableForeign 으로 거절한다(이슈 176 통합 대칭성).
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart'
    show ReconfirmationQueueReason;
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/reconfirmation/post_bind_reapproval.dart';
import 'package:safetyreport/community/soft_reset.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/services/community_auth_service.dart';

import '../fake_account.dart';
import '../sharing_fixture.dart';

class _Gate implements CommunityGateCheck {
  @override
  Future<bool> requireFresh() async => true;
  @override
  String? get blockedState => null;
  @override
  void invalidate(String reason) {}
}

class _Tokens implements CommunityTokenSource {
  @override
  Future<CommunityTokenResult> getAccessTokenResult({String? rejected}) async =>
      const CommunityTokenResult(CommunityTokenStatus.ok, 'tok');
}

const _namespace = 'fixture-namespace';
const _owner = '550e8400-e29b-41d4-a716-446655440000';
const _fingerprint = 'fp1';
const _connection = 'c1';
const _grant = 'g1';
const _dataset = 'd1';
const _epoch = 7;
const _oldLocal = 'old-local';
const _newLocal = 'new-local';
const _retiredLocal = 'retired-local';
final _kNamespace = projectNamespace('https://example.supabase.co');

String _ack(String eventId) => jsonEncode({
  'event_id': eventId,
  'status': 'accepted',
  'durable': true,
  'receipt_id': '11111111-1111-4111-8111-111111111111',
  'projection_status': 'published',
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  // ── 1. legacy 업로더 회전 중복 전송 ────────────────────────────────────────
  group('legacy rotation dedup', () {
    late Directory dir;
    late CommunityStore store;
    var httpPosts = 0;
    final sent = <String>[];

    Future<void> seedJournal({
      required String eventId,
      required String local,
      required String reportId,
      required int revision,
      String? ackStatus,
      String? blockedReason,
      String? receiptId,
      String? fingerprint,
      String? connectionId,
      int? writerEpoch,
    }) => store.db.insert('source_journal', {
      'event_id': eventId,
      'project_namespace': _kNamespace,
      'local_dataset_id': local,
      'dataset_key': _dataset,
      'source_report_id': reportId,
      'source_revision': revision,
      'event_type': 'completed_observation',
      'captured_at': '2026-12-01T00:00:00.000Z',
      'capture_trigger': 'manual',
      'schema_version': 1,
      'parser_version': '1',
      'payload_json': '{"processing_status":"수용"}',
      'payload_sha256': 'a' * 64,
      'eligible': 1,
      'contributor_fingerprint': fingerprint ?? _fingerprint,
      'connection_id': connectionId ?? _connection,
      'writer_epoch': writerEpoch ?? _epoch,
      'consent_grant_id': _grant,
      'ack_status': ackStatus,
      'receipt_id': receiptId ??
          (ackStatus == null
              ? null
              : '11111111-1111-4111-8111-111111111111'),
      'blocked_reason': blockedReason,
    });

    Future<void> seedOutbox(
      String eventId, {
      String state = 'pending',
      String? nextRetryAt,
    }) => store.db.insert('outbox', {
      'event_id': eventId,
      'state': state,
      'attempt_count': 0,
      'next_retry_at': nextRetryAt,
      'enqueued_trigger': 'manual',
      'enqueued_at': '2026-12-01T00:00:00.000Z',
    });

    Future<void> rotateToNewLocal() async {
      await store.rotateDataset('full_resync', newDatasetId: _newLocal);
      expect(await store.localDatasetId(), _newLocal);
    }

    CommunityUploader uploader() => CommunityUploader(
      sharing: AllowedSharing(),
      gate: _Gate(),
      tokens: _Tokens(),
      appMode: () async => AppMode.standalone,
      supabaseUrl: 'https://example.supabase.co',
      publishableKey: 'k',
      clientVersion: '2.7.0',
      httpClient: MockClient((req) async {
        httpPosts++;
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        final ids = [
          for (final e in body['events'] as List) (e as Map)['event_id'] as String,
        ];
        sent.addAll(ids);
        return http.Response(
          jsonEncode({
            'protocol': 1,
            'request_id': 'req-$httpPosts',
            'results': [
              for (final id in ids) jsonDecode(_ack(id)),
            ],
          }),
          200,
        );
      }),
      openStore: () async => store,
      random: Random(1),
    );

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({
        'community_session_v1': jsonEncode({
          'v': 1,
          'access_token': 't',
          'refresh_token': 'r',
          'expires_at': (DateTime.now().millisecondsSinceEpoch ~/ 1000) + 3600,
          'user_id': 'owner-1',
          'display_name': 't',
          'has_email': false,
          'connected_at': null,
          'state': 'active',
        }),
      });
      dir = await Directory.systemTemp.createTemp('issue178-upload-');
      store = await CommunityStore.open(
        scopeRoot: '${dir.path}/community.db.scope',
        path: '${dir.path}/community.db',
        factory: databaseFactoryFfi,
      );
      await store.setContext({
        'contributor_fingerprint': _fingerprint,
        'connection_id': _connection,
        'writer_epoch': _epoch,
        'dataset_key': _dataset,
        'consent_grant_id': _grant,
        'policy_version': 'p1',
        'consent_text_sha256': 's1',
        'source_app': 'safetyreport-mobile',
        'source_mode': 'standalone',
      });
      await store.setMeta('local_dataset_id', _oldLocal);
      httpPosts = 0;
      sent.clear();
      CommunityUploader.stagingBranchForTest = null;
      // v3 비활성 광고 → legacy 경로를 확정한다(네트워크 없음).
      CommunityUploader.fetchV3AdvertisementForTest = (_) async => {
        'ingest': {
          'contracts': [1],
        },
      };
    });

    tearDown(() async {
      CommunityUploader.fetchV3AdvertisementForTest = null;
      final path = store.path;
      await store.db.close();
      await CommunityStore.closeForTest(path);
      await dir.delete(recursive: true);
    });

    test('rev_old == rev_new: current copy once, retired copy never', () async {
      await seedJournal(
        eventId: 'event_1',
        local: _oldLocal,
        reportId: 'R1',
        revision: 5,
      );
      await seedOutbox('event_1');
      await rotateToNewLocal();
      await seedJournal(
        eventId: 'event_2',
        local: _newLocal,
        reportId: 'R1',
        revision: 5,
      );
      await seedOutbox('event_2');

      final result = await uploader().requestCommunityUpload('manual');
      expect(result.result, 'sent');
      expect(httpPosts, 1);
      expect(sent, ['event_2']);
    });

    test('rev_old < rev_new: current copy once, retired copy never', () async {
      await seedJournal(
        eventId: 'event_1',
        local: _oldLocal,
        reportId: 'R1',
        revision: 5,
      );
      await seedOutbox('event_1');
      await rotateToNewLocal();
      await seedJournal(
        eventId: 'event_2',
        local: _newLocal,
        reportId: 'R1',
        revision: 7,
      );
      await seedOutbox('event_2');

      final result = await uploader().requestCommunityUpload('manual');
      expect(result.result, 'sent');
      expect(httpPosts, 1);
      expect(sent, ['event_2']);
    });

    test('rev_old > rev_new: current copy once, retired copy never', () async {
      await seedJournal(
        eventId: 'event_1',
        local: _oldLocal,
        reportId: 'R1',
        revision: 7,
      );
      await seedOutbox('event_1');
      await rotateToNewLocal();
      await seedJournal(
        eventId: 'event_2',
        local: _newLocal,
        reportId: 'R1',
        revision: 5,
      );
      await seedOutbox('event_2');

      final result = await uploader().requestCommunityUpload('manual');
      expect(result.result, 'sent');
      expect(httpPosts, 1);
      expect(sent, ['event_2']);
    });

    test('current local ACKed, retired copy pending: no resend', () async {
      await seedJournal(
        eventId: 'event_1',
        local: _oldLocal,
        reportId: 'R1',
        revision: 5,
      );
      await seedOutbox('event_1');
      await rotateToNewLocal();
      await seedJournal(
        eventId: 'event_2',
        local: _newLocal,
        reportId: 'R1',
        revision: 5,
        ackStatus: 'accepted',
      );

      final result = await uploader().requestCommunityUpload('manual');
      expect(result.result, 'no_pending');
      expect(httpPosts, 0);
      expect(sent, isEmpty);
    });

    test('retired-only report still sent; current duplicate dropped', () async {
      await seedJournal(
        eventId: 'event_old_r1',
        local: _oldLocal,
        reportId: 'R1',
        revision: 5,
      );
      await seedOutbox('event_old_r1');
      await seedJournal(
        eventId: 'event_old_r2',
        local: _oldLocal,
        reportId: 'R2',
        revision: 6,
      );
      await seedOutbox('event_old_r2');
      await rotateToNewLocal();
      await seedJournal(
        eventId: 'event_new_r1',
        local: _newLocal,
        reportId: 'R1',
        revision: 5,
      );
      await seedOutbox('event_new_r1');

      final result = await uploader().requestCommunityUpload('manual');
      expect(result.result, 'sent');
      expect(sent.where((id) => id == 'event_new_r1').length, 1);
      expect(sent.where((id) => id == 'event_old_r2').length, 1);
      expect(sent, isNot(contains('event_old_r1')));
    });

    test(
      'recovery cleans superseded outbox, keeps journal, does not reenqueue orphan',
      () async {
        await seedJournal(
          eventId: 'event_old_pending',
          local: _oldLocal,
          reportId: 'R1',
          revision: 5,
        );
        await seedOutbox('event_old_pending');
        // outbox 가 없는 미ACK 옛 사본: 복구가 다시 등록하면 안 된다.
        await seedJournal(
          eventId: 'event_old_orphan',
          local: _oldLocal,
          reportId: 'R1',
          revision: 6,
        );
        await rotateToNewLocal();
        await seedJournal(
          eventId: 'event_new_r1',
          local: _newLocal,
          reportId: 'R1',
          revision: 5,
          ackStatus: 'accepted',
        );

        final result = await uploader().requestCommunityUpload('recovery');
        expect(result.result, 'no_pending');
        expect(httpPosts, 0);
        expect(await store.db.query('outbox'), isEmpty);
        final journal = await store.db.query('source_journal');
        expect(
          journal.map((r) => r['event_id']).toSet(),
          {'event_new_r1', 'event_old_pending', 'event_old_orphan'},
          reason: 'source_journal evidence must be preserved',
        );
      },
    );

    test(
      'recovery does not delete another account\'s superseded retired row',
      () async {
        // 다른 계정(fp-other)의 옛 local 사본과 그 지금 local 대체본.
        await seedJournal(
          eventId: 'event_other_old',
          local: _oldLocal,
          reportId: 'R9',
          revision: 5,
          fingerprint: 'fp-other',
        );
        await seedOutbox('event_other_old');
        await rotateToNewLocal();
        await seedJournal(
          eventId: 'event_other_new',
          local: _newLocal,
          reportId: 'R9',
          revision: 5,
          fingerprint: 'fp-other',
          ackStatus: 'accepted',
        );

        final result = await uploader().requestCommunityUpload('recovery');
        expect(result.result, 'no_pending');
        expect(httpPosts, 0);
        final row = await store.db.query(
          'outbox',
          where: 'event_id=?',
          whereArgs: ['event_other_old'],
        );
        expect(row, hasLength(1),
            reason: 'other account row must not be deleted');
        expect(row.single['state'], 'blocked');
        expect(row.single['last_error_code'], 'context_mismatch');
      },
    );

    test(
      'recovery keeps a same-connection retired row with another writer epoch',
      () async {
        await seedJournal(
          eventId: 'event_old_epoch',
          local: _oldLocal,
          reportId: 'R8',
          revision: 5,
          writerEpoch: _epoch - 1,
        );
        await seedOutbox('event_old_epoch');
        await rotateToNewLocal();
        await seedJournal(
          eventId: 'event_new_epoch',
          local: _newLocal,
          reportId: 'R8',
          revision: 5,
          ackStatus: 'accepted',
        );

        final result = await uploader().requestCommunityUpload('recovery');
        expect(result.result, 'no_pending');
        expect(httpPosts, 0);
        final outbox = await store.db.query('outbox');
        expect(
          outbox.map((r) => r['event_id']),
          contains('event_old_epoch'),
          reason: 'other writer epoch row must not be silently deleted',
        );
      },
    );

    test('nextDueAt ignores retired superseded past retry', () async {
      await seedJournal(
        eventId: 'event_old',
        local: _oldLocal,
        reportId: 'R1',
        revision: 5,
      );
      await seedOutbox(
        'event_old',
        nextRetryAt: '2020-01-01T00:00:00.000Z',
      );
      await rotateToNewLocal();
      await seedJournal(
        eventId: 'event_new',
        local: _newLocal,
        reportId: 'R1',
        revision: 5,
        ackStatus: 'accepted',
      );

      expect(await uploader().nextDueAt(), isNull);
    });

    test('sticky v3 seal: zero HTTP and untouched outbox around rotation',
        () async {
      await store.setMeta(
        'v3_activation:owner-1/$_dataset',
        jsonEncode({
          'since': '2026-12-01T00:00:00Z',
          'contributor_fingerprint': _fingerprint,
        }),
      );
      await seedJournal(
        eventId: 'event_old',
        local: _oldLocal,
        reportId: 'R1',
        revision: 5,
      );
      await seedOutbox('event_old');
      final before = await store.db.query('outbox', orderBy: 'event_id');

      var result = await uploader().requestCommunityUpload('manual');
      expect(result.result, 'cooldown');
      expect(httpPosts, 0);
      expect(
        jsonEncode(await store.db.query('outbox', orderBy: 'event_id')),
        jsonEncode(before),
        reason: 'sealed outbox must not change before rotation',
      );

      await store.rotateDataset('full_resync', newDatasetId: _newLocal);
      await seedJournal(
        eventId: 'event_new',
        local: _newLocal,
        reportId: 'R1',
        revision: 5,
      );
      await seedOutbox('event_new');
      final afterRotate = await store.db.query('outbox', orderBy: 'event_id');

      result = await uploader().requestCommunityUpload('manual');
      expect(result.result, 'cooldown');
      expect(httpPosts, 0);
      expect(
        jsonEncode(await store.db.query('outbox', orderBy: 'event_id')),
        jsonEncode(afterRotate),
        reason: 'sealed outbox must not change after rotation',
      );
    });
  });

  // ── 2. connections-rebind epoch 계약 ──────────────────────────────────────
  group('connections-rebind epoch', () {
    late Directory tmp;
    late String dbPath;
    late CommunityStore store;
    late StubAuthService auth;
    late FakeAccountServer server;

    Map<String, Object?> activeConnection({required bool bound, int epoch = 3}) => {
      'connection_id': 'conn-1',
      'status': 'active',
      'bound_to_current_session': bound,
      'writer_epoch': epoch,
    };

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      setUpSecureStorage();
      CommunityReset.resetForTest();
      tmp = await Directory.systemTemp.createTemp('issue178-gate');
      dbPath = '${tmp.path}/community.db';
      store = await CommunityStore.open(
        scopeRoot: '$dbPath.scope',
        path: dbPath,
        factory: databaseFactoryFfi,
      );
      auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
      server = FakeAccountServer();
    });

    tearDown(() async {
      CommunityReset.resetForTest();
      await CommunityStore.closeForTest(dbPath);
      await tmp.delete(recursive: true);
    });

    CommunityGate makeGate() {
      final gate = CommunityGate(
        checkDataOwner: ownerOk,
        serverGate: pcGateOk,
        config: testAuthConfig(),
        auth: auth,
        takeoverProofForTest: fakeTakeoverProof,
        store: store,
        accountClient: server.accountClient(),
        configStatus: () => 'ok',
        appMode: () => 'standalone',
        officialAccountId: () async => 'User@Example.com',
      );
      addTearDown(gate.dispose);
      return gate;
    }

    Future<void> writeStoredConnection({int epoch = 3}) => const FlutterSecureStorage().write(
      key: CommunityGate.connectionStorageKey,
      value: jsonEncode({
        'v': 1,
        'connection_id': 'conn-1',
        'connection_secret': 'fixture-secret',
        'dataset_key': datasetKeyForOfficialId(' User@Example.com '),
        'project_namespace': 'fixture-namespace',
        'writer_epoch': epoch,
      }),
    );

    Future<Map<String, Object?>> storedConnection() async {
      final raw = await const FlutterSecureStorage()
          .read(key: CommunityGate.connectionStorageKey);
      return (jsonDecode(raw!) as Map).cast<String, Object?>();
    }

    test('same connection and epoch rebind keeps the stored connection', () async {
      server = FakeAccountServer(
        status: () => statusJson()
          ..['connection'] = activeConnection(bound: false),
      );
      await writeStoredConnection();
      final gate = makeGate();
      await gate.refreshNow();

      expect(server.count('/connections-rebind'), 1);
      expect(gate.writerConnectionFailureCode, isNull);
      final stored = await storedConnection();
      expect(stored['connection_id'], 'conn-1');
      expect(stored['writer_epoch'], 3);
    });

    test('changed writer_epoch is rejected as writer_conflict, not stored',
        () async {
      server = FakeAccountServer(
        status: () => statusJson()
          ..['connection'] = activeConnection(bound: false),
        rebindResponse: {
          'protocol': 1,
          'connection_id': 'conn-1',
          'writer_epoch': 4,
        },
      );
      await writeStoredConnection();
      final gate = makeGate();
      await gate.refreshNow();

      expect(server.count('/connections-rebind'), 1);
      expect(gate.writerConnectionFailureCode, 'writer_conflict');
      expect(gate.writerConnectionBlockCode, 'writer_conflict');
      final stored = await storedConnection();
      expect(stored['writer_epoch'], 3,
          reason: 'stored epoch must not be overwritten');
      expect(stored['connection_id'], 'conn-1');
    });

    test('changed connection_id is rejected as writer_conflict, not stored',
        () async {
      server = FakeAccountServer(
        status: () => statusJson()
          ..['connection'] = activeConnection(bound: false),
        rebindResponse: {
          'protocol': 1,
          'connection_id': 'conn-2',
          'writer_epoch': 3,
        },
      );
      await writeStoredConnection();
      final gate = makeGate();
      await gate.refreshNow();

      expect(server.count('/connections-rebind'), 1);
      expect(gate.writerConnectionFailureCode, 'writer_conflict');
      final stored = await storedConnection();
      expect(stored['connection_id'], 'conn-1',
          reason: 'stored connection must not be overwritten');
      expect(stored['writer_epoch'], 3);
    });
  });

  // ── 3. post_bind_reapproval P1 대칭성 ─────────────────────────────────────
  group('post bind reapproval P1', () {
    late Directory dir;
    late String path;
    late CommunityStore store;

    final context = <String, Object?>{
      'state': 'active',
      'contributor_fingerprint': normalContributor(_owner),
      'connection_id': _connection,
      'writer_epoch': _epoch,
      'dataset_key': _dataset,
      'consent_grant_id': _grant,
    };

    String sameConnectionFence() => jsonEncode({
      'remote_scopes': [
        {
          'owner': _owner,
          'namespace': _namespace,
          'context': Map<String, Object?>.from(context),
        },
      ],
    });

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('issue178-queue-');
      path = '${dir.path}/community.db';
      store = await CommunityStore.open(
        scopeRoot: '${dir.path}/scope',
        path: path,
        factory: databaseFactoryFfi,
      );
    });

    tearDown(() async {
      await CommunityStore.closeForTest(path);
      await dir.delete(recursive: true);
    });

    Future<void> journal(
      String eventId, {
      required String local,
      required int epoch,
      String reportId = 'R1',
    }) => store.db.insert('source_journal', {
      'event_id': eventId,
      'project_namespace': _namespace,
      'local_dataset_id': local,
      'dataset_key': _dataset,
      'source_report_id': reportId,
      'source_revision': 1,
      'event_type': 'completed_observation',
      'captured_at': '2026-11-27T11:43:00.000Z',
      'capture_trigger': 'supplement_recapture',
      'schema_version': 1,
      'parser_version': '1',
      'payload_json': '{}',
      'payload_sha256': 'a' * 64,
      'eligible': 1,
      'contributor_fingerprint': normalContributor(_owner),
      'connection_id': _connection,
      'writer_epoch': epoch,
      'consent_grant_id': _grant,
    });

    test('retired local old-epoch row on the same connection is sendableForeign',
        () async {
      await journal('retired', local: _retiredLocal, epoch: 4);
      await store.db.insert('outbox', {
        'event_id': 'retired',
        'state': 'pending',
        'enqueued_trigger': 'supplement_recapture',
        'enqueued_at': '2026-11-27T11:43:00.000Z',
      });

      final verdict = await PostBindReapproval.pendingQueueVerdictForTest(
        store: store,
        local: _oldLocal,
        owner: _owner,
        context: context,
        rawFence: sameConnectionFence(),
      );
      expect(
        verdict,
        (false, ReconfirmationQueueReason.sendableForeign),
        reason: 'issue 176 unified scope must catch retired-local old epoch',
      );
    });

    test('current tuple row on the same connection still passes P1', () async {
      await journal('current', local: _oldLocal, epoch: _epoch);
      await store.db.insert('outbox', {
        'event_id': 'current',
        'state': 'pending',
        'enqueued_trigger': 'supplement_recapture',
        'enqueued_at': '2026-11-27T11:43:00.000Z',
      });

      final verdict = await PostBindReapproval.pendingQueueVerdictForTest(
        store: store,
        local: _oldLocal,
        owner: _owner,
        context: context,
        rawFence: sameConnectionFence(),
      );
      expect(verdict, (true, null));
    });
  });
}
