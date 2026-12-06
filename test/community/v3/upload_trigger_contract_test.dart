import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'upload_test.dart' as fixture;

class _ContractServer extends fixture.Api {
  _ContractServer(this.allowed);
  final List<String> allowed;

  @override
  Future<Map<String, Object?>> post(
    String route,
    Map<String, Object?> body, {
    bool compressed = false,
  }) async {
    if (route == 'community-ingest-v3' && !allowed.contains(body['trigger'])) {
      throw const V3Failure(
        'schema_invalid',
        retryable: false,
        httpStatus: 422,
      );
    }
    return super.post(route, body, compressed: compressed);
  }
}

void main() {
  final schema =
      jsonDecode(
            File(
              'contracts/community-ingest-v3/envelope.schema.json',
            ).readAsStringSync(),
          )
          as Map;
  final allowed = (schema['properties']['trigger']['enum'] as List)
      .cast<String>();
  Map<String, Object?> envelope(String trigger) => v3Envelope(
    session: fixture.issued(),
    events: const [],
    sequence: 1,
    runId: '00000000-0000-4000-8000-000000000001',
    version: '2.7.6',
    trigger: trigger,
  );

  test('every application upload wake reason produces a contract trigger', () {
    final calls = RegExp(
      r"""\b(?:wakeUploadNow|wakeCollectionUpload|_wakeCollectionUpload|wakeWithParticipation|requestCommunityUpload|runUpload|runCached|wake)\s*\(\s*(?:trigger:\s*)?'([^']+)'""",
    );
    final reasons = {
      for (final file in Directory(
        'lib',
      ).listSync(recursive: true).whereType<File>())
        if (file.path.endsWith('.dart') && !file.path.endsWith('.g.dart'))
          for (final match in calls.allMatches(file.readAsStringSync()))
            match.group(1)!.replaceAll(r'$originalRunId', 'run-123-0'),
    };
    expect(
      reasons,
      containsAll([
        'fine_estimate_resend',
        'supplement_recapture',
        'rebuild:run-123-0',
        'raw_backfill',
      ]),
    );
    for (final reason in {...allowed, ...reasons}) {
      expect(allowed, contains(envelope(reason)['trigger']), reason: reason);
    }
    for (final reason in reasons) {
      expect(
        v3IsKnownWakeReason(reason),
        isTrue,
        reason: 'wake call-site literal $reason must be a known wake reason',
      );
    }
    expect(envelope('fine_estimate_resend')['trigger'], 'recovery');
    expect(envelope('supplement_recapture')['trigger'], 'recovery');
    expect(envelope('rebuild:run-123-0')['trigger'], 'rebuild');
  });

  test(
    'wake reasons held in variables reach the contract through the real entry',
    () async {
      // The literal scan above cannot see wake(trigger) variable forwarding,
      // so a new reason through a variable used to pass the suite and fail at
      // runtime. Every valid reason below travels in a variable through the
      // same v3WireUploadTrigger -> v3Envelope path V3Upload.run uses.
      const runId = 'run-123-0';
      final wakeReasons = <String>[
        ...allowed,
        'fine_estimate_resend',
        'supplement_recapture',
        'rebuild:$runId',
      ];
      for (final reason in wakeReasons) {
        final String trigger = reason;
        expect(v3IsKnownWakeReason(trigger), isTrue, reason: trigger);
        expect(
          allowed,
          contains(envelope(trigger)['trigger']),
          reason: 'variable trigger $trigger',
        );
      }
      V3Upload worker(fixture.Api api, fixture.Memory state) => V3Upload(
        api: api,
        state: state,
        session: () async => fixture.issued(),
        sequence: (_) async => 1,
        sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
        current: () async => true,
        runId: () async => runId,
      );
      for (final entry in {
        'fine_estimate_resend': 'recovery',
        'supplement_recapture': 'recovery',
        'rebuild:$runId': 'rebuild',
        'raw_backfill': 'raw_backfill',
      }.entries) {
        final String trigger = entry.key;
        final api = fixture.Api(), state = fixture.Memory();
        await worker(api, state).run(
          inputs: [fixture.input('variable-trigger')],
          version: '2.7.6',
          trigger: trigger,
          datasetKey: 'a' * 64,
        );
        expect(api.sent, hasLength(1), reason: 'variable trigger $trigger');
        expect(
          api.sent.single['trigger'],
          entry.value,
          reason: 'variable trigger $trigger',
        );
        expect(allowed, contains(api.sent.single['trigger']));
      }
    },
  );

  test('an invalid wake reason in a variable fails before any envelope', () async {
    // Counterpart of the unknown-literal test: the reason arrives in a
    // variable, as real wake(trigger) forwarding does.
    final String trigger = 'unknown_wake';
    expect(v3IsKnownWakeReason(trigger), isFalse);
    expect(
      () => envelope(trigger),
      throwsA(
        isA<FormatException>().having(
          (error) => error.message,
          'message',
          'upload_trigger_invalid',
        ),
      ),
    );
    final api = fixture.Api(), state = fixture.Memory();
    final worker = V3Upload(
      api: api,
      state: state,
      session: () async => fixture.issued(),
      sequence: (_) async => 1,
      sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      current: () async => true,
      runId: () async => 'new-run',
    );
    await expectLater(
      worker.run(
        inputs: [fixture.input('invalid-trigger')],
        version: '2.7.6',
        trigger: trigger,
        datasetKey: 'a' * 64,
      ),
      throwsA(
        isA<FormatException>().having(
          (error) => error.message,
          'message',
          'upload_trigger_invalid',
        ),
      ),
    );
    expect(api.sent, isEmpty, reason: 'rejected before any HTTP');
  });

  test('an unknown wake reason fails before making an envelope', () {
    expect(
      () => envelope('unknown_wake'),
      throwsA(
        isA<FormatException>().having(
          (error) => error.message,
          'message',
          'upload_trigger_invalid',
        ),
      ),
    );
  });

  for (final key in ['batch', 'renewal']) {
    test(
      'a rejected legacy trigger in SQLite $key is re-signed once',
      () async {
        sqfliteFfiInit();
        final dir = await Directory.systemTemp.createTemp(
          'v3-trigger-recovery-',
        );
        final db = await databaseFactoryFfi.openDatabase('${dir.path}/v3.db');
        addTearDown(() async {
          await db.close();
          await dir.delete(recursive: true);
        });
        final state = SqlV3State(db, 'existing-install');
        await state.initialize();
        var seq = 0;
        Uint8List signature() =>
            Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
        V3Upload worker(V3Api api, {required String runId}) => V3Upload(
          api: api,
          state: state,
          session: () async => fixture.issued(),
          sequence: (_) async => ++seq,
          sign: (_) async => signature(),
          current: () async => true,
          runId: () async => runId,
        );
        final seed = fixture.Api()..lose = true;
        await expectLater(
          worker(seed, runId: 'original-run').run(
            inputs: [fixture.input('saved-report')],
            version: '2.7.6',
            trigger: 'manual',
            datasetKey: 'a' * 64,
          ),
          throwsA(isA<TimeoutException>()),
        );
        final old = (await signV3Batch({
          ...seed.sent.single,
          'trigger': 'fine_estimate_resend',
        }, (_) async => signature())).body;
        final event = (old['events'] as List).single as Map;
        final id = event['event_id'] as String;
        final api = _ContractServer(allowed)..receiptState = 'published';
        await expectLater(
          api.post('community-ingest-v3', old),
          throwsA(
            isA<V3Failure>().having((error) => error.httpStatus, 'status', 422),
          ),
        );
        await state.atomic((tx) async {
          if (key == 'batch') {
            await tx.write('batch:$id', old);
          } else {
            await tx.remove('batch:$id');
            await tx.write('renewal:$id', {
              'body': old,
              'code': 'upload_session_expired',
            });
          }
        });

        final retry = worker(api, runId: 'new-run');
        Future<Map<String, int>> resume() => retry.run(
          inputs: const [],
          version: '2.7.6',
          trigger: 'manual',
          datasetKey: 'a' * 64,
        );
        expect((await resume())['acked'], 1);
        final replacement = api.sent.single;
        expect(replacement['trigger'], 'recovery');
        expect(replacement['events'], old['events']);
        expect(replacement['run_id'], old['run_id']);
        expect(replacement['request_id'], isNot(old['request_id']));
        expect(replacement['sequence'], isNot(old['sequence']));
        expect(await state.read('batch:$id'), isNull);
        expect((await state.read('renewal:$id'))?['body'], old);
        expect((await state.read('receipt:$id'))?['state'], 'published');
        await resume();
        expect(api.sent, hasLength(1));
      },
    );
  }
}
