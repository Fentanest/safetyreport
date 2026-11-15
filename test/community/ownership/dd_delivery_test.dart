// ignore_for_file: avoid_print, empty_catches, unused_import
import 'package:safetyreport/community/ownership/send_coordinator.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/authorized_sql.dart' as auth;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/ownership/common_status.dart';
import 'package:safetyreport/community/ownership/upload_gate.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/wire.dart';
import '../v3/upload_test.dart' as f;
import './common_status_test.dart' as c;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  late OwnershipUploadGate gate;
  setUp(() async {
    sqfliteFfiInit();
    dir = await Directory.systemTemp.createTemp('own-r3-');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', path: '${dir.path}/community.db', factory: databaseFactoryFfi);
    await store.setMeta('db_incarnation', 'db-fixture');
    await store.db.execute(AuthCommitFence.schema);
    await store.db.insert('auth_authority', {'id': 1, 'format_version': 1, 'db_incarnation': 'db-fixture', 'auth_generation': 1, 'phase': 'stable', 'owner_id': '33333333-3333-4333-8333-333333333333', 'login_instance': 'login-b'});
    gate = (await OwnershipUploadGate.forStore(store, readIdentity: () async => const auth.AuthSessionIdentity(owner: '33333333-3333-4333-8333-333333333333', loginInstance: 'login-b')))!;
  });
  tearDown(() async { await CommunityStore.closeForTest(store.path); await dir.delete(recursive: true); });

  // Why "every stored body is fresh" is fail-closed (D100): a stored batch is
  // either (a) still at the applied ACR -> its ORIGINAL bytes/request_id go out
  // again and the server answers by request digest (exact replay, never a
  // second write), or (b) at a stale ACR -> NeedsRebuild: the SAME domain event
  // (event_id, source revision) is wrapped in a NEW transport (new request_id/
  // sequence/signature). Stale-ACR bytes are never sent. The server dedupes by
  // event identity, so a lost-response commit followed by a rebuild stores the
  // event ONCE (peer.originals is keyed by event_id).
  for (final moved in [false, true]) {
    test('lost response then ${moved ? 'ACR moved: rebuilt transport' : 'ACR unchanged: exact replay'} - the server holds the event once', () async {
      await gate.acceptSnapshot(OwnershipSnapshot('1', c.allowedCtl('9'), const [], const []));
      var statusCtl = '9';
      final peer = f.Api()..lose = true;
      final api = V3Http(origin: 'https://d.invalid', publicKey: 'public', client: MockClient((req) async {
        final route = req.url.path.split('/functions/v1/').last;
        if (route == 'community-account/status') return http.Response(jsonEncode({'account_upload': c.allowedCtl(statusCtl)}), 200);
        final body = (jsonDecode(utf8.decode(req.headers['content-encoding'] == 'gzip' ? gzip.decode(req.bodyBytes) : req.bodyBytes)) as Map).cast<String, Object?>();
        return http.Response(jsonEncode(await peer.post(route, body, compressed: route == 'community-ingest-v3')), 200);
      }), token: ({rejected}) async => 'synthetic', current: () async => true)..ownershipGate = gate;
      final state = SqlV3State(store.db, 'delivery-${moved ? 'moved' : 'same'}');
      await state.initialize();
      var now = DateTime.utc(2026, 11, 4, 12);
      var seq = 0;
      V3Upload upload() => V3Upload(runId: () async => '11111111-1111-4111-8111-111111111111', state: state, api: api, session: () async => f.issued(), sequence: (_) async => ++seq, sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]), current: () async => true, now: () => now);
      Future<void> run() async {
        try { await upload().run(inputs: [f.input('r')], version: '2.7.0', trigger: 'manual', datasetKey: 'a' * 64); } on TimeoutException {} on V3Failure {}
        now = now.add(const Duration(minutes: 10));
      }
      await run(); // committed on the server, response lost
      expect(peer.sent, hasLength(1));
      expect(peer.sent.single['account_control_revision'], '9');
      if (moved) {
        statusCtl = '10';
        expect(await gate.acceptSnapshot(OwnershipSnapshot('2', c.allowedCtl('10'), const [], const [])), isTrue);
      }
      await run();
      await run(); // a further run must not create a third transport
      final acr = [for (final b in peer.sent) b['account_control_revision']];
      final ids = [for (final b in peer.sent) b['request_id']];
      final events = [for (final b in peer.sent) (b['events'] as List).single['event_id']];
      print('DELIVERY moved=$moved acr=$acr ids=${ids.toSet().length} events=${events.toSet().length} serverEvents=${peer.originals.length}');
      expect(peer.originals, hasLength(1), reason: 'one domain event identity => one server event');
      expect(events.toSet(), hasLength(1));
      if (moved) {
        expect(acr.first, '9');
        expect(acr.skip(1).every((v) => v == '10'), isTrue, reason: 'a stale-ACR body is never sent again');
        expect(ids.toSet().length, greaterThan(1), reason: 'a changed body gets a NEW request id');
      } else {
        expect(ids.toSet(), hasLength(1), reason: 'unchanged ACR: the exact original request id/bytes');
        expect(acr.toSet(), {'9'});
      }
    });
  }
}
