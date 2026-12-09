import 'package:flutter/foundation.dart';
import 'package:safetyreport/services/official_portal_auth_transport.dart';
import 'dart:isolate';
import 'dart:async';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:safetyreport/services/official_ios_transport.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final starts = <Map<dynamic, dynamic>>[];
  final ended = <int>{};
  final cancelStarted = <int>{};
  Completer<void>? startRelease;
  Completer<void>? startSignal;
  var cancelFails = false, eventsCancelFails = false, ackFails = false;
  Future<void> emit(Map<String, Object?> value) =>
      messenger.handlePlatformMessage(
        OfficialIosTransport.events.name,
        const StandardMethodCodec().encodeSuccessEnvelope(value),
        (_) {},
      );
  Future<void> headers(int id, {int status = 200, int length = -1}) => emit({
    'id': id,
    'event': 'headers',
    'status': status,
    'length': length,
    'headers': <String, String>{},
  });
  Future<void> done(int id, [String code = 'ok']) async {
    ended.add(id);
    await emit({'id': id, 'event': 'done', 'code': code});
  }

  setUp(() {
    starts.clear();
    startRelease = null;
    startSignal = null;
    cancelFails = false;
    eventsCancelFails = false;
    ackFails = false;
    ended.clear();
    cancelStarted.clear();
    messenger.setMockMethodCallHandler(
      MethodChannel(OfficialIosTransport.events.name),
      (call) async {
        if (call.method == 'listen') {
          scheduleMicrotask(() => emit({'event': 'ready'}));
        }
        if (call.method == 'cancel' && eventsCancelFails) {
          throw PlatformException(code: 'synthetic_events_cancel_failure');
        }
        return null;
      },
    );
    messenger.setMockMethodCallHandler(OfficialIosTransport.channel, (
      call,
    ) async {
      final a = (call.arguments ?? {}) as Map;
      if (call.method == 'start') {
        starts.add(a);
        final signal = startSignal;
        if (signal != null && !signal.isCompleted) signal.complete();
        await startRelease?.future;
      }
      if (call.method == 'ack' && ackFails) {
        throw PlatformException(code: 'locked');
      }
      if (call.method == 'cancel' && cancelFails) {
        throw PlatformException(code: 'locked');
      }
      if (call.method == 'cancel') {
        final id = a['id'] as int;
        cancelStarted.add(id);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await done(id, a['reason'] == 'timeout' ? 'timeout' : 'cancelled');
      }
      return null;
    });
  });
  tearDown(() async {
    await OfficialIosTransport.resetForTest();
    messenger.setMockMethodCallHandler(OfficialIosTransport.channel, null);
    messenger.setMockMethodCallHandler(
      MethodChannel(OfficialIosTransport.events.name),
      null,
    );
  });
  Future<void> waitStarts(int n) async {
    while (starts.length < n) {
      final signal = startSignal = Completer<void>();
      await signal.future;
    }
  }

  http.Request request() =>
      http.Request('GET', Uri.parse('https://fixture.invalid/image'));

  test(
    'concurrent task IDs preserve headers/data/done and isolate streams',
    () async {
      final client = OfficialIosClient();
      final a = client.send(request()), b = client.send(request());
      await waitStarts(2);
      final ai = starts[0]['id'] as int, bi = starts[1]['id'] as int;
      expect(ai, isNot(bi));
      await headers(bi, length: 1);
      await headers(ai, length: 2);
      final ar = await a, br = await b;
      final ab = ar.stream.toBytes(), bb = br.stream.toBytes();
      await emit({
        'id': bi,
        'event': 'data',
        'data': Uint8List.fromList([3]),
      });
      await emit({
        'id': ai,
        'event': 'data',
        'data': Uint8List.fromList([1, 2]),
      });
      await done(ai);
      await done(bi);
      expect(await ab, [1, 2]);
      expect(await bb, [3]);
      await client.closeAndWait();
    },
  );

  test(
    'a request still starting when cancelAll runs is rejected before native start',
    () async {
      final client = OfficialIosClient();
      // send() is mid-flight (before its task is registered) when the cancel runs.
      final pending = client.send(request());
      final failure = expectLater(
        pending,
        throwsA(
          isA<OfficialIosTransportException>().having(
            (e) => e.code,
            'code',
            'cancelled',
          ),
        ),
      );
      await OfficialIosTransport.cancelAll();
      await failure;
      expect(starts, isEmpty, reason: 'must not start after the cancel');
      // A request begun after the cancel is a new operation and starts normally.
      final next = client.send(request());
      await waitStarts(1);
      await headers(starts.single['id'] as int);
      await (await next).stream.drain<void>().timeout(
        const Duration(milliseconds: 1),
        onTimeout: () {},
      );
      await done(starts.single['id'] as int);
      await client.closeAndWait();
    },
  );

  test('header timeout close waits for native completion ACK', () async {
    final client = OfficialIosClient();
    final pending = client.send(request());
    final failure = expectLater(
      pending,
      throwsA(
        isA<OfficialIosTransportException>().having(
          (e) => e.code,
          'code',
          'timeout',
        ),
      ),
    );
    await waitStarts(1);
    final id = starts.single['id'] as int;
    final closing = client.closeAndWait(timeout: true);
    await Future<void>.delayed(Duration.zero);
    expect(cancelStarted, contains(id));
    expect(ended, isNot(contains(id)));
    await closing;
    await failure;
    expect(ended, contains(id));
  });

  for (final status in [200, 401, 403, 429]) {
    test(
      'unread body status $status cancels and awaits task completion',
      () async {
        final client = OfficialIosClient();
        final pending = client.send(request());
        await waitStarts(1);
        final id = starts.single['id'] as int;
        await headers(id, status: status);
        final response = await pending;
        await response.stream.listen(null).cancel();
        expect(ended, contains(id));
        await client.closeAndWait();
      },
    );
  }

  test(
    'body timeout and explicit partial-read cancellation wait for ACK',
    () async {
      final client = OfficialIosClient();
      final pending = client.send(request());
      await waitStarts(1);
      final id = starts.single['id'] as int;
      await headers(id);
      final response = await pending;
      final subscription = response.stream.listen((_) {});
      await emit({
        'id': id,
        'event': 'data',
        'data': Uint8List.fromList([1, 2]),
      });
      await subscription.cancel();
      expect(ended, contains(id));
      await client.closeAndWait();
    },
  );

  test(
    'body timeout produces the same typed timeout and waits for native ACK',
    () async {
      final client = OfficialIosClient();
      final pending = client.send(request());
      await waitStarts(1);
      final id = starts.single['id'] as int;
      await headers(id);
      final response = await pending;
      final failure = expectLater(
        response.stream.toBytes(),
        throwsA(
          isA<OfficialIosTransportException>().having(
            (e) => e.code,
            'code',
            'timeout',
          ),
        ),
      );
      await emit({
        'id': id,
        'event': 'data',
        'data': Uint8List.fromList([1]),
      });
      final closing = client.closeAndWait(timeout: true);
      expect(ended, isNot(contains(id)));
      await closing;
      await failure;
      expect(ended, contains(id));
    },
  );

  test(
    'abort during native start waits for registration then native completion',
    () async {
      startRelease = Completer<void>();
      final client = OfficialIosClient();
      final abort = Completer<void>();
      final req = http.AbortableRequest(
        'GET',
        Uri.parse('https://fixture.invalid/image'),
        abortTrigger: abort.future,
      );
      final pending = client.send(req);
      final failure = expectLater(
        pending,
        throwsA(
          isA<OfficialIosTransportException>().having(
            (e) => e.code,
            'code',
            'cancelled',
          ),
        ),
      );
      await waitStarts(1);
      abort.complete();
      await Future<void>.delayed(Duration.zero);
      expect(cancelStarted, isEmpty);
      startRelease!.complete();
      await failure;
      expect(ended, contains(starts.single['id']));
      await client.closeAndWait();
    },
  );

  test('truncated uncompressed body reports protocol error', () async {
    final client = OfficialIosClient();
    final pending = client.send(request());
    await waitStarts(1);
    final id = starts.single['id'] as int;
    await headers(id, length: 3);
    final response = await pending;
    final failure = expectLater(
      response.stream.toBytes(),
      throwsA(
        isA<OfficialIosTransportException>().having(
          (e) => e.code,
          'code',
          'protocol_error',
        ),
      ),
    );
    await emit({
      'id': id,
      'event': 'data',
      'data': Uint8List.fromList([1]),
    });
    await done(id);
    await failure;
    await client.closeAndWait();
  });

  test('already aborted request stops before native registration', () async {
    final client = OfficialIosClient();
    final abort = Completer<void>()..complete();
    await expectLater(
      client.send(
        http.AbortableRequest(
          'GET',
          Uri.parse('https://fixture.invalid/'),
          abortTrigger: abort.future,
        ),
      ),
      throwsA(
        isA<OfficialIosTransportException>().having(
          (e) => e.code,
          'code',
          'cancelled',
        ),
      ),
    );
    expect(starts, isEmpty);
    await client.closeAndWait();
  });

  test(
    'secondary isolate gets typed unavailability before event subscription or send',
    () async {
      final result = await Isolate.run(() async {
        final codes = <String>[];
        try {
          await OfficialIosTransport.prepare();
        } on OfficialIosTransportException catch (e) {
          codes.add(e.code);
        }
        final client = OfficialIosClient();
        try {
          await client.send(
            http.Request('GET', Uri.parse('https://fixture.invalid/')),
          );
        } on OfficialIosTransportException catch (e) {
          codes.add(e.code);
        } finally {
          await client.closeAndWait();
        }
        return codes;
      });
      expect(result, ['engine_unavailable', 'engine_unavailable']);
      expect(starts, isEmpty);
    },
  );

  test('HTTP and credential URLs are rejected before native start', () async {
    final client = OfficialIosClient();
    for (final url in [
      'http://fixture.invalid/',
      'https://user:password@fixture.invalid/',
    ]) {
      await expectLater(
        client.send(http.Request('GET', Uri.parse(url))),
        throwsA(isA<OfficialIosTransportException>()),
      );
    }
    expect(starts, isEmpty);
    await client.closeAndWait();
  });

  // ── 기다리지 않는 Future의 오류 소유자 ──
  test(
    'close() with a failing cancel leaves no uncaught error; closeAndWait() still reports it',
    () async {
      final zoneErrors = <Object>[];
      final finished = Completer<void>();
      unawaited(
        runZonedGuarded(() async {
          try {
            final client = OfficialIosClient();
            final pending = client.send(request());
            unawaited(pending.then<void>((_) {}, onError: (Object _) {}));
            await waitStarts(1);
            cancelFails = true;
            client.close();
            await Future<void>.delayed(const Duration(milliseconds: 50));
            await expectLater(
              client.closeAndWait(),
              throwsA(
                isA<OfficialIosTransportException>().having(
                  (e) => e.code,
                  'code',
                  'locked',
                ),
              ),
            );
            cancelFails = false;
            await done(
              starts.single['id'] as int,
              'cancelled',
            ); // 시험 정리: 남은 작업을 끝낸다
            finished.complete();
          } catch (e) {
            finished.completeError(e);
          }
        }, (e, _) => zoneErrors.add(e)),
      );
      await finished.future;
      expect(zoneErrors, isEmpty);
    },
  );
  test(
    'an abort whose cancel fails reaches the request consumer instead of vanishing',
    () async {
      final abort = Completer<void>();
      final client = OfficialIosClient();
      final pending = client.send(
        http.AbortableRequest(
          'GET',
          Uri.parse('https://fixture.invalid/image'),
          abortTrigger: abort.future,
        ),
      );
      final failure = expectLater(
        pending,
        throwsA(
          isA<OfficialIosTransportException>().having(
            (e) => e.code,
            'code',
            'locked',
          ),
        ),
      );
      await waitStarts(1);
      cancelFails = true;
      abort.complete();
      await failure;
      cancelFails = false;
      await done(starts.single['id'] as int, 'cancelled');
    },
  );
  test(
    'a protocol violation whose cancel fails reaches the consumer',
    () async {
      final client = OfficialIosClient();
      final pending = client.send(request());
      final failure = expectLater(
        pending,
        throwsA(
          isA<OfficialIosTransportException>().having(
            (e) => e.code,
            'code',
            'locked',
          ),
        ),
      );
      await waitStarts(1);
      cancelFails = true;
      await emit({
        'id': starts.single['id'],
        'event': 'data',
        'data': Uint8List.fromList([1]),
      });
      await failure;
      cancelFails = false;
      await done(starts.single['id'] as int, 'cancelled');
    },
  );
  test(
    'failing the engine with a failing subscription cancel leaves no uncaught error',
    () async {
      final zoneErrors = <Object>[];
      final finished = Completer<void>();
      unawaited(
        runZonedGuarded(() async {
          try {
            final client = OfficialIosClient();
            final pending = client.send(request());
            final failure = expectLater(
              pending,
              throwsA(
                isA<OfficialIosTransportException>().having(
                  (e) => e.code,
                  'code',
                  'engine_unavailable',
                ),
              ),
            );
            await waitStarts(1);
            eventsCancelFails = true;
            await messenger.handlePlatformMessage(
              OfficialIosTransport.events.name,
              const StandardMethodCodec().encodeSuccessEnvelope(
                42,
              ), // Map 이 아닌 값 → 엔진 실패
              (_) {},
            );
            await failure;
            await Future<void>.delayed(const Duration(milliseconds: 50));
            finished.complete();
          } catch (e) {
            finished.completeError(e);
          }
        }, (e, _) => zoneErrors.add(e)),
      );
      await finished.future;
      expect(zoneErrors, isEmpty);
    },
  );
  test(
    'a failing body acknowledgement reaches the body consumer as the same kind',
    () async {
      final client = OfficialIosClient();
      final pending = client.send(request());
      await waitStarts(1);
      final id = starts.single['id'] as int;
      await headers(id);
      final response = await pending;
      final body = response.stream.toList();
      final failure = expectLater(
        body,
        throwsA(
          isA<OfficialIosTransportException>().having(
            (e) => e.code,
            'code',
            'locked',
          ),
        ),
      );
      ackFails = true;
      await emit({
        'id': id,
        'event': 'data',
        'data': Uint8List.fromList([1]),
      });
      await failure;
      await client.closeAndWait();
    },
  );
  test(
    'review: portal wrapper close keeps its cleanup Future observed',
    () async {
      final zoneErrors = <Object>[];
      final finished = Completer<void>();
      unawaited(
        runZonedGuarded(() async {
          try {
            final client = IosOfficialPortalAuthTransport();
            final pending = client.get(
              Uri.parse('https://fixture.invalid/login'),
              {},
            );
            unawaited(pending.then<void>((_) {}, onError: (Object _) {}));
            await waitStarts(1);
            cancelFails = true;
            client.close();
            await Future<void>.delayed(const Duration(milliseconds: 50));
            await expectLater(
              client.closeAndWait(),
              throwsA(
                isA<OfficialIosTransportException>().having(
                  (e) => e.code,
                  'code',
                  'locked',
                ),
              ),
            );
            cancelFails = false;
            await done(
              starts.single['id'] as int,
              'cancelled',
            ); // 시험 정리: 남은 작업을 끝낸다
            finished.complete();
          } catch (e) {
            finished.completeError(e);
          }
        }, (e, _) => zoneErrors.add(e)),
      );
      await finished.future;
      expect(zoneErrors, isEmpty);
    },
  );
  testWidgets('portal body timeout survives a simultaneous cancel failure', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final previous = FlutterError.onError;
    final seen = <FlutterErrorDetails>[];
    FlutterError.onError = seen.add;
    final client = IosOfficialPortalAuthTransport();
    int? active;
    try {
      final pending = client.get(
        Uri.parse('https://fixture.invalid/login'),
        {},
      );
      final observed = expectLater(
        pending,
        throwsA(
          isA<OfficialIosTransportException>().having(
            (e) => e.code,
            'primary',
            'timeout',
          ),
        ),
      );
      for (var i = 0; i < 100 && starts.isEmpty; i++) {
        await tester.pump(const Duration(milliseconds: 1));
      }
      expect(starts, hasLength(1));
      final id = starts.single['id'] as int;
      active = id;
      await headers(id);
      await tester.pump();
      cancelFails = true;
      await tester.pump(const Duration(seconds: 16));
      await observed;
      expect(
        seen.map((e) => e.exception),
        contains(isA<OfficialIosTransportException>()),
      );
      await expectLater(
        client.closeAndWait(),
        throwsA(isA<OfficialIosTransportException>()),
      );
    } finally {
      // Release the synthetic native task even if a mutation makes an assertion fail.
      cancelFails = false;
      if (active != null) await done(active, 'cancelled');
      await tester.pump();
      FlutterError.onError = previous;
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
