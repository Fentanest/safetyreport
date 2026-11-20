// D90 account_control_revision (server contract 7736318e): signed into new
// mutations, taken from the applied own snapshot, exact stale handling.
import 'dart:convert';
import 'dart:async';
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
import 'package:safetyreport/community/v3/persistence.dart';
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
  const owner = '33333333-3333-4333-8333-333333333333';
  late Directory dir;
  late CommunityStore store;
  late OwnershipUploadGate gate;
  setUp(() async {
    sqfliteFfiInit();
    dir = await Directory.systemTemp.createTemp('acr-test-');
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
      'owner_id': owner,
      'login_instance': 'login-b',
    });
    gate = (await OwnershipUploadGate.forStore(
      store,
      readIdentity: () async => const auth.AuthSessionIdentity(
        owner: owner,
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

  test(
    'an explicitly applied complete snapshot of 0 is the only normal 0',
    () async {
      expect(await gate.signingRevision(), isNull);
      await gate.acceptSnapshot(snap('0'));
      expect(await gate.signingRevision(), '0');
    },
  );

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
    'a local code without HTTP evidence cannot renew a stale request',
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
      Future<V3UploadResult> send() => lane().run(
        inputs: [f.input('x')],
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: 'a' * 64,
      );
      expect((await send())['ownership_unconfirmed'], 1);
      final stored = await state.entries('batch:');
      expect(stored, hasLength(1));
      expect(await state.entries('renewal:'), isEmpty);
      expect((await send())['acked'], 0);
      expect(await state.entries('batch:'), stored);
      expect(api.sent, isEmpty);
    },
  );

  for (final previouslySubmitted in [false, true]) {
    test(
      'D90 real HTTP binds refresh to a first attempt (earlier outcome unknown=$previouslySubmitted)',
      () async {
        expect(await gate.acceptSnapshot(snap('9')), isTrue);
        final peer = f.Api()..receiptState = 'published';
        final state = SqlV3State(store.db, 'acr-bound-http');
        await state.initialize();
        var seq = 0, stage = 0;
        final raw = <Map<String, Object?>>[];
        final api = V3Http(
          origin: 'https://own.invalid',
          publicKey: 'public',
          ownershipGate: gate,
          token: ({rejected}) async => 'synthetic',
          current: () async => true,
          client: MockClient((req) async {
            final route = req.url.path.split('/functions/v1/').last;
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
            if (route == 'community-account/status') {
              return http.Response(
                jsonEncode({'account_upload': c.allowedCtl('9')}),
                200,
              );
            }
            if (route.endsWith('ownership-status')) {
              return http.Response(
                jsonEncode(c.page(account: c.allowedCtl('9'))),
                200,
              );
            }
            if (route.endsWith('/receipts') && peer.originals.isEmpty) {
              return http.Response(
                jsonEncode({
                  'protocol': 3,
                  'results': [
                    for (final id in body['event_ids'] as List)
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
            if (route == 'community-ingest-v3') {
              raw.add(body);
              if (previouslySubmitted && stage == 0) {
                throw TimeoutException('synthetic response lost');
              }
              if (stage < 2) {
                return http.Response(
                  jsonEncode({
                    'error': {
                      'code': 'ownership_refresh_required',
                      'request_id': body['request_id'],
                      'retryable': false,
                    },
                    'account_upload': c.allowedCtl('12'),
                  }),
                  403,
                );
              }
            }
            return http.Response(
              jsonEncode(
                await peer.post(
                  route,
                  body,
                  compressed: route == 'community-ingest-v3',
                ),
              ),
              200,
            );
          }),
        );
        final now = DateTime.utc(2026, 11, 4);
        Future<V3UploadResult> upload() =>
            V3Upload(
              state: state,
              api: api,
              session: () async => f.issued(),
              sequence: (_) async => ++seq,
              sign: (_) async =>
                  Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
              current: () async => true,
              runId: () async => '11111111-1111-4111-8111-111111111111',
              now: () => now,
            ).run(
              inputs: [f.input('original')],
              version: '2.7.6',
              trigger: 'manual',
              datasetKey: 'a' * 64,
            );
        if (previouslySubmitted) {
          await expectLater(upload(), throwsA(isA<TimeoutException>()));
        }
        stage = 1;
        if (previouslySubmitted) {
          expect((await upload())['ownership_unconfirmed'], 1);
          expect(raw[0], raw[1]);
          expect(await state.entries('renewal:'), isEmpty);
        } else {
          await expectLater(
            upload(),
            throwsA(
              isA<V3Failure>().having(
                (e) => e.code,
                'code',
                'ownership_refresh_required',
              ),
            ),
          );
          expect(
            (await state.entries(
              'renewal:',
            )).values.single['confirmed_refresh'],
            '12',
          );
        }
        expect(await gate.acceptSnapshot(snap('12')), isTrue);
        stage = 2;
        final after = await upload();
        expect(after['acked'], previouslySubmitted ? 0 : 1);
        expect(peer.sent, hasLength(previouslySubmitted ? 0 : 1));
        if (!previouslySubmitted) {
          expect(peer.sent.single['events'], raw.first['events']);
          expect(
            peer.sent.single['request_id'],
            isNot(raw.first['request_id']),
          );
          expect(peer.sent.single['account_control_revision'], '12');
        } else {
          expect((await state.entries('batch:')).values.single, raw.first);
        }
      },
    );
  }
}
