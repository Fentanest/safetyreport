// ignore_for_file: avoid_print, empty_catches, unused_import, unused_local_variable
import 'package:safetyreport/community/ownership/send_coordinator.dart';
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

  // 455-P2-B audit for the v3 envelope family: a first-preparation failure
  // (token, execution context, budget, signing) leaves nothing that could turn
  // into a permanent hold: after the condition clears the SAME domain event is
  // sent once (stored body, if any, is fresh-treated against the applied view).
  for (final kind in ['token', 'current', 'budget', 'sign']) {
    test('v3 envelope recovers after a first preparation failure: $kind', () async {
      await gate.acceptSnapshot(OwnershipSnapshot('1', c.allowedCtl('9'), const [], const []));
      var broken = true;
      final peer = f.Api();
      final budget = SliceSendBudget(maxRequests: 4, deadline: DateTime.now().toUtc().add(const Duration(hours: 1)));
      final api = V3Http(origin: 'https://d.invalid', publicKey: 'public', client: MockClient((req) async {
        final route = req.url.path.split('/functions/v1/').last;
        if (route == 'community-account/status') return http.Response(jsonEncode({'account_upload': c.allowedCtl('9')}), 200);
        final body = (jsonDecode(utf8.decode(req.headers['content-encoding'] == 'gzip' ? gzip.decode(req.bodyBytes) : req.bodyBytes)) as Map).cast<String, Object?>();
        return http.Response(jsonEncode(await peer.post(route, body, compressed: route == 'community-ingest-v3')), 200);
      }),
          token: ({rejected}) async => kind == 'token' && broken ? null : 'synthetic',
          current: () async => !(kind == 'current' && broken),
          sendBudget: kind == 'budget' ? _Toggle(budget, () => broken) : budget)..ownershipGate = gate;
      final state = SqlV3State(store.db, 'audit-$kind');
      await state.initialize();
      var now = DateTime.utc(2026, 11, 4, 12), seq = 0;
      V3Upload upload() => V3Upload(runId: () async => '11111111-1111-4111-8111-111111111111', state: state, api: api, session: () async => f.issued(), sequence: (_) async => ++seq,
          sign: (_) async { if (kind == 'sign' && broken) { throw StateError('keystore unavailable'); } return Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]); },
          current: () async => true, now: () => now);
      Future<void> run() async {
        try { await upload().run(inputs: [f.input('r')], version: '2.7.0', trigger: 'manual', datasetKey: 'a' * 64); } on V3Failure {} on StateError {}
        now = now.add(const Duration(minutes: 10));
      }
      await run();
      expect(peer.sent, isEmpty, reason: 'nothing is sent while the preparation is broken ($kind)');
      broken = false;
      await run();
      await run();
      expect(peer.sent, hasLength(1), reason: 'one request after recovery ($kind)');
      expect(peer.originals, hasLength(1));
      expect(peer.sent.single['account_control_revision'], '9');
    });
  }
}

/// Budget wrapper that refuses every reservation while [broken].
class _Toggle implements SendBudget {
  _Toggle(this.inner, this.broken);
  final SendBudget inner;
  final bool Function() broken;
  @override
  Future<BudgetReservation?> reserve({bool control = false}) async => broken() ? null : inner.reserve(control: control);
}
