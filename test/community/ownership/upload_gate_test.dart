import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/authorized_sql.dart' as auth;
import 'package:safetyreport/community/ownership/common_status.dart';
import 'package:safetyreport/community/ownership/upload_gate.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/upload_pause.dart';
import 'support_summary_test.dart' show blocked, inquiry;

Map<String, Object?> allowed(String rev) => {
  'state': 'allowed',
  'reason': null,
  'inquiry_id': null,
  'revision': rev,
  'blocked_at': null,
};
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  late auth.AuthSessionIdentity? identity;
  late OwnershipUploadGate gate;
  // D95: a body is sent only against an applied complete snapshot whose control
  // equals the body's account_control_revision (fixture seeding, no assertion).
  Future<void> applied(String rev) async => gate.acceptSnapshot(
    OwnershipSnapshot('1', allowed(rev), const [], const []),
  );
  Future<OwnershipUploadGate> capture() async =>
      (await OwnershipUploadGate.forStore(
        store,
        readIdentity: () async => identity,
      ))!;
  Future<void> changeAuth(
    String owner,
    String login, {
    int generation = 2,
  }) async {
    identity = auth.AuthSessionIdentity(owner: owner, loginInstance: login);
    await store.db.update('auth_authority', {
      'owner_id': owner,
      'login_instance': login,
      'auth_generation': generation,
    }, where: 'id=1');
  }

  setUp(() async {
    sqfliteFfiInit();
    dir = await Directory.systemTemp.createTemp('ownership-gate-test-');
    store = await CommunityStore.open(
      scopeRoot: '${'${dir.path}/community.db'}.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    await store.setMeta('db_incarnation', 'db-fixture');
    await store.db.execute(AuthCommitFence.schema);
    identity = const auth.AuthSessionIdentity(
      owner: 'owner-b',
      loginInstance: 'login-b',
    );
    await store.db.insert('auth_authority', {
      'id': 1,
      'format_version': 1,
      'db_incarnation': 'db-fixture',
      'auth_generation': 1,
      'phase': 'stable',
      'owner_id': 'owner-b',
      'login_instance': 'login-b',
    });
    gate = await capture();
  });
  tearDown(() async {
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });
  test(
    'uninitialised foreground auth is unavailable without writes or cache clearing',
    () async {
      await gate.accept({
        'account_upload': blocked(),
      }, OwnershipControlSource.status);
      final changes = await store.db.rawQuery('SELECT total_changes() n');
      expect(
        await OwnershipUploadGate.forStore(
          store,
          readIdentity: () async => throw StateError('not installed'),
        ),
        isNull,
      );
      expect(await store.db.rawQuery('SELECT total_changes() n'), changes);
      expect((await gate.read())!.blocked, isTrue);
    },
  );
  test(
    'receipt-only resume spends no fresh batch status; each actual new batch still checks live status',
    () async {
      await gate.accept({
        'account_upload': allowed('6'),
      }, OwnershipControlSource.status);
      await applied('6');
      final routes = <String>[];
      final api = V3Http(
        origin: 'https://fixture.test',
        publicKey: 'public',
        ownershipGate: gate,
        token: ({rejected}) async => 'synthetic',
        current: () async => true,
        client: MockClient((r) async {
          routes.add(r.url.path.split('/').last);
          return http.Response(
            jsonEncode(
              r.url.path.endsWith('/status')
                  ? {'account_upload': allowed('6')}
                  : {'protocol': 3},
            ),
            200,
          );
        }),
      );
      await api.checkOwnership({}, refresh: false);
      expect(routes, isEmpty);
      await api.post('community-ingest-v3', {'account_control_revision': '6'});
      await api.post('community-ingest-v3', {'account_control_revision': '6'});
      expect(routes, [
        'status',
        'community-ingest-v3',
        'status',
        'community-ingest-v3',
      ]);
    },
  );
  test(
    'higher allowed revision leaves exact SQL pending/ACK/receipt evidence, cursor and pause untouched',
    () async {
      final state = SqlV3State(store.db, 'ownership-common-fixture');
      await state.initialize();
      final body = <String, Object?>{
        'request_id': 'original-pending-request',
        'events': [
          {
            'event_id': 'original-event',
            'source_report_id': 'synthetic-report',
          },
        ],
        'signature': 'original-signature',
      };
      await state.write('batch:original-event', body);
      await state.write('head:synthetic-report', {
        'event_id': 'original-event',
        'revision': 4,
      });
      await state.write('ack:previous-event', {
        'request_id': 'previous-request',
        'results': [],
      });
      await state.write('receipt:previous-event', {
        'state': 'parse_pending',
        'receipt_id': 'previous-receipt',
      });
      await store.setMeta('sync-cursor-fixture', 'original-cursor');
      await store.setMeta(UploadPause.metaKey, jsonEncode({'paused': true}));
      await gate.accept({
        'account_upload': blocked(),
      }, OwnershipControlSource.status);
      final evidence = await store.db.rawQuery(
        'SELECT scope,key,value FROM v3_client_state ORDER BY scope,key',
      );
      // New login and dataset selection do not evade the account-wide hold.
      for (var i = 2; i <= 4; i++) {
        await changeAuth('owner-b', 'login-$i', generation: i);
        await store.rotateDataset('repeated-attempt-$i');
        gate = await capture();
        expect((await gate.read())!.blocked, isTrue);
        await expectLater(
          gate.requireAllowed(),
          throwsA(isA<OwnershipUploadHold>()),
        );
        expect(
          await store.db.rawQuery(
            'SELECT scope,key,value FROM v3_client_state ORDER BY scope,key',
          ),
          evidence,
        );
      }
      expect(
        await gate.accept({
          'account_upload': allowed('8'),
        }, OwnershipControlSource.status),
        isTrue,
      );
      expect((await gate.read())!.blocked, isFalse);
      expect(
        await store.db.rawQuery(
          'SELECT scope,key,value FROM v3_client_state ORDER BY scope,key',
        ),
        evidence,
      );
      expect(await state.read('batch:original-event'), body);
      expect(await store.meta('sync-cursor-fixture'), 'original-cursor');
      expect(
        jsonDecode((await store.meta(UploadPause.metaKey))!)['paused'],
        isTrue,
      );
      // A late replay of the earlier blocked status cannot undo the higher result.
      expect(
        await gate.accept({
          'account_upload': blocked(),
        }, OwnershipControlSource.status),
        isFalse,
      );
      expect((await gate.read())!.revision, BigInt.from(8));
    },
  );
  for (final source in OwnershipControlSource.values) {
    test(
      '$source block persists and only higher authenticated status unlocks',
      () async {
        expect(
          await gate.accept({'account_upload': blocked()}, source),
          isTrue,
        );
        expect((await gate.read())!.inquiryId, inquiry);
        await expectLater(
          gate.requireAllowed(),
          throwsA(isA<OwnershipUploadHold>()),
        );
        expect(await gate.accept({}, OwnershipControlSource.status), isFalse);
        expect(
          await gate.accept({
            'account_upload': allowed('8'),
          }, OwnershipControlSource.receipts),
          isFalse,
        );
        expect(
          await gate.accept({
            'account_upload': allowed('7'),
          }, OwnershipControlSource.status),
          isFalse,
        );
        expect(
          await gate.accept({
            'account_upload': {...blocked(), 'revision': '6'},
          }, source),
          isFalse,
        );
        expect((await gate.read())!.blocked, isTrue);
        expect(
          await gate.accept({
            'account_upload': allowed('8'),
          }, OwnershipControlSource.status),
          isTrue,
        );
        expect((await gate.read())!.blocked, isFalse);
        await gate.requireAllowed();
      },
    );
  }
  test(
    'reopen, same-owner new login and namespace rotation retain/isolate state',
    () async {
      await gate.accept({
        'account_upload': blocked(),
      }, OwnershipControlSource.status);
      final path = store.path;
      await CommunityStore.closeForTest(path);
      store = await CommunityStore.open(
        scopeRoot: '$path.scope',
        path: path,
        factory: databaseFactoryFfi,
      );
      gate = await capture();
      expect((await gate.read())!.blocked, isTrue);
      await changeAuth('owner-b', 'login-new');
      expect(
        await gate.accept({
          'account_upload': allowed('99'),
        }, OwnershipControlSource.status),
        isFalse,
      );
      gate = await capture();
      expect((await gate.read())!.blocked, isTrue);
      // Dataset/connection rotation does not erase an account-wide restriction.
      await store.rotateDataset('fixture');
      gate = await capture();
      expect((await gate.read())!.blocked, isTrue);
      await changeAuth('owner-a', 'login-a', generation: 3);
      gate = await capture();
      expect(await gate.read(), isNull);
    },
  );
  test(
    'late B control cannot block/unblock A or cross database incarnation',
    () async {
      final b = gate;
      await changeAuth('owner-a', 'login-a');
      final a = await capture();
      expect(
        await b.accept({
          'account_upload': blocked(),
        }, OwnershipControlSource.receipts),
        isFalse,
      );
      expect(await a.read(), isNull);
      await store.setMeta('db_incarnation', 'new-database');
      expect(
        await a.accept({
          'account_upload': blocked(),
        }, OwnershipControlSource.status),
        isFalse,
      );
    },
  );
  test(
    'UploadPause resume never unlocks server block and automatic probes bounded',
    () async {
      await gate.accept({
        'account_upload': blocked(),
      }, OwnershipControlSource.status);
      UploadPause.scheduleForTest = (_) async {};
      try {
        await UploadPause.clear(store);
      } finally {
        UploadPause.scheduleForTest = null;
      }
      expect((await gate.read())!.blocked, isTrue);
      final now = DateTime.utc(2026, 11, 3);
      expect(await gate.beginStatusProbe(now: now), isTrue);
      expect(
        await gate.beginStatusProbe(now: now.add(const Duration(seconds: 59))),
        isFalse,
      );
      expect(
        await gate.beginStatusProbe(now: now.add(const Duration(seconds: 60))),
        isTrue,
      );
    },
  );
  for (final raw in [
    'html',
    '{}',
    '{"error":{"code":"new_unknown_403","retryable":false}}',
  ]) {
    test('unknown 403 retains a queue hold ($raw)', () async {
      final api = V3Http(
        origin: 'https://fixture.test',
        publicKey: 'public',
        client: MockClient((_) async => http.Response(raw, 403)),
        token: ({rejected}) async => 'synthetic-token',
        current: () async => true,
      );
      await expectLater(
        api.post('community-ingest-v3', {}),
        throwsA(isA<V3Failure>().having((e) => e.queueHold, 'hold', true)),
      );
    });
  }
  for (final mode in ['bound', 'wrong_request', 'unknown_version']) {
    test(
      'legacy ownership rejection does not prove no storage even with matching trace $mode',
      () async {
        await applied('6');
        final api = V3Http(
          origin: 'https://fixture.test',
          publicKey: 'public',
          ownershipGate: gate,
          token: ({rejected}) async => 'synthetic-token',
          current: () async => true,
          client: MockClient((r) async {
            if (r.url.path.endsWith('/status')) {
              return http.Response(
                jsonEncode({'account_upload': allowed('6')}),
                200,
              );
            }
            return http.Response(
              jsonEncode({
                'error': {
                  'code': 'ownership_blocked',
                  'request_id': mode == 'wrong_request'
                      ? 'different'
                      : '11111111-1111-4111-8111-111111111111',
                  'retryable': false,
                },
                'account_upload': blocked(),
                if (mode == 'unknown_version') 'ownership_block_version': 2,
              }),
              403,
            );
          }),
        );
        await expectLater(
          api.post('community-ingest-v3', {
            'purpose': 'upload',
            'request_id': '11111111-1111-4111-8111-111111111111',
            'account_control_revision': '6',
          }),
          throwsA(
            isA<V3Failure>()
                .having((e) => e.queueHold, 'hold', true)
                .having(
                  (e) => e.definitiveOwnershipRejection,
                  'definitive',
                  false,
                ),
          ),
        );
      },
    );
  }
  test(
    'in-flight ACK settles after block, then new HTTP mutations stop',
    () async {
      await applied('6');
      final entered = Completer<void>(), release = Completer<void>();
      var uploads = 0;
      final ack = {'protocol': 3, 'request_id': 'immutable-ack', 'results': []};
      final api = V3Http(
        origin: 'https://fixture.test',
        publicKey: 'public',
        ownershipGate: gate,
        token: ({rejected}) async => 'synthetic-token',
        current: () async => true,
        client: MockClient((request) async {
          if (request.url.path.endsWith('/status')) {
            return http.Response(
              jsonEncode({'account_upload': allowed('6')}),
              200,
            );
          }
          uploads++;
          entered.complete();
          await release.future;
          return http.Response(jsonEncode(ack), 200);
        }),
      );
      var settled = false;
      final active = api
          .post('community-ingest-v3', {'account_control_revision': '6'})
          .then((v) {
            settled = true;
            return v;
          });
      await entered.future;
      await gate.accept({
        'account_upload': blocked(),
      }, OwnershipControlSource.status);
      expect(
        settled,
        isFalse,
        reason: 'block does not End/abandon an actual HTTP Future',
      );
      release.complete();
      expect(
        await active,
        ack,
        reason: 'frozen successful ACK stays byte-equivalent data',
      );
      await expectLater(
        api.post('community-ingest-v3', {}),
        throwsA(isA<V3Failure>().having((e) => e.queueHold, 'hold', true)),
      );
      expect(uploads, 1);
    },
  );
}
