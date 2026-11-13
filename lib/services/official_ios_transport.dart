import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'server_error_message.dart';

/// Native errors expose codes only: no URL, token, phone or NSError description.
class OfficialIosTransportException implements Exception, UserFacingError {
  const OfficialIosTransportException(this.code);
  final String code;
  @override
  int? get httpStatus => null;
  @override
  String get userMessage => switch (code) {
    'cancelled' => '조회가 취소됐어요.',
    'interrupted' => '앱이 화면에서 벗어나 조회를 멈췄어요. 다시 시도해 주세요.',
    'engine_unavailable' => '이 실행에서는 안전신문고 연결을 쓸 수 없어요.',
    'timeout' => '안전신문고 응답이 늦어 조회를 멈췄어요.',
    'network' => '안전신문고에 연결하지 못했어요. 연결 상태를 확인해 주세요.',
    'tls' => '안전신문고의 보안 연결을 확인하지 못했어요.',
    'buffer_limit' => '받은 자료를 처리하지 못해 조회를 멈췄어요.',
    'body_limit' => '받은 자료가 너무 커서 조회를 멈췄어요.',
    'locked' => '기기 잠금을 해제한 뒤 다시 시도해 주세요.',
    'identity_storage' => '기기 확인 정보를 읽지 못해 연결을 멈췄어요.',
    'unsupported_host' => '이 파일은 이 기기에서 아직 불러올 수 없어요.',
    'ipad_pending' || 'not_enabled' => '이 기기에서는 안전신문고 연결을 아직 지원하지 않아요.',
    'profile_unavailable' => '기기 연결 정보를 확인하지 못했어요. 다시 시도해 주세요.',
    _ => '안전신문고 응답을 확인하지 못해 조회를 멈췄어요.',
  };
  @override
  String toString() => userMessage;
}

/// Single main-engine event subscription. IDs are registered before native resume.
class OfficialIosTransport {
  static const channel = MethodChannel(
    'com.fentanest.mysafetyreport/official_ios',
  );
  static const events = EventChannel(
    'com.fentanest.mysafetyreport/official_ios/events',
  );
  static StreamSubscription<dynamic>? _subscription;
  static Completer<void>? _ready;
  static int _next = 0;

  /// cancelAll마다 올라간다. 이전 세대에 시작한 요청은 등록 직전에 거절해,
  /// 취소 호출 뒤에 뒤늦게 네이티브로 나가는 요청이 없게 한다.
  static int _cancelEpoch = 0;
  static final _tasks = <int, _IosTask>{};

  static Future<void> _listen() async {
    if (ServicesBinding.rootIsolateToken == null) {
      throw const OfficialIosTransportException('engine_unavailable');
    }
    if (_ready != null) return _ready!.future;
    final ready = _ready = Completer<void>();
    _subscription = events.receiveBroadcastStream().listen(
      (dynamic raw) {
        if (raw is! Map) {
          _failEngine();
          return;
        }
        if (raw['event'] == 'ready') {
          if (!ready.isCompleted) ready.complete();
          return;
        }
        final task = _tasks[raw['id']];
        if (task != null) task.event(raw);
      },
      onError: (Object _) => _failEngine(),
      onDone: _failEngine,
    );
    return ready.future;
  }

  static void _failEngine() {
    const failure = OfficialIosTransportException('engine_unavailable');
    final ready = _ready;
    if (ready != null && !ready.isCompleted) ready.completeError(failure);
    for (final task in _tasks.values.toList()) {
      task.fail(failure);
    }
    _tasks.clear();
    _ready = null;
    final old = _subscription;
    _subscription = null;
    // 이미 모든 작업을 engine_unavailable 로 끝낸 뒤의 구독 정리다. 이 취소 Future의 실패가 바꿀 수 있는
    // 작업 결과가 없으므로 오류를 관찰만 하고 버린다(의도된 무시, 시험: failEngine 구독 취소 실패).
    if (old != null) unawaited(old.cancel().then<void>((_) {}, onError: (Object _) {}));
  }

  static Future<dynamic> invoke(
    String method, [
    Map<String, Object?>? args,
  ]) async {
    if (ServicesBinding.rootIsolateToken == null) {
      throw const OfficialIosTransportException('engine_unavailable');
    }
    try {
      return await channel.invokeMethod<dynamic>(method, args);
    } on MissingPluginException {
      throw const OfficialIosTransportException('engine_unavailable');
    } on PlatformException catch (e) {
      throw OfficialIosTransportException(e.code);
    }
  }

  static Future<Map<String, String>> prepare() async {
    final result = await invoke('prepare');
    if (result is! Map) {
      throw const OfficialIosTransportException('profile_unavailable');
    }
    return result.cast<String, String>();
  }

  static Future<void> cancelAll() async {
    _cancelEpoch++;
    await Future.wait(_tasks.values.toList().map((t) => t.cancel()));
  }

  @visibleForTesting
  static Future<void> resetForTest() async {
    await cancelAll();
    await _subscription?.cancel();
    _subscription = null;
    _ready = null;
  }
}

class OfficialIosClient extends http.BaseClient {
  OfficialIosClient({this.limit = 8 * 1024 * 1024});
  final int limit;
  final _owned = <_IosTask>{};
  bool _closed = false;
  Future<void>? _closing;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (_closed) throw const OfficialIosTransportException('cancelled');
    final epoch = OfficialIosTransport._cancelEpoch;
    if (request.url.scheme != 'https' ||
        request.url.userInfo.isNotEmpty ||
        !['GET', 'POST'].contains(request.method)) {
      throw const OfficialIosTransportException('invalid_request');
    }
    var aborted = false;
    _IosTask? activeTask;
    if (request is http.Abortable) {
      final abort = request.abortTrigger;
      if (abort != null) {
        unawaited(
          abort.then((_) async {
            aborted = true;
            final task = activeTask;
            if (task == null) return;
            try {
              await task.cancel();
            } catch (error) {
              // 취소 요청 실패를 이 요청의 소비자(헤더·본문 Future)에게 전달한다.
              task.fail(error);
            }
          }),
        );
      }
    }
    // No buffering of unbounded request streams: only our small JSON/form bodies.
    final bytes = await request.finalize().toBytes();
    if (aborted) throw const OfficialIosTransportException('cancelled');
    await OfficialIosTransport._listen();
    if (aborted) throw const OfficialIosTransportException('cancelled');
    if (_closed || epoch != OfficialIosTransport._cancelEpoch) {
      throw const OfficialIosTransportException('cancelled');
    }
    final task = _IosTask(OfficialIosTransport._next++);
    activeTask = task;
    _owned.add(task);
    OfficialIosTransport._tasks[task.id] = task;
    // Install cleanup without creating an unobserved error future.
    unawaited(
      task.done.future.then((_) {
        _owned.remove(task);
      }),
    );
    try {
      await OfficialIosTransport.invoke('start', {
        'id': task.id,
        'method': request.method,
        'url': request.url.toString(),
        'headers': request.headers,
        'body': Uint8List.fromList(bytes),
        'limit': limit,
      });
      task.started.complete();
    } catch (e) {
      task.fail(e);
      task.started.complete();
      rethrow;
    }
    return task.headers.future;
  }

  Future<void> closeAndWait({bool timeout = false}) {
    _closed = true;
    return _closing ??= Future.wait(
      _owned.toList().map((t) => t.cancel(timeout: timeout)),
    ).then((_) {});
  }

  @override
  void close() {
    // 오류는 기억된 `_closing` Future가 가지고 있어, 같은 클라이언트의 closeAndWait() 를 기다리는
    // 소유자가 그대로 받는다. 여기서는 받는 곳 없는 Future의 처리되지 않은 오류만 막는다.
    unawaited(closeAndWait().then<void>((_) {}, onError: (Object _) {}));
  }
}

class _IosTask {
  _IosTask(this.id) {
    // start may fail before send returns the header future; keep it observed.
    unawaited(headers.future.then<void>((_) {}, onError: (Object _) {}));
    body = StreamController<List<int>>(
      onCancel: () async {
        if (!done.isCompleted) await cancel();
      },
    );
  }
  final int id;
  final headers = Completer<http.StreamedResponse>();
  final done = Completer<void>();
  final started = Completer<void>();
  late final StreamController<List<int>> body;
  bool receivedHeaders = false;
  int bytes = 0;
  int? expectedLength;
  Future<void>? _cancelling;

  void event(Map<dynamic, dynamic> e) {
    if (done.isCompleted) return;
    switch (e['event']) {
      case 'headers':
        if (receivedHeaders) {
          _cancelOrFail();
          return;
        }
        receivedHeaders = true;
        final length = e['length'] as int;
        expectedLength = length >= 0 ? length : null;
        final responseHeaders = (e['headers'] as Map).cast<String, String>();
        headers.complete(
          http.StreamedResponse(
            body.stream.transform(
              StreamTransformer.fromHandlers(
                handleData: (data, sink) {
                  sink.add(data);
                  // ACK only when the single consumer receives this chunk (pause delays ACK).
                  unawaited(
                    OfficialIosTransport.invoke('ack', {'id': id}).catchError((
                      Object error,
                    ) {
                      fail(error);
                      return null;
                    }),
                  );
                },
              ),
            ),
            e['status'] as int,
            contentLength: expectedLength,
            headers: responseHeaders,
          ),
        );
      case 'data':
        if (!receivedHeaders) {
          _cancelOrFail();
          return;
        }
        final chunk = e['data'] as Uint8List;
        bytes += chunk.length;
        body.add(chunk);
      case 'done':
        final code = e['code'] as String;
        if (code != 'ok') {
          fail(OfficialIosTransportException(code));
        } else if (!receivedHeaders ||
            (expectedLength != null && bytes != expectedLength)) {
          fail(const OfficialIosTransportException('protocol_error'));
        } else {
          complete();
        }
      default:
        fail(const OfficialIosTransportException('protocol_error'));
    }
  }

  /// 규약 위반(헤더 두 번·헤더 전 본문)으로 취소할 때, 취소 요청의 실패를 소비자에게 전달한다.
  void _cancelOrFail() {
    unawaited(cancel().then<void>((_) {}, onError: (Object error) => fail(error)));
  }

  void fail(Object error) {
    if (done.isCompleted) return;
    if (!headers.isCompleted) {
      headers.completeError(error);
    } else {
      body.addError(error);
    }
    complete();
  }

  void complete() {
    OfficialIosTransport._tasks.remove(id);
    done.complete();
    unawaited(body.close());
  }

  Future<void> cancel({bool timeout = false}) => _cancelling ??= () async {
    await started.future;
    if (done.isCompleted) return;
    await OfficialIosTransport.invoke('cancel', {
      'id': id,
      'reason': timeout ? 'timeout' : 'cancelled',
    });
    // The method result is native didCompleteWithError ACK; the done event is
    // ordered before it, but may reach Dart on a later channel delivery.
    await done.future;
  }();
}

Future<void> closeOfficialClient(
  http.Client client, {
  bool timeout = false,
}) async {
  if (client is OfficialIosClient) {
    await client.closeAndWait(timeout: timeout);
  } else {
    client.close();
  }
}
