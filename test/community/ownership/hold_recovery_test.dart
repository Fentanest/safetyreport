// 공유 보류·해제 때 일반 업로드 재개 요구 — em3_floor·em3_cold·em4(snapshot·
// blocked·identity)의 삭제 challenge 차량을 V3Upload 정상 경로로 옮긴 것.
// 같은 값 1:1: hold 중 송신 0, 해제·복구 뒤 같은 event 1건 송신.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/authorized_sql.dart' as auth;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/ownership/common_status.dart';
import 'package:safetyreport/community/ownership/upload_gate.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/upload.dart';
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
    store = await CommunityStore.open(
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
    )..ownershipGate = gate;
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
      // 외부에서 complete snapshot 적용(다른 경로가 전달) 뒤 재실행.
      expect(await gate.acceptSnapshot(snap('12')), isTrue);
      final t = transport([200]);
      final r2 = await runOnce(t.api, state);
      expect(r2['sent'], 1);
      expect(t.peer.sent.single['account_control_revision'], '12');
      final events = [
        for (final b in t.peer.sent) (b['events'] as List).single['event_id'],
      ];
      expect(events.toSet(), hasLength(1));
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
      final good = transport([200]);
      final r2 = await runOnce(good.api, state);
      expect(r2['sent'], 1);
      expect(good.peer.sent.single['account_control_revision'], '12');
      final ids = good.peer.sent.map((b) => b['request_id']);
      expect(ids.toSet(), hasLength(1));
    },
  );

  test(
    'blocked status holds shared sends; unblock resends the same event once',
    () async {
      await gate.acceptSnapshot(
        OwnershipSnapshot('1', c.allowedCtl('3'), const [], const []),
      );
      expect(
        await gate.accept(
          {'account_upload': blocked()},
          OwnershipControlSource.status,
        ),
        isTrue,
      );
      expect(await gate.signingRevision(), isNull);
      final state = SqlV3State(store.db, 'hold-blocked');
      await state.initialize();
      final held = transport([200], blockedAccount: true);
      final first = await runOnce(held.api, state);
      expect(
        first['sent'],
        0,
        reason: 'blocked shared send is refused without throw',
      );
      expect(held.peer.sent, isEmpty);
      expect(await gate.acceptSnapshot(snap('12')), isTrue);
      final t = transport([200]);
      final r = await runOnce(t.api, state);
      expect(r['sent'], 1);
      expect(t.peer.sent.single['account_control_revision'], '12');
    },
  );

  test(
    'unusable session sends nothing; restored session sends the same event',
    () async {
      await gate.acceptSnapshot(snap('12'));
      final state = SqlV3State(store.db, 'hold-identity');
      await state.initialize();
      var broken = true;
      var seq = 0;
      Future<Map<String, int>> run() => V3Upload(
        runId: () async => '11111111-1111-4111-8111-111111111111',
        state: state,
        api: transport([200]).api,
        session: () async {
          if (broken) throw const V3Failure('session_unavailable', retryable: false);
          return f.issued();
        },
        sequence: (_) async => ++seq,
        sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
        current: () async => true,
        now: () => DateTime.utc(2026, 11, 4, 12),
      ).run(
        inputs: [f.input('r')],
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: 'a' * 64,
      ).then(
        (r) => {'sent': r['sent'] as int, 'acked': r['acked'] as int},
      );
      await expectLater(run(), throwsA(isA<V3Failure>()));
      broken = false;
      final r = await run();
      expect(r['sent'], 1);
    },
  );
}
