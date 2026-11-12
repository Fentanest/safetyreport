import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/diagnostics/diagnostics_delivery.dart';
import 'package:safetyreport/services/native_work_scheduler.dart';

const owner = '11111111-1111-4111-8111-111111111111';
const install = '22222222-2222-4222-8222-222222222222';
Map<String, dynamic> body(http.Request r) =>
    (jsonDecode(utf8.decode(gzip.decode(r.bodyBytes))) as Map)
        .cast<String, dynamic>();

class Queue extends DiagnosticsQueue {
  final entries = <Map<String, dynamic>>[];
  Map<String, dynamic>? pendingProbe;
  final rejected = <String>[];
  bool held = false;
  int acknowledgements = 0;
  @override
  Future<bool> claim(String o, String l) async {
    held = true;
    return true;
  }

  @override
  Future<void> release(String o, String l) async {
    held = false;
  }

  @override
  Future<bool> owns(String o, String l) async => held;
  @override
  Future<Map<String, dynamic>?> next(String o) async => entries.firstOrNull;
  @override
  Future<void> ack(String o, Map<String, dynamic> a) async {
    if (a['batch_id'] != entries.first['batch_id']) {
      throw StateError('mismatch');
    }
    entries.removeAt(0);
    acknowledgements++;
  }

  @override
  Future<Map<String, dynamic>?> probe(String o) async => pendingProbe;
  @override
  Future<String> resolve(String o, String e, Map<String, dynamic> s) async {
    pendingProbe = null;
    return s['stream_exists'] == true ? 'resolved' : 'stream_conflict';
  }

  @override
  Future<void> requestProbe(String o) async {}
  @override
  Future<void> reject(String o, String c, int? i) async {
    rejected.add(c);
    entries.removeAt(0);
  }
}

Map<String, dynamic> batch() => {
  'contract_version': 1,
  'kind': 'work_log',
  'owner_user_id': owner,
  'install_id': install,
  'stream_epoch': '33333333-3333-4333-8333-333333333333',
  'batch_id': '44444444-4444-4444-8444-444444444444',
  'expected_ack_seq': 0,
  'rows': [],
  'gaps': [
    {'from_seq': 1, 'to_seq': 2, 'reason': 'retention'},
  ],
};
http.Response success(Map<String, dynamic> b) => http.Response(
  jsonEncode(
    b['kind'] == 'health'
        ? {
            'contract_version': 1,
            'kind': 'health',
            'report_id': b['report_id'],
            'received_at': '2026-10-27T00:00:00Z',
          }
        : {
            'contract_version': 1,
            'kind': 'work_log',
            'batch_id': b['batch_id'],
            'ack_seq': 2,
            'received_count': 0,
            'lost_count': 2,
            'server_time': '2026-10-27T00:00:00Z',
          },
  ),
  200,
);
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));
  tearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(NativeWorkScheduler.channel, null),
  );
  DiagnosticsDelivery delivery(
    Queue queue,
    http.Client client, {
    Future<DiagnosticsSession?> Function({String? rejected})? session,
  }) => DiagnosticsDelivery(
    base: Uri.parse('https://synthetic.invalid'),
    session:
        session ??
        ({String? rejected}) async => (owner: owner, token: 'synthetic-token'),
    queue: queue,
    client: client,
    device: () async => {
      'install_id': install,
      'app_version': '2.7.0',
      'manufacturer': 'Synthetic',
      'model': 'Fixture',
      'android_version': '16',
      'sdk': 36,
      'security_patch': '2026-10-01',
    },
    now: () => DateTime.utc(2026, 10, 27),
  );
  test('twenty early deliveries reserve the remaining interval and preserve payloads', () async {
    final queue = Queue();
    final start = DateTime.utc(2026, 11, 12);
    var clock = start;
    var posts = 0;
    final delays = <int>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(NativeWorkScheduler.channel, (call) async {
          expect(call.method, 'scheduleWork');
          expect(call.arguments['unique'], 'community-diagnostics-retry-v2');
          expect(call.arguments['policy'], 'keep');
          delays.add(call.arguments['delay_ms'] as int);
          return {'registered': true};
        });
    DiagnosticsDelivery sender() => DiagnosticsDelivery(
      base: Uri.parse('https://synthetic.invalid'),
      session: ({rejected}) async => (owner: owner, token: 'synthetic'),
      queue: queue,
      client: MockClient((r) async {
        posts++;
        return success(body(r));
      }),
      device: () async => {'install_id': install, 'app_version': 'fixture'},
      now: () => clock,
    );
    expect(await sender().flushAndScheduleRetry(), 'executed');
    final pending = batch();
    queue.entries.add(pending);
    final prefs = await SharedPreferences.getInstance();
    const health = '{"fixture":"unacknowledged"}';
    await prefs.setString('diagnostics_health_pending:$owner', health);
    for (var i = 1; i <= 20; i++) {
      clock = start.add(Duration(seconds: i * 30));
      expect(await sender().flushAndScheduleRetry(), 'deferred');
      final remaining = start
          .add(const Duration(minutes: 15))
          .difference(clock);
      expect(delays.last, remaining.inMilliseconds);
      expect(queue.entries.single, same(pending));
      expect(prefs.getString('diagnostics_health_pending:$owner'), health);
    }
    expect(posts, 1);
    expect(delays, hasLength(20));
    expect(queue.acknowledgements, 0);
    expect(queue.held, false);
    // Restore the synthetic health fixture before verifying normal delivery.
    await prefs.remove('diagnostics_health_pending:$owner');
    clock = start.add(const Duration(minutes: 15));
    expect(await sender().flushAndScheduleRetry(), 'executed');
    expect(posts, 3);
    expect(queue.entries, isEmpty);
    expect(queue.acknowledgements, 1);
  });
  test(
    'new delivery instance defers for 15 minutes without dropping queued rows',
    () async {
      final queue = Queue();
      var clock = DateTime.utc(2026, 10, 27);
      var posts = 0;
      DiagnosticsDelivery sender() => DiagnosticsDelivery(
        base: Uri.parse('https://synthetic.invalid'),
        session: ({rejected}) async => (owner: owner, token: 'synthetic'),
        queue: queue,
        client: MockClient((r) async {
          posts++;
          return success(body(r));
        }),
        device: () async => {'install_id': install, 'app_version': '2.7.1'},
        now: () => clock,
      );
      await sender().flush();
      expect(posts, 1);
      queue.entries.add(batch());
      for (var i = 0; i < 30; i++) {
        clock = clock.add(const Duration(seconds: 29));
        expect(await sender().flush(), 'deferred');
      }
      expect(posts, 1);
      expect(queue.entries, hasLength(1));
      expect(queue.acknowledgements, 0);
      clock = clock.add(const Duration(seconds: 30));
      await sender().flush();
      expect(posts, 3);
      expect(queue.entries, isEmpty);
      expect(queue.acknowledgements, 1);
    },
  );
  test('health goes before logs without requiring upload context and unknown count stays null', () async {
    final queue = Queue()..entries.add(batch());
    final kinds = <Object?>[];
    final result = await delivery(
      queue,
      MockClient((r) async {
        final b = body(r);
        kinds.add(b['kind']);
        if (b['kind'] == 'health') expect(b['work_available_count'], isNull);
        return success(b);
      }),
    ).flush();
    expect(kinds, ['health', 'work_log']);
    expect(result, 'executed');
    expect(queue.acknowledgements, 1);
    expect(queue.held, false);
  });

  test(
    'health carries the v3 session attempt id when the lane published one',
    () async {
      await (await SharedPreferences.getInstance()).setString(
        'v3_corr:$owner',
        jsonEncode({
          'run_id': '55555555-5555-4555-8555-555555555555',
          'session_id': '66666666-6666-4666-8666-666666666666',
          'attempt_id': '77777777-7777-4777-8777-777777777777',
        }),
      );
      final queue = Queue()..entries.add(batch());
      final kinds = <Object?>[];
      String? attempt;
      final result = await delivery(
        queue,
        MockClient((r) async {
          final b = body(r);
          kinds.add(b['kind']);
          if (b['kind'] == 'health') {
            attempt = b['attempt_id'] as String?;
          }
          return success(b);
        }),
      ).flush();
      expect(kinds, ['health', 'work_log']);
      expect(result, 'executed');
      expect(attempt, '77777777-7777-4777-8777-777777777777');
    },
  );
  test('401 refresh retries the same request with same owner', () async {
    final queue = Queue();
    final ids = <Object?>[];
    String? rejectedToken;
    var unauthorized = true;
    await delivery(
      queue,
      MockClient((r) async {
        final b = body(r);
        ids.add(b['report_id']);
        if (unauthorized) {
          unauthorized = false;
          return http.Response('{}', 401);
        }
        expect(r.headers['authorization'], 'Bearer renewed');
        return success(b);
      }),
      session: ({String? rejected}) async {
        if (rejected != null) rejectedToken = rejected;
        return (owner: owner, token: rejected == null ? 'old' : 'renewed');
      },
    ).flush();
    expect(rejectedToken, 'old');
    expect(ids[0], ids[1]);
  });
  test('owner changes before send prevent any HTTP request', () async {
    var calls = 0, httpCalls = 0;
    final result = await delivery(
      Queue(),
      MockClient((_) async {
        httpCalls++;
        return http.Response('{}', 200);
      }),
      session: ({String? rejected}) async => (
        owner: ++calls == 1 ? owner : '99999999-9999-4999-8999-999999999999',
        token: 'synthetic',
      ),
    ).flush();
    expect(result, 'waiting_auth');
    expect(httpCalls, 0);
  });
  test(
    'expired pending payload probes stream status before sending retention gap',
    () async {
      final queue = Queue()
        ..entries.add(batch())
        ..pendingProbe = {
          'install_id': install,
          'stream_epoch': batch()['stream_epoch'],
          'batch_id': batch()['batch_id'],
          'max_seq': 2,
        };
      final paths = <String>[];
      await delivery(
        queue,
        MockClient((r) async {
          paths.add(r.url.path);
          final b = body(r);
          if (b['kind'] == 'stream_status') {
            return http.Response(
              jsonEncode({
                'contract_version': 1,
                'kind': 'stream_status',
                'stream_exists': true,
                'ack_seq': 0,
                'recent_batches': [],
                'requested_batch_receipt': null,
                'has_more': false,
                'server_time': '2026-10-27T00:00:00Z',
              }),
              200,
            );
          }
          return success(b);
        }),
      ).flush();
      expect(paths[1], endsWith('/stream-status'));
      expect(paths[2], endsWith('/community-diagnostics'));
      expect(queue.acknowledgements, 1);
    },
  );
  test(
    'failed health ACK stays pending but does not starve log delivery',
    () async {
      final queue = Queue()..entries.add(batch());
      final result = await delivery(
        queue,
        MockClient((r) async {
          final b = body(r);
          return b['kind'] == 'health' ? http.Response('{}', 200) : success(b);
        }),
      ).flush();
      expect(result, 'deferred');
      expect(queue.acknowledgements, 1);
      expect(
        (await SharedPreferences.getInstance()).getString(
          'diagnostics_health_pending:$owner',
        ),
        isNotNull,
      );
    },
  );
}
