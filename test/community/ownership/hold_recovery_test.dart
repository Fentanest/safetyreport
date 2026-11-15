// 공유 보류·해제 때 일반 업로드 재개 요구 — em3_floor·em3_cold·em4(snapshot·
// blocked·identity·fence·cloud)의 삭제 challenge 차량을 정상 경로로 옮긴 것.
// V3Upload + PublicationFence + CloudAvailability + sendViaEgress egress,
// 실제 제품 객체·실제 SQLite, 옛 가짜 금지.
// 같은 값 1:1: hold 중 송신 0, 해제·복구 뒤 같은 event 1건 송신.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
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
import 'package:flutter/services.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../v3/upload_test.dart' as f;
import './common_status_test.dart' as c;
import './support_summary_test.dart' show blocked;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  late OwnershipUploadGate gate;
  setUp(() async {
    sqfliteFfiInit();
    dir = await Directory.systemTemp.createTemp('own-holdrec-');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope',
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
      'owner_id': '33333333-3333-3333-333333333333',
      'login_instance': 'login-b',
    });
    gate =
        (await OwnershipUploadGate.forStore(
          store,
          readIdentity: () async => const auth.AuthSessionIdentity(
            owner: '33333333-3333-3333-333333333333',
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
                  : c.allowedCtl('9'),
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
                  as Map).cast<String, Object?>();
          if (rbody['event_ids'] is! List) {
            return http.Response(
              jsonEncode({'protocol': 3, 'results': []}),
              200,
            );
          }
        }
        if (route == 'community-ingest-v3/ownership-status') {
          final code = statusScript[n < statusScript.length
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
                  : c.page(rev: '10', account: c.allowedCtl('12')),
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
                as Map).cast<String, Object?>();
        return http.Response(
          jsonEncode(
            await peer.post(route, body, compressed: true),
          ),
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
    final r = await V3Upload(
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

  /// 보류 중에 durable해진 요청의 event_id(`head:r` — upload.dart headKey).
  /// 원문 em4의 receivedRequestId에 해당한다: 같은 값을 복구 송신이 재사용한다.
  Future<String?> heldEventId(SqlV3State state) async =>
      ((await state.read('head:r'))?['event'] as Map?)?['event_id'] as String?;

  test(
    'floor hold: observed higher control refreshes on the fresh run and sends once',
    () async {
      await gate.acceptSnapshot(snap('9'));
      await gate.accept(
        {'account_upload': c.allowedCtl('12')},
        OwnershipControlSource.receipts,
      );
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
        await gate.accept(
          {
            'account_upload': {...blocked(), 'revision': '13'},
          },
          OwnershipControlSource.status,
        ),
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
      expect(await gate.acceptSnapshot(snap('13')), isTrue);
      final r = await runOnce(t.api, state);
      expect(r['sent'], 1);
      expect(t.peer.sent, hasLength(1));
      expect(t.peer.sent.single['account_control_revision'], '13');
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
        owner: '33333333-3333-333333333333',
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
        final r = await V3Upload(
          runId: () async => '11111111-1111-8111-811111111111',
          state: state,
          api: t.api,
          session: () async => f.issued(),
          sequence: (_) async => ++seq,
          sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
          current: () async => true,
          now: () => fnow,
        ).run(
          inputs: [f.input('r')],
          version: '2.7.0',
          trigger: 'manual',
          datasetKey: 'a' * 64,
        );
        return {'sent': r['sent'] as int, 'acked': r['acked'] as int};
      }

      PublicationFence.backend = const NativePublicationBackend();
      addTearDown(() {
        PublicationFence.backend = null;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              NativePublicationBackend.channel,
              null,
            );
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
      fnow = fnow.add(const Duration(seconds: 31));
      final r = await run();
      expect(r['sent'], 1);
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
      final cloud = CloudAvailability(store, 'https://d.invalid', now: () => now);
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
}
