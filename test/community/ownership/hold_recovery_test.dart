// 공유 보류·해제 때 일반 업로드 재개 요구 — em3_floor·em3_cold·em4(snapshot·
// blocked·identity·fence·cloud)의 삭제 challenge 차량을 정상 경로로 옮긴 것.
// V3Upload + PublicationFence + CloudAvailability + sendViaEgress egress,
// 실제 제품 객체·실제 SQLite, 옛 가짜 금지.
// 같은 값 1:1: hold 중 송신 0, 해제·복구 뒤 같은 event 1건 송신.
import 'dart:convert';
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/authorized_sql.dart' as auth;
import 'package:safetyreport/community/cloud_availability.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/ownership/common_status.dart';
import 'package:safetyreport/community/ownership/egress_http.dart';
import 'package:safetyreport/community/ownership/send_coordinator.dart';
import 'package:safetyreport/community/ownership/upload_gate.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'package:safetyreport/community/v3/source_queue.dart';
import 'package:safetyreport/community/v3/ownership_pending.dart';
import 'package:safetyreport/community/v3/frozen_read_validation.dart';
import 'package:safetyreport/community/v3/metadata.dart';
import 'package:safetyreport/community/v3/normal_due.dart';
import 'package:safetyreport/community/v3/recovery_frozen_snapshot.dart';
import 'package:safetyreport/community/upload/share_upload_service.dart';
import 'package:flutter/services.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../v3/upload_test.dart' as f;
import './common_status_test.dart' as c;
import './support_summary_test.dart' show blocked;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const fixtureOwner = '33333333-3333-4333-8333-333333333333';
  late Directory dir;
  late CommunityStore store;
  late OwnershipUploadGate gate;
  setUp(() async {
    sqfliteFfiInit();
    dir = await Directory.systemTemp.createTemp('own-holdrec-');
    store = await CommunityStore.open(
      scopeRoot: '${'${dir.path}/community.db'}.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    await store.setMeta('db_incarnation', 'db-fixture');
    await store.db.execute(AuthCommitFence.schema);
    await store.db.insert('auth_authority', {
      'id': 1,
      'format_version': 1,
      'db_incarnation': 'db-fixture',
      'auth_generation': 1,
      'phase': 'stable',
      'owner_id': fixtureOwner,
      'login_instance': 'login-b',
    });
    gate = (await OwnershipUploadGate.forStore(
      store,
      readIdentity: () async => const auth.AuthSessionIdentity(
        owner: fixtureOwner,
        loginInstance: 'login-b',
      ),
    ))!;
  });
  tearDown(() async {
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  OwnershipSnapshot snap(String rev) =>
      OwnershipSnapshot(rev, c.allowedCtl(rev), const [], const []);

  /// MockClient 기반 V3Http. status 질의 횟수와 ingest 전송을 기록한다.
  /// statusScript는 호출 순서대로 낼 HTTP 코드(소진되면 마지막 반복).
  ({V3Http api, f.Api peer, List<int> statusCalls}) transport(
    List<int> statusScript, {
    bool blockedAccount = false,
    OwnershipUploadGate? bound,
    http.Response? Function(Map<String, Object?>)? rawResponse,
    http.Response? Function(List<String>)? receiptResponse,
    String allowedRevision = '9',
    String snapshotControlRevision = '12',
  }) {
    final statusCalls = <int>[];
    var n = 0;
    final peer = f.Api();
    final api = V3Http(
      origin: 'https://d.invalid',
      publicKey: 'p',
      client: MockClient((req) async {
        final route = req.url.path.split('/functions/v1/').last;
        if (route == 'community-account/status') {
          return http.Response(
            jsonEncode({
              'account_upload': blockedAccount
                  ? blocked()
                  : c.allowedCtl(allowedRevision),
            }),
            200,
          );
        }
        if (route == 'community-ingest-v3/receipts') {
          final rbody =
              (jsonDecode(
                        utf8.decode(
                          req.headers['content-encoding'] == 'gzip'
                              ? gzip.decode(req.bodyBytes)
                              : req.bodyBytes,
                        ),
                      )
                      as Map)
                  .cast<String, Object?>();
          if (rbody['event_ids'] is! List) {
            return http.Response(
              jsonEncode({'protocol': 3, 'results': []}),
              200,
            );
          }
          final receipt = receiptResponse?.call(
            (rbody['event_ids'] as List).cast<String>(),
          );
          if (receipt != null) return receipt;
          final ids = (rbody['event_ids'] as List).cast<String>();
          if (ids.every((id) => !peer.originals.containsKey(id))) {
            return http.Response(
              jsonEncode({
                'protocol': 3,
                'results': [
                  for (final id in ids)
                    {
                      'event_id': id,
                      'state': 'unknown',
                      'attested': false,
                      'receipt_id': null,
                    },
                ],
              }),
              200,
            );
          }
        }
        if (route == 'community-ingest-v3/ownership-status') {
          final code =
              statusScript[n < statusScript.length
                  ? n++
                  : statusScript.length - 1];
          statusCalls.add(code);
          if (code != 200) {
            return http.Response(
              jsonEncode({
                'error': {'code': 'server_unavailable', 'retryable': true},
              }),
              code,
            );
          }
          return http.Response(
            jsonEncode(
              blockedAccount
                  ? c.page(rev: '10', account: blocked())
                  : c.page(
                      rev: '10',
                      account: c.allowedCtl(snapshotControlRevision),
                    ),
            ),
            200,
          );
        }
        final body =
            (jsonDecode(
                      utf8.decode(
                        req.headers['content-encoding'] == 'gzip'
                            ? gzip.decode(req.bodyBytes)
                            : req.bodyBytes,
                      ),
                    )
                    as Map)
                .cast<String, Object?>();
        if (route == 'community-ingest-v3') {
          final response = rawResponse?.call(body);
          if (response != null) return response;
        }
        return http.Response(
          jsonEncode(await peer.post(route, body, compressed: true)),
          200,
        );
      }),
      token: ({rejected}) async => 'synthetic',
      current: () async => true,
    )..ownershipGate = bound ?? gate;
    return (api: api, peer: peer, statusCalls: statusCalls);
  }

  Future<Map<String, int>> runOnce(V3Http api, SqlV3State state) async {
    var seq = 0;
    final r =
        await V3Upload(
          runId: () async => '11111111-1111-4111-8111-111111111111',
          state: state,
          api: api,
          session: () async => f.issued(),
          sequence: (_) async => ++seq,
          sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
          current: () async => true,
          now: () => DateTime.utc(2026, 11, 4, 12),
        ).run(
          inputs: [f.input('r')],
          version: '2.7.0',
          trigger: 'manual',
          datasetKey: 'a' * 64,
        );
    return {'sent': r['sent'] as int, 'acked': r['acked'] as int};
  }

  test(
    'real handler legacy 403 isolates one original after complete release',
    () async {
      final denial = await File(
        'test/fixtures/v3/ownership-refusal-legacy-403.json',
      ).readAsBytes();
      expect(await gate.acceptSnapshot(snap('0')), isTrue);
      var refuse = true,
          originalAppears = false,
          signs = 0,
          sessions = 0,
          seq = 0;
      final raw = <Map<String, Object?>>[];
      final receiptReads = <List<String>>[];
      final t = transport(
        [200],
        allowedRevision: '0',
        receiptResponse: (ids) {
          if (ids.any(
            (id) =>
                id == ((raw.first['events'] as List).single as Map)['event_id'],
          )) {
            receiptReads.add(ids);
            final event = (raw.first['events'] as List).single as Map;
            return http.Response(
              jsonEncode({
                'protocol': 3,
                'results': [
                  for (final id in ids)
                    {
                      'event_id': id,
                      'state': originalAppears ? 'published' : 'unknown',
                      'receipt_id': originalAppears
                          ? '44444444-4444-4444-8444-444444444444'
                          : null,
                      'attested': originalAppears,
                      if (originalAppears)
                        'content': f.Api().content(event, false),
                    },
                ],
              }),
              200,
            );
          }
          return null;
        },
        rawResponse: (body) {
          raw.add(body);
          return refuse ? http.Response.bytes(denial, 403) : null;
        },
      );
      final state = SqlV3State(store.db, 'legacy-handler');
      await state.initialize();
      t.peer.receiptState = 'published';
      var now = DateTime.utc(2026, 11, 4, 12);
      Future<V3UploadResult> upload(List<String> ids) =>
          V3Upload(
            state: state,
            api: t.api,
            current: () async => true,
            runId: () async => '11111111-1111-4111-8111-111111111111',
            session: () async {
              sessions++;
              return f.issued();
            },
            sequence: (_) async => ++seq,
            sign: (_) async {
              signs++;
              return Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
            },
            now: () => now,
          ).run(
            inputs: ids.map(f.input).toList(),
            version: '2.7.6',
            trigger: 'manual',
            datasetKey: 'a' * 64,
          );

      try {
        await upload(['old']);
      } on V3Failure catch (error) {
        expect(error.code, 'ownership_blocked');
      }
      final original = (await state.entries('batch:')).values.single;
      expect(raw, [original]);
      expect((await gate.read())?.blocked, isTrue);
      expect(await gate.acceptSnapshot(snap('2')), isTrue);
      now = now.add(const Duration(minutes: 3));
      refuse = false;
      final report = await upload(['old', 'fresh']);
      expect(report['ownership_unconfirmed'], 1);
      expect(report['acked'], 1);
      expect(
        t.peer.sent.map(
          (b) => ((b['events'] as List).single as Map)['source_report_id'],
        ),
        ['fresh'],
      );
      expect((await state.entries('batch:')).values.single, original);
      expect(await state.entries('renewal:'), isEmpty);
      expect(signs, 2);
      expect(sessions, 2);
      final originalId =
          ((original['events'] as List).single as Map)['event_id'] as String;
      expect(await v3HeldOriginal(state, originalId), original);
      final shape = inspectV3FrozenBodyReadOnly(
        id: originalId,
        body: original,
        ack: null,
        expectedDataset: 'a' * 64,
        binding: compactV3Binding(original),
        expectedOwner: gate.owner,
      );
      expect(shape.kind, 'resend', reason: shape.reason);
      expect(
        receiptReads,
        hasLength(1),
        reason:
            'probe marked=${(await state.entries(v3OwnershipUnconfirmed)).values.single.containsKey('next_probe_ms')}',
      );
      expect(await v3NextDue(state, now: now), isNull);
      now = now.add(const Duration(minutes: 16));
      originalAppears = true;
      final recovered = await upload(['old']);
      expect(recovered['ownership_unconfirmed'], 0);
      expect(recovered['sent'], 0);
      expect(
        (await state.read('binding_recovery:$originalId'))?['request_id'],
        original['request_id'],
      );
      expect(raw, hasLength(2));
      expect(receiptReads, hasLength(2));
      expect(await v3NextDue(state, now: now), isNull);
      FlutterSecureStorage.setMockInitialValues({});
      final before = await state.entries('');
      final snapshot = await inspectRecoveryFrozenSnapshot(store.db);
      expect(
        snapshot.issues.map((issue) => issue.code),
        isNot(contains('ownership_original_evidence_invalid')),
      );
      expect(
        snapshot.issues.map((issue) => issue.code),
        isNot(contains('unsupported_remaining_state')),
      );
      expect(await state.entries(''), before);
    },
  );

  test(
    'a failed durable possible-send write leaves the prepared packet and never reaches raw HTTP',
    () async {
      expect(await gate.acceptSnapshot(snap('0')), isTrue);
      final state = SqlV3State(store.db, 'send-record-fault');
      await state.initialize();
      await store.db.execute('CREATE TABLE send_record_probe (value INTEGER)');
      await store.db.execute(
        // FAIL leaves prior changes in the statement for the transaction to roll back.
        r"""CREATE TRIGGER reject_possible_write AFTER INSERT ON v3_client_state
      WHEN new.scope='send-record-fault' AND new.key LIKE 'write_attempt:%'
        AND json_extract(new.value,'$.phase')='possible'
      BEGIN
        INSERT INTO send_record_probe VALUES (1);
        SELECT RAISE(FAIL,'synthetic durable write fault');
      END""",
      );
      final t = transport([200], allowedRevision: '0');
      await expectLater(runOnce(t.api, state), throwsA(isA<V3StorageWait>()));
      expect(t.peer.sent, isEmpty);
      expect(await store.db.query('send_record_probe'), isEmpty);
      final attempt = (await state.entries(v3WriteAttempt)).values.single;
      final batch = (await state.entries('batch:')).values.single;
      expect(attempt['phase'], 'prepared');
      expect(attempt['attempt_id'], isNull);
      expect(attempt['request_id'], batch['request_id']);
      expect(attempt['request_digest'], v3HashForRequest(batch));
    },
  );

  for (final (bad, concurrent) in [
    (false, false),
    (true, false),
    (false, true),
  ]) {
    test(
      'synthetic write refusal requires exact evidence and higher complete release (badDigest=$bad, concurrent=$concurrent)',
      () async {
        expect(await gate.acceptSnapshot(snap('0')), isTrue);
        var deny = true, signs = 0, sessions = 0, seq = 0;
        final bothSigned = Completer<void>();
        final raw = <Map<String, Object?>>[];
        final t = transport(
          [200],
          allowedRevision: '0',
          snapshotControlRevision: '0',
          rawResponse: (body) {
            raw.add(body);
            if (!deny) return null;
            return http.Response(
              jsonEncode({
                'error': {
                  'code': 'ownership_blocked',
                  'request_id': 'diagnostic-trace',
                  'retryable': false,
                },
                'account_upload': {...blocked(), 'revision': '1'},
                'write_refusal': {
                  'version': 1,
                  'outcome': 'not_stored',
                  'route': '/community-ingest-v3',
                  'request_id': body['request_id'],
                  'request_digest': bad ? 'f' * 64 : v3HashForRequest(body),
                  'blocked_revision': '1',
                },
              }),
              403,
            );
          },
        );
        t.peer.receiptState = 'published';
        final state = SqlV3State(store.db, 'synthetic-positive');
        await state.initialize();
        var now = DateTime.utc(2026, 11, 4, 12);
        Future<V3UploadResult> upload() =>
            V3Upload(
              state: state,
              api: t.api,
              current: () async => true,
              runId: () async => '11111111-1111-4111-8111-111111111111',
              session: () async {
                sessions++;
                return f.issued();
              },
              sequence: (_) async => ++seq,
              sign: (_) async {
                signs++;
                if (concurrent && !deny) {
                  if (signs == 3) bothSigned.complete();
                  await bothSigned.future.timeout(const Duration(seconds: 8));
                }
                return Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
              },
              now: () => now,
            ).run(
              inputs: [f.input('original')],
              version: '2.7.6',
              trigger: 'manual',
              datasetKey: 'a' * 64,
            );
        final first = await upload();
        expect(first['ownership_blocked'], 1);
        final original = raw.single;
        final id = ((original['events'] as List).single as Map)['event_id'];
        expect(await state.read('renewal:$id'), bad ? isNull : isNotNull);
        expect(await state.read('batch:$id'), bad ? original : isNull);
        expect(await gate.acceptSnapshot(snap('1')), isFalse);
        await upload();
        expect(signs, 1);
        expect(sessions, 1);
        expect(raw, [original]);
        expect(await gate.acceptSnapshot(snap('2')), isTrue);
        now = now.add(const Duration(minutes: 3));
        deny = false;
        Future<V3UploadResult?> contender() async {
          try {
            return await upload();
          } on V3Failure catch (error) {
            if (!concurrent || error.code != 'context_mismatch') rethrow;
            return null;
          }
        }

        final attempts = concurrent
            ? await Future.wait([contender(), contender()])
            : [await contender()];
        expect(
          attempts
              .whereType<V3UploadResult>()
              .map((result) => result['acked'])
              .toSet(),
          contains(bad ? 0 : 1),
        );
        expect(
          signs,
          bad
              ? 1
              : concurrent
              ? 3
              : 2,
        );
        expect(
          sessions,
          bad
              ? 1
              : concurrent
              ? 3
              : 2,
        );
        expect(
          t.peer.sent.map((body) => body['request_id']).toSet(),
          hasLength(bad ? 0 : 1),
        );
        expect(t.peer.originals, hasLength(bad ? 0 : 1));
        if (bad) {
          expect(await state.read('batch:$id'), original);
          expect(attempts.single?['ownership_unconfirmed'], 1);
        } else {
          final replacement = raw.last;
          expect(replacement['request_id'], isNot(original['request_id']));
          expect(replacement['sequence'], isNot(original['sequence']));
          expect(replacement['account_control_revision'], '2');
          expect(replacement['events'], original['events']);
          expect((await state.read('renewal:$id'))?['body'], original);
        }
        expect(await v3NextDue(state, now: now), isNull);
      },
    );
  }

  test(
    '100 held original queue intents cannot occupy the actionable window or wake after storage',
    () async {
      expect(await gate.acceptSnapshot(snap('2')), isTrue);
      const local = 'bounded-ownership';
      final context = f.issued().scope.fields;
      final scope = ShareUploadScope(
        projectNamespace: 'bounded',
        ownerId: fixtureOwner,
        datasetKey: 'a' * 64,
        localDatasetId: local,
        consentGrantId: context['consent_grant_id'] as String,
      );
      final state = SqlV3State(
        store.db,
        v3StateScope(owner: fixtureOwner, dataset: 'a' * 64, local: local),
      );
      final queue = V3SourceQueue(
        store.db,
        v3NormalQueueScope(
          namespace: 'bounded',
          owner: fixtureOwner,
          local: local,
          context: context,
        ),
        current: (_) async => true,
        ownershipStateScope: state.scope,
      );
      await state.initialize();
      await queue.initialize();
      final now = DateTime.utc(2026, 11, 4, 12);
      final sources = <String, Map<String, Object?>>{};
      await store.db.transaction((tx) async {
        final writer = state.inExecutor(tx);
        for (var i = 0; i < 100; i++) {
          final source = 'held-$i';
          final input = f.input(source);
          final id = '00000000-0000-4000-8000-${i.toString().padLeft(12, '0')}';
          final event = {...input, 'event_id': id, 'source_revision': 1};
          final signed = await signV3Batch(
            v3Envelope(
              session: f.issued(),
              events: [event],
              sequence: i + 1,
              runId: '11111111-1111-4111-8111-111111111111',
              version: '2.7.6',
              trigger: 'manual',
              accountControlRevision: '0',
            ),
            (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
          );
          await writer.write('batch:$id', signed.body);
          await writer.write('head:$source', {'event': event, 'revision': 1});
          final observation = V3SourceItem(source, 'ready', input);
          final queued = await queue.enqueueIn(tx, observation, priority: 100);
          final witness = V3QueueObservation(
            scope: queue.scope,
            itemId: queued.itemId,
            identity: observation.identity,
            sourceId: source,
            state: 'ready',
          );
          await writer.write(
            'intent_item:${v3Hash(queue.scope)}:${queued.itemId}',
            {...witness.toJson(), 'event_id': id, 'source_revision': 1},
          );
        }
        final input = f.input('fresh');
        sources['fresh'] = input;
        await queue.enqueueIn(
          tx,
          V3SourceItem('fresh', 'ready', input),
          priority: 1,
        );
      });
      await reconcileV3OwnershipPending(
        state,
        dataset: 'a' * 64,
        controlRevision: BigInt.two,
        blocked: false,
      );
      expect(await state.entries(v3OwnershipUnconfirmed), hasLength(100));
      final selectable = await queue.selectionWindow(
        now.millisecondsSinceEpoch,
      );
      expect(selectable.map((row) => row['source_id']), ['fresh']);
      expect(await queue.pendingActionableCount(now.millisecondsSinceEpoch), 1);
      final t = transport([200], allowedRevision: '2');
      t.peer.receiptState = 'published';
      final result =
          await V3Upload(
            state: state,
            api: t.api,
            session: () async => f.issued(),
            sequence: (_) async => 200,
            sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
            current: () async => true,
            runId: () async => '11111111-1111-4111-8111-111111111111',
            now: () => now,
          ).run(
            inputs: [for (final row in selectable) sources[row['source_id']]!],
            observations: [
              for (final row in selectable)
                V3QueueObservation(
                  scope: queue.scope,
                  itemId: row['item_id'] as String,
                  identity: row['identity'] as String,
                  sourceId: row['source_id'] as String,
                  state: 'ready',
                ),
            ],
            version: '2.7.6',
            trigger: 'manual',
            datasetKey: 'a' * 64,
          );
      expect(result['ownership_unconfirmed'], 100);
      expect(result['acked'], 1);
      expect(t.peer.sent, hasLength(1));
      expect(
        (await queue.acknowledgeSettlements(
          result.settlements,
          state: state,
        )).values.single,
        'acknowledged',
      );
      expect(await queue.pendingActionableCount(now.millisecondsSinceEpoch), 0);
      expect(await queue.pendingCount(), 100);
      expect(await state.entries('batch:'), hasLength(100));
      expect(await v3NextDue(state, now: now), isNull);
      final memory = f.Memory();
      for (final row in (await state.entries('')).entries) {
        await memory.write(row.key, row.value);
      }
      expect(await v3NextDue(memory, now: now), isNull);
      expect(
        await normalJournalNextDue(
          db: store.db,
          scope: scope,
          context: context,
          now: now,
        ),
        isNull,
      );
    },
  );

  for (final owed in [false, true]) {
    test(
      'proofless old renewal preserves original while a later observation progresses (owed=$owed)',
      () async {
        final originalInput = f.input('same-source');
        final nextInput = owed ? originalInput : f.input('same-source', 25);
        const eventId = '44444444-4444-4444-8444-444444444444';
        final oldEvent = {
          ...originalInput,
          'event_id': eventId,
          'source_revision': 1,
        };
        final original = (await signV3Batch(
          v3Envelope(
            session: f.issued(),
            events: [oldEvent],
            sequence: 1,
            runId: '11111111-1111-4111-8111-111111111111',
            version: '2.7.6',
            trigger: 'manual',
            accountControlRevision: '0',
          ),
          (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
        )).body;
        final state = SqlV3State(store.db, 'unproved-renewal');
        await state.initialize();
        final renewal = {
          'body': original,
          'code': 'ownership_rebuild_required',
        };
        await state.write('renewal:$eventId', renewal);
        await state.write('head:same-source', {
          'event': oldEvent,
          'revision': 1,
          'content': v3Hash({
            'source_report_id': 'same-source',
            'raw_sha256': (originalInput['raw'] as Map)['sha256'],
            'supplement_sha256': originalInput['supplement_sha256'],
          }),
          'binding': null,
        });
        final snapshot = OwnershipSnapshot('2', c.allowedCtl('2'), const [], [
          if (owed)
            OwnershipReupload.parse({
              ...c.reJson(c.r1),
              'report_ref': c.refJson(v3SourceKey('same-source')),
              'content_revision': '5',
            }),
        ]);
        expect(await gate.acceptSnapshot(snapshot), isTrue);
        final t = transport([200], allowedRevision: '2');
        t.peer.receiptState = 'published';
        final now = DateTime.utc(2026, 11, 4, 12);
        expect(await v3NextDue(state, now: now), isNull);
        final result =
            await V3Upload(
              state: state,
              api: t.api,
              session: () async => f.issued(),
              sequence: (_) async => 2,
              sign: (_) async =>
                  Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
              current: () async => true,
              runId: () async => '11111111-1111-4111-8111-111111111111',
              now: () => now,
            ).run(
              inputs: [nextInput],
              version: '2.7.6',
              trigger: 'manual',
              datasetKey: 'a' * 64,
            );
        expect(result['ownership_unconfirmed'], 1);
        expect(result['acked'], 1);
        final sent = (t.peer.sent.single['events'] as List).single as Map;
        expect(sent['event_id'], isNot(eventId));
        expect(sent['source_revision'], owed ? 5 : 2);
        expect(
          (sent['raw'] as Map)['sha256'],
          (nextInput['raw'] as Map)['sha256'],
        );
        expect(await state.read('renewal:$eventId'), renewal);
        expect(await v3NextDue(state, now: now), isNull);
      },
    );
  }

  /// 보류 중에 durable해진 요청의 event_id(`head:r` — upload.dart headKey).
  /// 원문 em4의 receivedRequestId에 해당한다: 같은 값을 복구 송신이 재사용한다.
  Future<String?> heldEventId(SqlV3State state) async =>
      ((await state.read('head:r'))?['event'] as Map?)?['event_id'] as String?;

  test(
    'floor hold: observed higher control refreshes on the fresh run and sends once',
    () async {
      await gate.acceptSnapshot(snap('9'));
      await gate.accept({
        'account_upload': c.allowedCtl('12'),
      }, OwnershipControlSource.receipts);
      expect(
        await gate.signingRevision(),
        isNull,
        reason: 'floor hold: observed higher blocks signing',
      );
      final state = SqlV3State(store.db, 'hold-floor');
      await state.initialize();
      final t = transport([200]);
      final r = await runOnce(t.api, state);
      expect(t.statusCalls, isNotEmpty);
      expect(r['sent'], 1);
      expect(t.peer.sent.single['account_control_revision'], '12');
      expect(await gate.signingRevision(), '12');
    },
  );

  test(
    'cold snapshot failure holds with no send; Ready recovery sends the same event',
    () async {
      // 스냅샷 없음 + status 503: 미송신.
      final state = SqlV3State(store.db, 'hold-cold');
      await state.initialize();
      final cold = transport([503]);
      final r1 = await runOnce(cold.api, state);
      expect(r1['sent'], 0);
      expect(cold.peer.sent, isEmpty);
      // 보류 중에 durable해진 요청 ID(원문 em3_cold의 같은 ID 복구에 해당).
      final held = await heldEventId(state);
      expect(held, isNotNull, reason: 'held request stays durable');
      // 외부에서 complete snapshot 적용(다른 경로가 전달) 뒤 재실행.
      expect(await gate.acceptSnapshot(snap('12')), isTrue);
      final t = transport([200]);
      final r2 = await runOnce(t.api, state);
      expect(r2['sent'], 1);
      expect(t.peer.sent.single['account_control_revision'], '12');
      final sentEvent = (t.peer.sent.single['events'] as List).single;
      expect(
        sentEvent['event_id'],
        held,
        reason: 'recovery reuses the held request, no duplicate',
      );
      expect(sentEvent['source_report_id'], 'r');
    },
  );

  test(
    'no applied snapshot holds the shared packet at egress; same packet goes after snapshot',
    () async {
      // 로컬에 스냅샷이 전혀 없다. 싱크는 200을 낸다(서버는 허용) — 그래도
      // 나가지 않는다. 보류는 순전히 로컬 상태다(evaluateRoute Unknown →
      // HoldSend 'ownership_snapshot_pending', send_coordinator).
      var raw = 0;
      final sink = MockClient((req) async {
        raw++;
        return http.Response('{}', 200);
      });
      FrozenPacket packet() => FrozenPacket(
        kind: EgressKind.v2Raw,
        route: 'community-ingest',
        body: const {
          'event_id': 'e-snap-1',
          'request_id': 'r-snap-1',
          'account_control_revision': '12',
        },
        jsonEncoding: true,
      );
      await expectLater(
        sendViaEgress(
          sink: sink,
          origin: 'https://d.invalid',
          publicKey: 'p',
          packet: packet(),
          accessToken: 'synthetic',
          gate: gate,
        ),
        throwsA(
          isA<V3Failure>().having((e) => e.code, 'code', 'ownership_blocked'),
        ),
        reason: 'no snapshot: nothing sent though the server would allow',
      );
      expect(raw, 0);
      expect(await gate.acceptSnapshot(snap('12')), isTrue);
      final res = await sendViaEgress(
        sink: sink,
        origin: 'https://d.invalid',
        publicKey: 'p',
        packet: packet(),
        accessToken: 'synthetic',
        gate: gate,
      );
      expect(res.statusCode, 200);
      expect(raw, 1);
    },
  );

  test(
    'first status failure recovers the new request with the same id',
    () async {
      // em4 snapshot kind: 스냅샷 없이 status가 먼저 실패했다가 복구.
      final state = SqlV3State(store.db, 'hold-snapkind');
      await state.initialize();
      final bad = transport([503]);
      final r1 = await runOnce(bad.api, state);
      expect(r1['sent'], 0);
      expect(bad.peer.sent, isEmpty);
      // 같은 ID = 보류 중에 durable해진 head event_id(원문의 receivedRequestId).
      final held = await heldEventId(state);
      expect(held, isNotNull, reason: 'held request stays durable');
      final good = transport([200]);
      final r2 = await runOnce(good.api, state);
      expect(r2['sent'], 1);
      expect(good.peer.sent.single['account_control_revision'], '12');
      final sentEvent = (good.peer.sent.single['events'] as List).single;
      expect(
        sentEvent['event_id'],
        held,
        reason: 'recovery reuses the held request id, no new id',
      );
      expect(sentEvent['source_report_id'], 'r');
    },
  );

  test(
    'blocked status holds shared sends; unblock resends the same event once',
    () async {
      // 서버 응답은 전부 허용이다(상태 조회 allowed-9, ownership-status
      // allowed-12). 보류는 로컬의 더 최신 차단 기록(rev 13)에서만 온다:
      // 오래된 허용은 새 차단을 풀지 않는다(upload_gate _acceptSnapshot의
      // older-ignore + acceptStatus의 해제 조건).
      expect(
        await gate.accept({
          'account_upload': {...blocked(), 'revision': '13'},
        }, OwnershipControlSource.status),
        isTrue,
      );
      expect(await gate.signingRevision(), isNull);
      final state = SqlV3State(store.db, 'hold-blocked');
      await state.initialize();
      final t = transport([200]);
      final first = await runOnce(t.api, state);
      expect(
        first['sent'],
        0,
        reason: 'newer local block holds despite allowed server',
      );
      expect(t.peer.sent, isEmpty);
      expect(await gate.acceptSnapshot(snap('14')), isTrue);
      final r = await runOnce(t.api, state);
      expect(r['sent'], 1);
      expect(t.peer.sent, hasLength(1));
      expect(t.peer.sent.single['account_control_revision'], '14');
      expect(
        (t.peer.sent.single['events'] as List).single['source_report_id'],
        'r',
      );
    },
  );

  test(
    'null login identity sends nothing; restored identity sends the same event',
    () async {
      // 원문 em4 identity kind: "로그인 신원 null". V3Upload에서는 세션 발급
      // 실패가 아니라 게이트의 로그인 신원 null이다. 서명 핀 없이 전송 대기하고
      // throw하지 않는다(upload.dart D90 signing-pin 대기).
      var identityOk = false;
      const identity = auth.AuthSessionIdentity(
        owner: fixtureOwner,
        loginInstance: 'login-b',
      );
      final idGate = OwnershipUploadGate(
        owner: identity.owner,
        loginInstance: identity.loginInstance,
        dbNamespace: 'db-fixture',
        readIdentity: () async => identityOk ? identity : null,
        sql: <T>(action) => store.transaction<T>((tx) => action(tx)),
        current: () async => true,
      );
      final state = SqlV3State(store.db, 'hold-identity');
      await state.initialize();
      final t = transport([200], bound: idGate);
      final r1 = await runOnce(t.api, state);
      expect(r1['sent'], 0, reason: 'null identity: nothing sent, no throw');
      expect(t.peer.sent, isEmpty);
      // 보류 중에 durable해진 요청 ID(원문의 receivedRequestId에 해당).
      final held = await heldEventId(state);
      expect(held, isNotNull, reason: 'held request stays durable');
      identityOk = true;
      final r = await runOnce(t.api, state);
      expect(r['sent'], 1);
      expect(t.peer.sent.single['account_control_revision'], '12');
      final sentEvent = (t.peer.sent.single['events'] as List).single;
      expect(
        sentEvent['event_id'],
        held,
        reason: 'recovery reuses the held request, no duplicate',
      );
      expect(sentEvent['source_report_id'], 'r');
    },
  );

  test(
    'native fence down holds the shared send; release resends the same event',
    () async {
      // 원문 em4 fence: 차단 중 view가 ACR 9→12로 이동하고, 해제 뒤 미전송분은
      // 새 view로 같은 요청 1건이 나간다(이전 view의 body 핀을 재사용하지 않음).
      await gate.acceptSnapshot(snap('9'));
      final state = SqlV3State(store.db, 'hold-fence');
      await state.initialize();
      final t = transport([200]);
      // 시험 시각은 고정돼 있다. 단계마다 30초 기본 재시도 백오프를 넘긴다.
      var fnow = DateTime.utc(2026, 11, 4, 12);
      var seq = 0;
      Future<Map<String, int>> run() async {
        final r =
            await V3Upload(
              runId: () async => '11111111-1111-8111-811111111111',
              state: state,
              api: t.api,
              session: () async => f.issued(),
              sequence: (_) async => ++seq,
              sign: (_) async =>
                  Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
              current: () async => true,
              now: () => fnow,
            ).run(
              inputs: [f.input('r')],
              version: '2.7.0',
              trigger: 'manual',
              datasetKey: 'a' * 64,
            );
        return r;
      }

      PublicationFence.backend = const NativePublicationBackend();
      addTearDown(() {
        PublicationFence.backend = null;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(NativePublicationBackend.channel, null);
      });
      // 1막: fence down — 송신 0, throw.
      await expectLater(
        run(),
        throwsA(
          isA<V3Failure>().having(
            (e) => e.code,
            'code',
            'ownership_fence_unavailable',
          ),
        ),
        reason: 'fence down: nothing sent',
      );
      expect(t.peer.sent, isEmpty);
      // 보류 중에 durable해진 요청(원문의 receivedRequestId에 해당).
      final held = await heldEventId(state);
      expect(held, isNotNull, reason: 'held request stays durable');
      // 2막: fence 복구 + 차단 중에 이동한 view(ACR 12) 적용. fence 전에
      // 만든 ACR-9 body는 송신되지 않고 rebuild 대상으로만 옮겨진다(원문의
      // "refused-before-submit pin은 replay 금지"와 같은 요구).
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            NativePublicationBackend.channel,
            (call) async => true,
          );
      expect(await gate.acceptSnapshot(snap('12')), isTrue);
      fnow = fnow.add(const Duration(seconds: 31));
      await expectLater(
        run(),
        throwsA(
          isA<V3Failure>().having(
            (e) => e.code,
            'code',
            'ownership_rebuild_required',
          ),
        ),
        reason: 'stale pre-submit body is never sent',
      );
      expect(t.peer.sent, isEmpty);
      // 3막: 같은 요청이 새 view(ACR 12)로 1건 나간다.
      final renewal = await state.read('renewal:$held');
      expect(renewal?.containsKey('proven_unsent'), isTrue);
      expect(
        v3OwnershipRenewalMinimum(
          held!,
          (renewal!['body'] as Map).cast<String, Object?>(),
          renewal,
        ),
        BigInt.zero,
      );
      expect(await gate.signingRevision(), '12');
      fnow = fnow.add(const Duration(seconds: 31));
      final r = await run();
      expect(
        r['sent'],
        1,
        reason:
            'result=$r; active=${(await state.entries('batch:')).length}; holds=${(await state.entries(v3OwnershipUnconfirmed)).length}',
      );
      expect(t.peer.sent, hasLength(1));
      expect(t.peer.sent.single['account_control_revision'], '12');
      final sentEvent = (t.peer.sent.single['events'] as List).single;
      expect(
        sentEvent['event_id'],
        held,
        reason: 'release resends the same held request once',
      );
      expect(sentEvent['source_report_id'], 'r');
    },
  );

  test(
    'cloud coolingDown holds the shared send; release resends the same packet',
    () async {
      await gate.acceptSnapshot(snap('12'));
      var now = DateTime.utc(2026, 11, 4, 12);
      final cloud = CloudAvailability(
        store,
        'https://d.invalid',
        now: () => now,
      );
      CloudAvailability.shared = cloud;
      addTearDown(() {
        CloudAvailability.shared = null;
      });
      await cloud.failed(statusCode: 503);
      final deadline = await cloud.deadline();
      expect(deadline, isNotNull);
      var raw = 0;
      final sink = MockClient((req) async {
        raw++;
        return http.Response('{}', 200);
      });
      FrozenPacket packet() => FrozenPacket(
        kind: EgressKind.v2Raw,
        route: 'community-ingest',
        body: const {
          'event_id': 'e-cloud-1',
          'request_id': 'r-cloud-1',
          'account_control_revision': '12',
        },
        jsonEncoding: true,
      );
      final refused = await sendViaEgress(
        sink: sink,
        origin: 'https://d.invalid',
        publicKey: 'p',
        packet: packet(),
        accessToken: 'synthetic',
        gate: gate,
      );
      expect(raw, 0, reason: 'cooling down: nothing sent');
      expect(refused.statusCode, 503);
      now = deadline!.add(const Duration(seconds: 1));
      final sentBodies = <String>[];
      final sink2 = MockClient((req) async {
        raw++;
        sentBodies.add(utf8.decode(req.bodyBytes));
        return http.Response('{}', 200);
      });
      final res = await sendViaEgress(
        sink: sink2,
        origin: 'https://d.invalid',
        publicKey: 'p',
        packet: packet(),
        accessToken: 'synthetic',
        gate: gate,
      );
      expect(raw, 1);
      expect(res.statusCode, 200);
      expect(sentBodies, hasLength(1));
      final body = jsonDecode(sentBodies.single) as Map;
      expect(body['event_id'], 'e-cloud-1');
      expect(body['request_id'], 'r-cloud-1');
      expect(body['account_control_revision'], '12');
    },
  );

  test(
    'sendViaEgress starts response timeout after pre-submit delay and onSubmitted (even if onSubmitted throws)',
    () async {
      final events = <String>[];
      final inFlight = Completer<http.Response>();
      var delayed = false;
      Future<http.Response>? actual;
      final sink = _OrderedTestSink(() {
        events.add('sink_entered');
        return inFlight.future;
      });
      final packet = FrozenPacket(
        kind: EgressKind.readControl,
        route: 'community-account/status',
        body: const {'protocol': 1},
        jsonEncoding: true,
      );
      final timed = sendViaEgress(
        sink: sink,
        origin: 'https://d.invalid',
        publicKey: 'p',
        packet: packet,
        accessToken: 'synthetic',
        timeout: const Duration(milliseconds: 50),
        current: () async {
          if (!delayed) {
            delayed = true;
            await Future<void>.delayed(const Duration(milliseconds: 120));
            events.add('pre_submit_done');
          }
          return true;
        },
        onSubmitted: () => events.add('on_submitted'),
        onActual: (future) => actual = future,
      );
      expect(
        actual,
        isNotNull,
        reason: 'onActual must receive the untimed Future synchronously (D77)',
      );
      var timedOut = false;
      try {
        try {
          await timed;
        } on TimeoutException {
          timedOut = true;
          events.add('timeout_caught');
        }
        expect(timedOut, isTrue);
        expect(
          events,
          ['pre_submit_done', 'sink_entered', 'on_submitted', 'timeout_caught'],
        );
        inFlight.complete(http.Response('{"late":"ok"}', 200));
        final resolved = await actual!;
        events.add('actual_resolved');
        expect(resolved.statusCode, 200);
        expect(resolved.body, '{"late":"ok"}');
        expect(events, [
          'pre_submit_done',
          'sink_entered',
          'on_submitted',
          'timeout_caught',
          'actual_resolved',
        ]);
      } finally {
        if (!inFlight.isCompleted) {
          inFlight.complete(http.Response('{}', 200));
        }
        await actual;
      }

      // onSubmitted throwing must still start the response timeout (try/finally).
      final unhandled = <Object>[];
      final inFlight2 = Completer<http.Response>();
      Future<http.Response>? actual2;
      var throwingSubmittedCalls = 0;
      await runZonedGuarded(
        () async {
          final sink2 = _OrderedTestSink(() => inFlight2.future);
          final timed2 = sendViaEgress(
            sink: sink2,
            origin: 'https://d.invalid',
            publicKey: 'p',
            packet: packet,
            accessToken: 'synthetic',
            timeout: const Duration(milliseconds: 50),
            onSubmitted: () {
              throwingSubmittedCalls++;
              throw StateError('observer failure');
            },
            onActual: (future) => actual2 = future,
          );
          expect(actual2, isNotNull);
          await expectLater(timed2, throwsA(isA<TimeoutException>()));
          expect(throwingSubmittedCalls, 1);
          inFlight2.complete(http.Response('{"after_throw":true}', 200));
          final resolved2 = await actual2!;
          expect(resolved2.statusCode, 200);
          expect(resolved2.body, '{"after_throw":true}');
          await Future<void>.delayed(const Duration(milliseconds: 10));
        },
        (error, _) => unhandled.add(error),
      );
      expect(unhandled, isEmpty);
    },
  );

  test(
    'sendViaEgress returns early cloud.admit refusal and propagates pre-submit error without waiting for timeout or leaking unhandled errors',
    () async {
      final unhandled = <Object>[];
      await runZonedGuarded(
        () async {
          final now = DateTime.utc(2026, 11, 5, 12);
          final cloud = CloudAvailability(
            store,
            'https://d.invalid',
            now: () => now,
          );
          CloudAvailability.shared = cloud;
          addTearDown(() => CloudAvailability.shared = null);
          await cloud.failed(statusCode: 503);

          var raw = 0;
          var submitted = 0;
          final sink = MockClient((_) async {
            raw++;
            return http.Response('{}', 200);
          });
          final packet = FrozenPacket(
            kind: EgressKind.readControl,
            route: 'community-account/status',
            body: const {'protocol': 1},
            jsonEncoding: true,
          );

          // 1) cloud.admit refusal returns immediately without waiting for timeout.
          Future<http.Response>? actualRefusal;
          final sw1 = Stopwatch()..start();
          final refused = await sendViaEgress(
            sink: sink,
            origin: 'https://d.invalid',
            publicKey: 'p',
            packet: packet,
            accessToken: 'synthetic',
            timeout: const Duration(seconds: 30),
            onSubmitted: () => submitted++,
            onActual: (future) => actualRefusal = future,
          );
          sw1.stop();
          expect(actualRefusal, isNotNull);
          expect(refused.statusCode, 503);
          expect((await actualRefusal!).statusCode, 503);
          expect(raw, 0);
          expect(submitted, 0);
          expect(sw1.elapsed, lessThan(const Duration(seconds: 5)));

          // 2) current() == false propagates immediately without waiting for timeout
          //    and without leaving an unhandled async error on actual.
          CloudAvailability.shared = null;
          Future<http.Response>? actualRejected;
          final sw2 = Stopwatch()..start();
          await expectLater(
            sendViaEgress(
              sink: sink,
              origin: 'https://d.invalid',
              publicKey: 'p',
              packet: packet,
              accessToken: 'synthetic',
              timeout: const Duration(seconds: 30),
              current: () async => false,
              onSubmitted: () => submitted++,
              onActual: (future) => actualRejected = future,
            ),
            throwsA(
              isA<V3Failure>().having((e) => e.code, 'code', 'context_mismatch'),
            ),
          );
          sw2.stop();
          expect(actualRejected, isNotNull);
          expect(raw, 0);
          expect(submitted, 0);
          expect(sw2.elapsed, lessThan(const Duration(seconds: 5)));

          // 3) Late actual error after response timeout must not leak unhandled errors.
          final lateError = Completer<http.Response>();
          final sink3 = _OrderedTestSink(() => lateError.future);
          await expectLater(
            sendViaEgress(
              sink: sink3,
              origin: 'https://d.invalid',
              publicKey: 'p',
              packet: packet,
              accessToken: 'synthetic',
              timeout: const Duration(milliseconds: 30),
              onSubmitted: () => submitted++,
            ),
            throwsA(isA<TimeoutException>()),
          );
          expect(submitted, 1);
          lateError.completeError(http.ClientException('late failure'));
          await Future<void>.delayed(const Duration(milliseconds: 20));
        },
        (error, _) => unhandled.add(error),
      );
      expect(unhandled, isEmpty);
    },
  );

  test(
    'sendViaEgress preSubmitTimeout aborts stalled current/windowCurrent without zombie sink send, releases probe lease, and leaks no unhandled errors',
    () async {
      final unhandled = <Object>[];
      Object? bodyError;
      StackTrace? bodyStack;
      final done = Completer<void>();
      runZonedGuarded(
        () async {
          try {
            final now = DateTime.utc(2026, 11, 5, 12);
            final cloud = CloudAvailability(
              store,
              'https://d.invalid',
              now: () => now,
            );
            CloudAvailability.shared = cloud;
            addTearDown(() => CloudAvailability.shared = null);

            var raw = 0;
            var submitted = 0;
            final sink = _OrderedTestSink(() {
              raw++;
              return Future.value(http.Response('{"ok":true}', 200));
            });
            final packet = FrozenPacket(
              kind: EgressKind.readControl,
              route: 'community-account/status',
              body: const {'protocol': 1},
              jsonEncoding: true,
            );

            // 1) Stall inside prepareAttempt's `current` check. The pre-submit
            //    deadline is a manual timer: the test enters `current()` before
            //    firing the deadline, so a slow SQLite `cloud.admit()` under CPU
            //    load can never cancel the send before `current()` runs.
            final currentGate = Completer<bool>();
            final currentEntered = Completer<void>();
            final currentScope = _ManualPreSubmitTimerScope();
            Future<http.Response>? actual1;
            try {
              await _runWithManualPreSubmitTimer(
                limit: const Duration(milliseconds: 50),
                scope: currentScope,
                body: () async {
                  final timed1 = sendViaEgress(
                    sink: sink,
                    origin: 'https://d.invalid',
                    publicKey: 'p',
                    packet: packet,
                    accessToken: 'synthetic',
                    timeout: const Duration(seconds: 30),
                    preSubmitTimeout: const Duration(milliseconds: 50),
                    current: () {
                      if (!currentEntered.isCompleted) {
                        currentEntered.complete();
                      }
                      return currentGate.future;
                    },
                    onSubmitted: () => submitted++,
                    onActual: (future) => actual1 = future,
                  );
                  // Wait until cloud.admit() finished and current() was entered.
                  await currentEntered.future.timeout(
                    const Duration(seconds: 5),
                  );
                  expect(currentScope.timer, isNotNull);
                  expect(currentScope.timer!.isActive, isTrue);
                  currentScope.timer!.fire();
                  await expectLater(
                    timed1.timeout(const Duration(seconds: 5)),
                    throwsA(
                      isA<TimeoutException>()
                          .having(
                            (e) => e.duration,
                            'duration',
                            const Duration(milliseconds: 50),
                          )
                          .having(
                            (e) => e.message,
                            'message',
                            'Pre-submit not completed',
                          ),
                    ),
                  );
                },
              );
              currentGate.complete(true);
              expect(actual1, isNotNull);
              await expectLater(
                actual1!,
                throwsA(
                  isA<V3Failure>().having(
                    (e) => e.code,
                    'code',
                    'context_mismatch',
                  ),
                ),
              );
              await Future<void>.delayed(const Duration(milliseconds: 20));
              expect(raw, 0, reason: 'late current() must never reach raw sink');
              expect(submitted, 0);
              expect(
                await store.leaseRow('${cloud.key}:probe'),
                isNull,
                reason:
                    'cloud probe lease must be released after pre-submit timeout',
              );
            } finally {
              if (!currentGate.isCompleted) currentGate.complete(false);
            }

            // 2) Stall inside submit's final `windowCurrent` check right before commitNow.
            final windowGate = Completer<bool>();
            final windowEntered = Completer<void>();
            final windowScope = _ManualPreSubmitTimerScope();
            Future<http.Response>? actual2;
            try {
              await _runWithManualPreSubmitTimer(
                limit: const Duration(milliseconds: 50),
                scope: windowScope,
                body: () async {
                  final timed2 = sendViaEgress(
                    sink: sink,
                    origin: 'https://d.invalid',
                    publicKey: 'p',
                    packet: packet,
                    accessToken: 'synthetic',
                    timeout: const Duration(seconds: 30),
                    preSubmitTimeout: const Duration(milliseconds: 50),
                    current: () async => true,
                    windowCurrent: () {
                      if (!windowEntered.isCompleted) {
                        windowEntered.complete();
                      }
                      return windowGate.future;
                    },
                    onSubmitted: () => submitted++,
                    onActual: (future) => actual2 = future,
                  );
                  // Wait until cloud.admit(), current() and prepareAttempt()
                  // finished and windowCurrent() was entered.
                  await windowEntered.future.timeout(
                    const Duration(seconds: 5),
                  );
                  expect(windowScope.timer, isNotNull);
                  expect(windowScope.timer!.isActive, isTrue);
                  windowScope.timer!.fire();
                  await expectLater(
                    timed2.timeout(const Duration(seconds: 5)),
                    throwsA(
                      isA<TimeoutException>()
                          .having(
                            (e) => e.duration,
                            'duration',
                            const Duration(milliseconds: 50),
                          )
                          .having(
                            (e) => e.message,
                            'message',
                            'Pre-submit not completed',
                          ),
                    ),
                  );
                },
              );
              windowGate.complete(true);
              expect(actual2, isNotNull);
              await expectLater(
                actual2!,
                throwsA(
                  isA<V3Failure>().having(
                    (e) => e.code,
                    'code',
                    'context_mismatch',
                  ),
                ),
              );
              await Future<void>.delayed(const Duration(milliseconds: 20));
              expect(
                raw,
                0,
                reason:
                    'late windowCurrent() right before commitNow must never send',
              );
              expect(submitted, 0);
              expect(
                await store.leaseRow('${cloud.key}:probe'),
                isNull,
                reason:
                    'cloud probe lease must be released after windowCurrent timeout',
              );
            } finally {
              if (!windowGate.isCompleted) windowGate.complete(false);
            }

            // 3) Expire while awaiting cloud.admit(), BEFORE current() is
            //    entered. The manual timer is fired synchronously right after
            //    sendViaEgress() returns, so this symmetric path is
            //    deterministic: the timed view sees 'Pre-submit not completed'
            //    while the actual wire view sees 'Pre-submit cancelled', and
            //    current() is never called.
            var currentCalled = false;
            final admitScope = _ManualPreSubmitTimerScope();
            Future<http.Response>? actual3;
            await _runWithManualPreSubmitTimer(
              limit: const Duration(milliseconds: 50),
              scope: admitScope,
              body: () async {
                final timed3 = sendViaEgress(
                  sink: sink,
                  origin: 'https://d.invalid',
                  publicKey: 'p',
                  packet: packet,
                  accessToken: 'synthetic',
                  timeout: const Duration(seconds: 30),
                  preSubmitTimeout: const Duration(milliseconds: 50),
                  current: () async {
                    currentCalled = true;
                    return true;
                  },
                  onSubmitted: () => submitted++,
                  onActual: (future) => actual3 = future,
                );
                // Attach the actual-view listener before firing, then fire
                // while admit() is still pending (current() not yet entered).
                final actualCheck = expectLater(
                  actual3!,
                  throwsA(
                    isA<TimeoutException>()
                        .having(
                          (e) => e.duration,
                          'duration',
                          const Duration(milliseconds: 50),
                        )
                        .having(
                          (e) => e.message,
                          'message',
                          'Pre-submit cancelled',
                        ),
                  ),
                );
                expect(admitScope.timer, isNotNull);
                expect(admitScope.timer!.isActive, isTrue);
                admitScope.timer!.fire();
                await expectLater(
                  timed3.timeout(const Duration(seconds: 5)),
                  throwsA(
                    isA<TimeoutException>()
                        .having(
                          (e) => e.duration,
                          'duration',
                          const Duration(milliseconds: 50),
                        )
                        .having(
                          (e) => e.message,
                          'message',
                          'Pre-submit not completed',
                        ),
                  ),
                );
                await actualCheck;
              },
            );
            expect(currentCalled, isFalse);
            expect(raw, 0);
            expect(submitted, 0);
            expect(
              await store.leaseRow('${cloud.key}:probe'),
              isNull,
              reason: 'cloud probe lease must be released after admit timeout',
            );

            // 4) Verify immediate subsequent request is not blocked by a stale probe lease.
            final followUp = await sendViaEgress(
              sink: sink,
              origin: 'https://d.invalid',
              publicKey: 'p',
              packet: packet,
              accessToken: 'synthetic',
              onSubmitted: () => submitted++,
            );
            expect(followUp.statusCode, 200);
            expect(raw, 1);
            expect(submitted, 1);
          } catch (error, stack) {
            bodyError = error;
            bodyStack = stack;
          } finally {
            done.complete();
          }
        },
        (error, _) => unhandled.add(error),
      );
      await done.future;
      if (bodyError != null) {
        Error.throwWithStackTrace(bodyError!, bodyStack!);
      }
      expect(unhandled, isEmpty);
    },
  );
}

class _OrderedTestSink extends http.BaseClient {
  _OrderedTestSink(this._onSend);
  final Future<http.Response> Function() _onSend;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final future = _onSend();
    return future.then(
      (response) => http.StreamedResponse(
        Stream.value(response.bodyBytes),
        response.statusCode,
        headers: response.headers,
        request: request,
      ),
    );
  }
}

/// Test-only manual timer for the pre-submit deadline.
///
/// [sendViaEgress] creates its pre-submit timer with `Timer(limit, ...)`. The
/// real wall clock makes that timer race `cloud.admit()`: under CPU load the
/// SQLite lease can outlive the deadline, so the send is cancelled with
/// `Pre-submit cancelled` before `current()` is even entered. A
/// [ZoneSpecification.createTimer] hook swaps in this timer instead, letting
/// the test fire the deadline only after the intended step was reached.
class _ManualTimer implements Timer {
  _ManualTimer(this.duration, this._callback);

  final Duration duration;
  final void Function() _callback;
  bool _active = true;

  @override
  bool get isActive => _active;

  @override
  int get tick => 0;

  @override
  void cancel() {
    _active = false;
  }

  /// Fires the captured callback exactly once, only while still active.
  void fire() {
    if (!_active) return;
    _active = false;
    _callback();
  }
}

/// Holds the single captured pre-submit timer for one controlled send.
class _ManualPreSubmitTimerScope {
  _ManualTimer? timer;
}

/// Runs [body] in a child zone that hands the FIRST timer created with
/// [limit] to [scope] instead of the real event loop. Every other timer
/// (sqflite work, `Future.timeout`, response timers...) is created by the
/// parent zone unchanged, so unrelated timing keeps its normal behaviour.
Future<T> _runWithManualPreSubmitTimer<T>({
  required Duration limit,
  required _ManualPreSubmitTimerScope scope,
  required Future<T> Function() body,
}) {
  return runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      createTimer: (self, parent, zone, duration, callback) {
        if (scope.timer == null && duration == limit) {
          final timer = _ManualTimer(duration, callback);
          scope.timer = timer;
          return timer;
        }
        return parent.createTimer(zone, duration, callback);
      },
    ),
  );
}
