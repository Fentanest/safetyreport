import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart' show printOnFailure;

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
    // Diagnostics only: keep the host's last stderr lines and show them only if the case that disposes this
    // host fails (printOnFailure). Passing runs print nothing; the stream is consumed exactly as before.
    _errors = process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .forEach((line) {
          _stderrTail.add(line);
          if (_stderrTail.length > _stderrTailLimit) _stderrTail.removeFirst();
        });
  }
  final Process process;
  final Directory directory;
  late final StreamSubscription<String> _stdout;
  final _stdoutDone = Completer<void>();
  late final Future<void> _errors;
  final _normal = _ReplyQueue(), _control = _ReplyQueue();
  static const _stderrTailLimit = 300, _exchangeLimit = 40;
  final _stderrTail = Queue<String>();
  final _exchanges = Queue<String>();
  final _clock = Stopwatch()..start();

  void _note(String line) {
    _exchanges.add('${_clock.elapsedMilliseconds}ms $line');
    if (_exchanges.length > _exchangeLimit) _exchanges.removeFirst();
  }

  static String _describe(Map<String, Object?>? value) {
    if (value == null) return 'null';
    final error = value['error'];
    final code = value['code'] ?? (error is Map ? error['code'] : null);
    return 'code=$code keys=${value.keys.toList()}';
  }

  /// Diagnostics only (printOnFailure): the last host exchanges with timings and the host's stderr, shown only
  /// when the case that disposes this host fails. Nothing is printed and nothing extra is sent on passing runs.
  void _reportOnFailure(int exit) {
    printOnFailure(
      'native host pid ${process.pid} exit=$exit — last ${_exchanges.length} exchanges:\n'
      '${_exchanges.join('\n')}\n'
      'stderr (last ${_stderrTail.length} lines):\n${_stderrTail.join('\n')}',
    );
  }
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

  /// Starts a new OS process over a test-owned family that survived a kill.
  static Future<ControlV2NativeProcess> resume(
    String executable,
    Directory directory,
  ) async => ControlV2NativeProcess._(
    await Process.start(executable, [directory.path]),
    directory,
  );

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
      final label = input['method'] ?? input['op'];
      try {
        if (_closed) throw StateError('native_host_closed');
        _note('-> $label');
        await _write(input);
        final reply = await replies.next();
        _note('<- $label ${_describe(reply)}');
        return reply;
      } catch (error) {
        _note('<- $label threw $error');
        rethrow;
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
    _reportOnFailure(exit);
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
