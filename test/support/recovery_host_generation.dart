// D221 D2 (RECOVERY-PLAN v2 §3.2/§3.3): one OS-process generation of the actual Android-channel recovery host
// (test/native/android_campaign_host/build_recovery_host.py) over a PERSISTENT directory. Cold recovery is a
// property of a new OS process over the same files, so a scenario starts generation A, closes it, changes the
// files, then starts generation B on the same directory. ControlV2NativeProcess owns (and deletes) a fresh
// directory per process, which cannot express a restart; this launcher never deletes the directory.
// JSON-lines only: no ledger, grant, recovery or expected-state logic lives here.
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

final class RecoveryHostGeneration {
  RecoveryHostGeneration._(this._process, this.directory) {
    _lines = _process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(_route, onDone: _closeWaiters);
    _errors = _process.stderr.drain<void>();
  }

  final Process _process;
  final Directory directory;
  late final StreamSubscription<String> _lines;
  late final Future<void> _errors;
  final _waiting = Queue<Completer<Map<String, Object?>>>();
  Future<void> _tail = Future<void>.value();
  bool _done = false;

  /// Starts a new host process on [directory] (which must exist). [variable] names the executable.
  static Future<RecoveryHostGeneration> start(
    Directory directory, {
    String variable = 'SR_CONTROL_RECOVERY_HOST',

    /// Extra process environment (e.g. the host's own `SR_RECOVERY_CUT` seam name, plan §7.2).
    Map<String, String>? environment,
  }) async {
    final executable = Platform.environment[variable];
    if (executable == null || !File(executable).existsSync()) {
      throw StateError('actual_native_host_required: $variable');
    }
    if (!directory.existsSync()) throw StateError('recovery_host_dir_missing');
    return RecoveryHostGeneration._(
      await Process.start(executable, [
        directory.path,
      ], environment: environment),
      directory,
    );
  }

  void _route(String line) {
    if (_waiting.isEmpty) return; // test-control or stray line: never a reply
    Object? decoded;
    try {
      decoded = jsonDecode(line);
    } on FormatException {
      decoded = null;
    }
    final waiter = _waiting.removeFirst();
    if (decoded is Map && decoded.keys.every((k) => k is String)) {
      if (decoded.containsKey('testOp')) {
        // Out-of-band control replies are not ordinary replies.
        _waiting.addFirst(waiter);
        return;
      }
      waiter.complete(decoded.cast<String, Object?>());
    } else {
      waiter.completeError(StateError('native_host_invalid_reply'));
    }
  }

  void _closeWaiters() {
    _done = true;
    while (_waiting.isNotEmpty) {
      _waiting.removeFirst().completeError(StateError('native_host_closed'));
    }
  }

  /// The ControlV2Transport invoker: one serial command per call.
  Future<Map<Object?, Object?>?> invoke(
    String method,
    Map<String, Object?> args,
  ) => command({'method': method, 'args': args});

  /// One raw host command (also the host's own fixture ops such as `import_existing_public_key`).
  Future<Map<Object?, Object?>?> command(Map<String, Object?> input) {
    final before = _tail;
    final finished = Completer<void>();
    _tail = finished.future;
    return () async {
      await before;
      try {
        if (_done) throw StateError('native_host_closed');
        final reply = Completer<Map<String, Object?>>();
        _waiting.add(reply);
        _process.stdin.writeln(jsonEncode(input));
        await _process.stdin.flush();
        return await reply.future;
      } finally {
        finished.complete();
      }
    }();
  }

  Future<int> get exitCode => _process.exitCode;

  bool kill() => _process.kill(ProcessSignal.sigkill);

  /// Ends this generation (stdin closed → orderly exit). The directory is kept for the next generation.
  Future<void> close({int expectedExitCode = 0}) async {
    await _tail;
    await _process.stdin.close();
    final exit = await _process.exitCode;
    await _lines.cancel();
    await _errors;
    if (exit != expectedExitCode) throw StateError('native_host_failed_$exit');
  }
}
