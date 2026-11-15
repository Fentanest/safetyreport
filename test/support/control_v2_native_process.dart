import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

/// JSON-lines adapter to the actual Kotlin CampaignControlV2 + SQLite host.
/// This transport contains no ledger/grant/expected-state implementation.
///
/// Hosts with the 4.6 CompletionHostPort answer test controls (serial gates,
/// event observation/ACK forwarding) out of band on a reader thread; those
/// replies carry `testOp` and may overtake an ordinary RPC that is blocked
/// behind a held serial task. Ordinary replies stay in command order.
final class ControlV2NativeProcess {
  ControlV2NativeProcess._(this.process, this.directory) {
    _stdout = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          _route,
          onDone: () {
            _closed = true;
            if (!_stdoutDone.isCompleted) _stdoutDone.complete();
            _normal.close();
            _control.close();
          },
        );
    _errors = process.stderr.drain<void>();
  }
  final Process process;
  final Directory directory;
  late final StreamSubscription<String> _stdout;
  final _stdoutDone = Completer<void>();
  late final Future<void> _errors;
  final _normal = _ReplyQueue(), _control = _ReplyQueue();
  bool _closed = false;
  Future<void> _tail = Future<void>.value(),
      _controlTail = Future<void>.value(),
      _writes = Future<void>.value();
  String? dropReply;

  static Future<ControlV2NativeProcess> start(String executable) async {
    final directory = await Directory.systemTemp.createTemp('dart-native-v2-');
    try {
      final process = await Process.start(executable, [directory.path]);
      return ControlV2NativeProcess._(process, directory);
    } catch (_) {
      await directory.delete(recursive: true);
      rethrow;
    }
  }

  void _route(String line) {
    Object? response;
    try {
      response = jsonDecode(line);
    } on FormatException {
      response = null;
    }
    if (response is! Map || response.keys.any((k) => k is! String)) {
      // Surfaced to the next ordinary command exactly like the old reader.
      _normal.add(null);
      return;
    }
    final value = response.cast<String, Object?>();
    (value.containsKey('testOp') ? _control : _normal).add(value);
  }

  Future<void> _write(Map<String, Object?> input) {
    // IOSink rejects a write while a flush is in progress; the two FIFOs
    // share one ordered writer.
    final written = _writes.then((_) async {
      process.stdin.writeln(jsonEncode(input));
      await process.stdin.flush();
    });
    _writes = written.catchError((_) {});
    return written;
  }

  Future<Map<Object?, Object?>?> invoke(
    String method,
    Map<String, Object?> args,
  ) async {
    final reply = await command({'method': method, 'args': args});
    // Lose delivery only after actual native execution/storage has returned.
    if (dropReply == method) {
      dropReply = null;
      throw StateError('test_delivery_lost_after_native_commit');
    }
    return reply;
  }

  /// Ordinary host command; its reply is the next non-control line.
  Future<Map<String, Object?>> command(Map<String, Object?> input) =>
      _serial(input, _normal, () => _tail, (next) => _tail = next);

  /// Out-of-band test control (`testOp` reply). Never queued behind a blocked
  /// ordinary command and never a product request.
  Future<Map<String, Object?>> control(Map<String, Object?> input) async {
    final reply = await _serial(
      input,
      _control,
      () => _controlTail,
      (next) => _controlTail = next,
    );
    if (reply['testOp'] == 'error') {
      throw StateError('native_host_control_error_${reply['code']}');
    }
    if (reply['testOp'] != input['op']) {
      throw StateError('native_host_control_mismatch');
    }
    return reply;
  }

  Future<Map<String, Object?>> _serial(
    Map<String, Object?> input,
    _ReplyQueue replies,
    Future<void> Function() tail,
    void Function(Future<void>) setTail,
  ) {
    final before = tail();
    final finished = Completer<void>();
    setTail(finished.future);
    return () async {
      await before;
      try {
        if (_closed) throw StateError('native_host_closed');
        await _write(input);
        return await replies.next();
      } finally {
        finished.complete();
      }
    }();
  }

  Future<void> close() async {
    await _tail;
    await _controlTail;
    await _writes;
    await process.stdin.close();
    final exit = await process.exitCode;
    await _stdoutDone.future;
    await _stdout.cancel();
    await _errors;
    await directory.delete(recursive: true);
    if (exit != 0) throw StateError('native_host_failed_$exit');
  }
}

final class _ReplyQueue {
  final _ready = Queue<Map<String, Object?>?>();
  final _waiting = Queue<Completer<Map<String, Object?>>>();
  bool _done = false;
  void add(Map<String, Object?>? value) {
    if (_waiting.isNotEmpty) {
      _deliver(_waiting.removeFirst(), value);
    } else {
      _ready.add(value);
    }
  }

  static void _deliver(
    Completer<Map<String, Object?>> waiter,
    Map<String, Object?>? value,
  ) => value == null
      ? waiter.completeError(StateError('native_host_invalid_reply'))
      : waiter.complete(value);

  void close() {
    _done = true;
    while (_waiting.isNotEmpty) {
      _waiting.removeFirst().completeError(StateError('native_host_closed'));
    }
  }

  Future<Map<String, Object?>> next() {
    if (_ready.isNotEmpty) {
      final waiter = Completer<Map<String, Object?>>();
      _deliver(waiter, _ready.removeFirst());
      return waiter.future;
    }
    if (_done) return Future.error(StateError('native_host_closed'));
    final waiter = Completer<Map<String, Object?>>();
    _waiting.add(waiter);
    return waiter.future;
  }
}
