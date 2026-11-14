// Explicit integration invocation, after the Kotlin owner builds the host:
// SR_CONTROL_V2_HOST=/absolute/launcher flutter test <this file>
// No skip/fake fallback. JVM Kotlin + SQLite, not an Android device/JNI run.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/control_evaluation.dart';

import '../../support/control_v2_native_process.dart';

const _consumer = '30000000-0000-4000-8000-000000000001';
const _database = '30000000-0000-4000-8000-000000000002';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ControlV2NativeProcess host;
  late ControlV2Transport transport;

  setUp(() async {
    final executable = Platform.environment['SR_CONTROL_V2_HOST'];
    if (executable == null || !File(executable).existsSync()) {
      throw StateError(
        'SR_CONTROL_V2_HOST must name the actual Kotlin v2 launcher',
      );
    }
    host = await ControlV2NativeProcess.start(executable);
    transport = ControlV2Transport(host.invoke, newNonce: controlV2NewNonce);
  });
  tearDown(() async => host.close());

  ControlRequestIntent request(
    String method,
    Map<String, Object?> payload, {
    ControlV2Reducer? consume,
  }) => transport.intent(
    method: method,
    payload: payload,
    consumerOwner: _consumer,
    consume: consume ?? (_, _) => ControlConsumption.metadataRegistered,
  );

  Database stored() {
    final files = host.directory
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.db'))
        .toList();
    if (files.length != 1) throw StateError('native_test_database_not_unique');
    return sqlite3.open(files.single.path, mode: OpenMode.readOnly);
  }

  int count(String table) {
    final db = stored();
    try {
      return db.select('SELECT count(*) AS n FROM $table').single['n'] as int;
    } finally {
      db.close();
    }
  }

  Future<String> bootstrap() async {
    String? capability;
    final begin = request(
      'beginBootstrap',
      {},
      consume: (_, result) {
        expect(result.grant, isTrue);
        capability = result.data['capability'] as String;
        return ControlConsumption.bootstrapOwned;
      },
    );
    await transport.execute(begin);
    return capability!;
  }

  Future<void> bind() async {
    final capability = await bootstrap();
    await transport.execute(
      request(
        'bootstrapDbVerified',
        {'capability': capability, 'dbUuid': _database},
        consume: (_, result) {
          expect(result.code, 'Ready');
          return ControlConsumption.cleanupConfirmed;
        },
      ),
    );
  }

  test(
    'Dart MethodChannel invokes real Kotlin v2 state and SQLite receipts',
    () async {
      const channel = MethodChannel(campaignControlV2ChannelName);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      // Only the OS bridge is replaced. No mock ledger or expected reply is used.
      messenger.setMockMethodCallHandler(
        channel,
        (call) => host.invoke(
          call.method,
          Map<String, Object?>.from(call.arguments as Map),
        ),
      );
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      transport = ControlV2Transport(
        controlV2MethodChannelInvoker(channel),
        newNonce: controlV2NewNonce,
      );
      await bind();
      final before = (await transport.status())['evaluationReqSeq'] as int;
      await transport.execute(
        request(
          'requestEvaluation',
          {'dbUuid': _database},
          consume: (_, result) {
            expect(count('operation_receipt'), 1);
            expect(result.data['evaluationReqSeq'], before + 1);
            return ControlConsumption.metadataRegistered;
          },
        ),
      );
      expect((await transport.status())['evaluationReqSeq'], before + 1);
      expect(count('operation_receipt'), 0);
      expect(count('request_head'), 0);
      expect(count('evaluation_event'), 0);
    },
  );

  for (final method in ['stageRequest', 'executeRequest', 'ackRequest']) {
    test(
      'actual Kotlin $method delivery loss keeps original request and applies once',
      () async {
        await bind();
        final before = (await transport.status())['evaluationReqSeq'] as int;
        final intent = request('requestEvaluation', {'dbUuid': _database});
        host.dropReply = method;
        await expectLater(transport.execute(intent), throwsStateError);
        final id = intent.requestId;
        await transport.execute(intent);
        if (id != null) expect(intent.requestId, id);
        expect((await transport.status())['evaluationReqSeq'], before + 1);
        expect(count('operation_receipt'), 0);
        expect(count('request_head'), 0);
        expect(transport.pendingCount, 0);
      },
    );
  }

  test(
    'actual native settle completes while work ACK confirmation is missing',
    () async {
      String? capability;
      final begin = request(
        'beginBootstrap',
        {},
        consume: (_, result) {
          capability = result.data['capability'] as String;
          return ControlConsumption.bootstrapOwned;
        },
      );
      host.dropReply = 'ackRequest';
      await expectLater(transport.execute(begin), throwsStateError);
      expect(transport.pendingCount, 1);
      final end = request(
        'bootstrapActualEnd',
        {'capability': capability},
        consume: (_, result) {
          expect(result.code, 'Ended');
          return ControlConsumption.cleanupConfirmed;
        },
      );
      await transport.execute(end);
      expect(end.sequence, 1);
      await transport.execute(begin);
      expect(begin.retired, isTrue);
      expect(count('operation_receipt'), 0);
      expect(transport.pendingCount, 0);
    },
  );

  test(
    'actual stored lane cursors advance while completed receipts stay bounded',
    () async {
      await bind();
      final before = (await transport.status())['evaluationReqSeq'] as int;
      for (var i = 0; i < 100; i++) {
        await transport.execute(
          request('requestEvaluation', {'dbUuid': _database}),
        );
      }
      expect((await transport.status())['evaluationReqSeq'], before + 100);
      expect(count('operation_receipt'), 0);
      expect(count('request_head'), 0);
      expect(count('request_stream'), 1);
      final db = stored();
      try {
        final row =
            jsonDecode(
                  db.select('SELECT body FROM request_stream').single['body']
                      as String,
                )
                as Map;
        expect(row['work'], 101);
        expect(row['settle'], 1);
      } finally {
        db.close();
      }
      // 100-request vertical smoke test, not the required full 20k/100k gate.
    },
  );

  test(
    'native producer seq1 then Dart ordinal1 receives actual lane seq2',
    () async {
      final begin = await host.command({
        'op': 'native_request',
        'args': {
          'businessMethod': 'beginBootstrap',
          'payload': <String, Object?>{},
        },
      });
      final capability =
          ((begin['reply'] as Map)['result'] as Map)['capability'];
      await host.command({
        'op': 'native_request',
        'args': {
          'businessMethod': 'bootstrapDbVerified',
          'payload': {'capability': capability, 'dbUuid': _database},
        },
      });
      final state = await transport.status();
      expect((state['nextIntentOrdinal'] as Map)['work'], 1);
      final evaluation = request('requestEvaluation', {'dbUuid': _database});
      await transport.execute(evaluation);
      expect(evaluation.sequence, 2);
      expect(count('operation_receipt'), 0);
    },
  );

  test(
    'actual snapshot-stage race keeps native unassigned ticket and re-observes',
    () async {
      await bind();
      final before = (await transport.status())['evaluationReqSeq'] as int;
      var race = true;
      final nonces = <String>[];
      transport = ControlV2Transport((method, args) async {
        if (method == 'stageRequest') {
          nonces.add((args['ticket'] as Map)['intentNonce'] as String);
          if (race) {
            race = false;
            await host.command({
              'op': 'native_request',
              'args': {
                'businessMethod': 'requestEvaluation',
                'payload': {'dbUuid': _database},
              },
            });
          }
        }
        return host.invoke(method, args);
      }, newNonce: controlV2NewNonce);
      final evaluation = request('requestEvaluation', {'dbUuid': _database});
      await expectLater(
        transport.execute(evaluation),
        throwsA(isA<ControlV2Wait>()),
      );
      expect(evaluation.sequence, isNull);
      await transport.execute(evaluation);
      expect(nonces, [evaluation.nonce, evaluation.nonce]);
      expect(evaluation.sequence, 3);
      expect((await transport.status())['evaluationReqSeq'], before + 2);
      expect(count('operation_receipt'), 0);
    },
  );

  test(
    'actual receipt GC replay and cross-lane ticket cannot execute or consume',
    () async {
      await bind();
      Map<String, Object?>? handle;
      transport = ControlV2Transport((method, args) {
        if (method == 'executeRequest') {
          handle = args['handle'] as Map<String, Object?>;
        }
        return host.invoke(method, args);
      }, newNonce: controlV2NewNonce);
      await transport.execute(
        request('requestEvaluation', {'dbUuid': _database}),
      );
      final before = (await transport.status())['evaluationReqSeq'];
      final retired = await host.command({
        'method': 'executeRequest',
        'args': {'handle': handle},
      });
      expect(retired['disposition'], 'RetiredMine');
      expect(retired['grant'], isFalse);
      final foreign = {
        ...handle!,
        'lane': 'settle',
        'requestId': 'r2:${handle!['rootId']}:s:${handle!['seq']}',
      };
      final denied = await host.command({
        'method': 'consumeRequest',
        'args': {'handle': foreign, 'consumption': 'observed'},
      });
      expect(denied['code'], 'IntentOwnerMismatch');
      expect((await transport.status())['evaluationReqSeq'], before);
      expect(count('operation_receipt'), 0);
    },
  );

  test(
    'real native wake source resumes its original uncertain evaluation',
    () async {
      await bind();
      final before = (await transport.status())['evaluationReqSeq'] as int;
      final source = ControlEvaluationRequester(transport);
      host.dropReply = 'executeRequest';
      await expectLater(source.request(), throwsStateError);
      await source.request();
      expect((await transport.status())['evaluationReqSeq'], before + 1);
      expect(count('operation_receipt'), 0);
      expect(transport.pendingCount, 0);
    },
  );
}
