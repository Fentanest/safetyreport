import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// JSON-lines adapter to the actual Kotlin CampaignControlV2 + SQLite host.
/// This transport contains no ledger/grant/expected-state implementation.
final class ControlV2NativeProcess {
  ControlV2NativeProcess._(this.process, this.directory) {
    _lines = StreamIterator(
      process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
    );
    _errors = process.stderr.drain<void>();
  }
  final Process process;
  final Directory directory;
  late final StreamIterator<String> _lines;
  late final Future<void> _errors;
  Future<void> _tail = Future<void>.value();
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

  Future<Map<String, Object?>> command(Map<String, Object?> input) {
    final before = _tail;
    final finished = Completer<void>();
    _tail = finished.future;
    return () async {
      await before;
      try {
        process.stdin.writeln(jsonEncode(input));
        await process.stdin.flush();
        if (!await _lines.moveNext()) throw StateError('native_host_closed');
        final response = jsonDecode(_lines.current);
        if (response is! Map || response.keys.any((k) => k is! String)) {
          throw StateError('native_host_invalid_reply');
        }
        return response.cast<String, Object?>();
      } finally {
        finished.complete();
      }
    }();
  }

  Future<void> close() async {
    await _tail;
    await process.stdin.close();
    final exit = await process.exitCode;
    await _lines.cancel();
    await _errors;
    await directory.delete(recursive: true);
    if (exit != 0) throw StateError('native_host_failed_$exit');
  }
}
