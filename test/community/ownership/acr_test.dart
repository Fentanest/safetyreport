// D90 account_control_revision (server contract 7736318e): signed into new
// mutations, taken from the applied own snapshot, exact stale handling.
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
import 'package:safetyreport/community/campaign/reconcile_request.dart';
import 'package:safetyreport/community/campaign/manifest.dart';
import 'package:safetyreport/community/campaign/run_key.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/upload.dart';
import '../v3/upload_test.dart' as f;
import 'common_status_test.dart' as c;

class RefreshOnce extends f.Api {
  bool refuse = true;
  @override
  Future<Map<String, Object?>> post(
    String route,
    Map<String, Object?> body, {
    bool compressed = false,
  }) async {
    if (route == 'community-ingest-v3' && refuse) {
      refuse = false;
      throw const V3Failure(
        'ownership_refresh_required',
        retryable: false,
        queueHold: true,
        httpStatus: 403,
      );
    }
    return super.post(route, body, compressed: compressed);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  late OwnershipUploadGate gate;
  setUp(() async {
    sqfliteFfiInit();
    dir = await Directory.systemTemp.createTemp('acr-test-');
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
      'owner_id': 'owner-b',
      'login_instance': 'login-b',
    });
    gate = (await OwnershipUploadGate.forStore(
      store,
      readIdentity: () async => const auth.AuthSessionIdentity(
        owner: 'owner-b',
        loginInstance: 'login-b',
      ),
    ))!;
  });
  tearDown(() async {
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  OwnershipSnapshot snap(String control) =>
      OwnershipSnapshot('1', c.allowedCtl(control), const [], const []);

  test('an explicitly applied complete snapshot of 0 is the only normal 0', () async {
    expect(await gate.signingRevision(), isNull);
    await gate.acceptSnapshot(snap('0'));
    expect(await gate.signingRevision(), '0');
  });

  test(
    'value = the applied snapshot control revision (decimal string); never incremented',
    () async {
      // D90: nothing applied = hold (null), never a default '0'.
      expect(await gate.signingRevision(), isNull);
      await gate.acceptSnapshot(snap('9'));
      expect(await gate.signingRevision(), '9');
      // a later status/403 body that raises the control holds new signing
      // (null) until its complete snapshot is applied; the number is never used
      await gate.accept({
        'account_upload': c.allowedCtl('12'),
      }, OwnershipControlSource.status);
      expect(await gate.signingRevision(), isNull);
      await gate.acceptSnapshot(snap('12'));
      expect(await gate.signingRevision(), '12');
    },
  );

  test('NEW envelope carries the revision inside the signed bytes', () async {
    await gate.acceptSnapshot(snap('9'));
    final peer = f.Api();
    final transport = V3Http(
      origin: 'https://own.invalid',
      publicKey: 'public',
      client: MockClient((req) async {
        final route = req.url.path.split('/functions/v1/').last;
        final body =
            jsonDecode(
                  utf8.decode(
                    req.headers['content-encoding'] == 'gzip'
                        ? gzip.decode(req.bodyBytes)
                        : req.bodyBytes,
                  ),
                )
                as Map<String, Object?>;
        final value = route == 'community-account/status'
            ? {'account_upload': c.allowedCtl('9')}
            : route.endsWith('ownership-status')
            ? c.page(account: c.allowedCtl('9'))
            : await peer.post(
                route,
                body,
                compressed: route == 'community-ingest-v3',
              );
        return http.Response(jsonEncode(value), 200);
      }),
      token: ({rejected}) async => 'synthetic',
      current: () async => true,
    )..ownershipGate = gate;
    final lane = V3Upload(
      runId: () async => '11111111-1111-4111-8111-111111111111',
      state: f.Memory(),
      api: transport,
      session: () async => f.issued(),
      sequence: (_) async => 1,
      sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      current: () async => true,
    );
    await lane.run(
      inputs: [f.input('x')],
      version: '2.7.0',
      trigger: 'manual',
      datasetKey: 'a' * 64,
    );
    expect(peer.sent.single['account_control_revision'], '9');
  });

  test(
    'stale stored bytes are refused before any write: never resent, a NEW envelope for the same event is built after refresh',
    () async {
      await gate.acceptSnapshot(snap('9'));
      final state = f.Memory();
      final api = RefreshOnce();
      var seq = 0;
      V3Upload lane() => V3Upload(
        runId: () async => '11111111-1111-4111-8111-111111111111',
        state: state,
        api: api,
        session: () async => f.issued(),
        sequence: (_) async => ++seq,
        sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
        current: () async => true,
        ownershipRules: () async => null,
      );
      Future<void> send() => lane().run(
        inputs: [f.input('x')],
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: 'a' * 64,
      );
      await expectLater(
        send(),
        throwsA(
          isA<V3Failure>().having(
            (e) => e.code,
            'code',
            'ownership_refresh_required',
          ),
        ),
      );
      final stored = await state.entries('batch:');
      expect(stored, isEmpty); // the refused bytes are no longer resent
      final renewal = await state.entries('renewal:');
      expect(renewal, hasLength(1));
      // next run (retry window elapsed): a fresh envelope, same event, new request/sequence
      await state.remove('retry');
      await send();
      final events = [
        for (final b in api.sent) ...(b['events'] as List).cast<Map>(),
      ];
      expect(
        api.sent,
        hasLength(1),
      ); // the refused attempt was not recorded as sent
      expect((events.single)['source_report_id'], 'x');
      expect(
        api.sent.single['account_control_revision'],
        '0',
      ); // RefreshOnce api has no gate: explicit fresh value
    },
  );

  test(
    'reconcile body carries the revision and it is part of the signed bytes',
    () async {
      final key = CampaignRunKey(
        accountId: '33333333-3333-4333-8333-333333333333',
        datasetKey: 'a' * 64,
        localDatasetId: 'local',
        generation: 1,
      );
      const fix = CampaignManifestFix(
        manifestVersion: 'dddddddd-dddd-4ddd-dddd-dddddddddddd',
        totalPages: 1,
        totalItems: 1,
        manifestSha256: 'ab',
        pageShas: ['cd'],
      );
      Map<String, Object?> body(String acr) => buildReconcileBody(
        sessionScope: {
          'session_id': '11111111-1111-4111-8111-111111111111',
          'key_id': '22222222-2222-4222-8222-222222222222',
          'connection_id': '55555555-5555-4555-8555-555555555555',
          'consent_grant_id': '66666666-6666-4666-8666-666666666666',
          'consent_epoch': 3,
          'writer_epoch': 7,
        },
        key: key,
        runId: 'bbbbbbbb-bbbb-4bbb-bbbb-bbbbbbbbbbbb',
        fix: fix,
        cursor: null,
        sequence: 1,
        requestId: 'cccccccc-cccc-4ccc-cccc-cccccccccccc',
        accountControlRevision: acr,
      );
      expect(body('9')['account_control_revision'], '9');
      final a = jsonEncode(body('9')), b = jsonEncode(body('10'));
      expect(a == b, isFalse); // a different value is a different signed input
    },
  );
}
