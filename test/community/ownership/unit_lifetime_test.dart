import 'dart:async';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/ownership/common_status.dart';
import 'package:safetyreport/community/ownership/upload_gate.dart';
import 'package:safetyreport/community/v3/client.dart';
import '../../support/authorized_sql_fixture.dart';
import 'support_summary_test.dart' show blocked;
import 'upload_gate_test.dart' show allowed;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AuthorizedSqlFixture f;
  setUp(() async {
    f = AuthorizedSqlFixture();
    await f.open();
  });
  tearDown(() async {
    await f.close();
  });
  test(
    'original product unit writer handles ignored revisions as data, never new authority',
    () async {
      final task = f.prepare<void>('ownership-control', (unit) async {
        final gate = OwnershipUploadGate.forCurrentUnit()!;
        expect(
          await gate.accept({
            'account_upload': blocked(),
          }, OwnershipControlSource.receipts),
          isTrue,
        );
        expect(
          await gate.accept({
            'account_upload': blocked(),
          }, OwnershipControlSource.status),
          isFalse,
        );
        expect(
          await gate.accept({
            'account_upload': allowed('6'),
          }, OwnershipControlSource.status),
          isFalse,
        );
        expect(await gate.beginStatusProbe(now: DateTime.utc(2026)), isTrue);
        expect(
          await gate.beginStatusProbe(
            now: DateTime.utc(2026).add(const Duration(seconds: 59)),
          ),
          isFalse,
        );
        expect((await gate.read())!.blocked, isTrue);
        expect(
          await gate.accept({
            'account_upload': allowed('8'),
          }, OwnershipControlSource.status),
          isTrue,
        );
      });
      await task.prepared;
      task.start();
      await task.actual;
      expect(f.active, isEmpty);
      expect(f.port('ownership-control').open, 0);
      expect(
        f.port('ownership-control').end,
        f.port('ownership-control').enter,
      );
    },
  );
  test(
    'block during actual HTTP keeps original unit alive; native SQL closes are joined',
    () async {
      final entered = Completer<void>(), release = Completer<void>();
      var calls = 0, done = false;
      final root = (await OwnershipUploadGate.forStore(
        f.base.store,
        readIdentity: f.reader.readIdentity,
      ))!;
      // D95 fixture seeding: an applied complete snapshot (control 6).
      await root.acceptSnapshot(
        OwnershipSnapshot('1', allowed('6'), const [], const []),
      );
      final ack = {
        'protocol': 3,
        'request_id': 'immutable-replay',
        'results': [],
      };
      final task = f.prepare<void>('ownership-http', (unit) async {
        final api = V3Http(
          origin: 'https://fixture.test',
          publicKey: 'public',
          token: ({rejected}) async => 'synthetic-token',
          current: () async => true,
          client: MockClient((r) async {
            if (r.url.path.endsWith('/status')) {
              return http.Response(
                jsonEncode({'account_upload': allowed('6')}),
                200,
              );
            }
            calls++;
            entered.complete();
            await release.future;
            return http.Response(jsonEncode(ack), 200);
          }),
        );
        expect(
          await api.post('community-ingest-v3', {'account_control_revision': '6'}),
          ack,
        );
        await expectLater(
          api.post('community-ingest-v3', {}),
          throwsA(isA<V3Failure>().having((e) => e.queueHold, 'hold', true)),
        );
      });
      task.actual.then((_) => done = true);
      await task.prepared;
      task.start();
      await entered.future;
      await root.accept({
        'account_upload': blocked(),
      }, OwnershipControlSource.status);
      expect(done, isFalse);
      expect(f.active, contains('ownership-http'));
      release.complete();
      await task.actual;
      expect(calls, 1);
      expect(f.active, isEmpty);
      expect(f.port('ownership-http').open, 0);
      expect(f.port('ownership-http').end, f.port('ownership-http').enter);
    },
  );
  test(
    'block arriving during actual SQL waits for original commit/Close; next mutation is held',
    () async {
      final entered = Completer<void>(), release = Completer<void>();
      final blockCommitted = Completer<void>();
      final root = (await OwnershipUploadGate.forStore(
        f.base.store,
        readIdentity: f.reader.readIdentity,
      ))!;
      var done = false, blockDone = false;
      final task = f.prepare<void>('ownership-sql', (unit) async {
        await unit.write<void>((tx, wc) async {
          await tx.insert('meta', {
            'key': 'settled-original-ack',
            'value': 'immutable',
          });
          entered.complete();
          await release.future;
        });
        await blockCommitted.future;
        await expectLater(
          OwnershipUploadGate.forCurrentUnit()!.requireAllowed(),
          throwsA(isA<OwnershipUploadHold>()),
        );
      });
      task.actual.then((_) => done = true);
      await task.prepared;
      task.start();
      await entered.future;
      final block = root
          .accept({'account_upload': blocked()}, OwnershipControlSource.status)
          .then((_) {
            blockDone = true;
            blockCommitted.complete();
          });
      await Future<void>.delayed(Duration.zero);
      expect(done, isFalse);
      expect(blockDone, isFalse);
      expect(f.active, contains('ownership-sql'));
      expect(f.port('ownership-sql').open, 1);
      release.complete();
      await block;
      await task.actual;
      expect(await f.base.store.meta('settled-original-ack'), 'immutable');
      expect(f.active, isEmpty);
      expect(f.port('ownership-sql').open, 0);
      expect(f.port('ownership-sql').end, f.port('ownership-sql').enter);
    },
  );
}
