import 'dart:io';
import 'dart:convert';
import 'dart:async';
import 'package:app_file_storage/src/database_file_kernel.dart';

Future<void> main(List<String> args) async {
  final root = Directory(args[0]).absolute.path;
  final io = DatabaseFileKernel(
    path: (path, {bool read = false}) async {
      final file = File(path).absolute;
      if (!file.path.startsWith('$root/')) throw StateError('fixture_scope');
      return file;
    },
    fault: (point, path) async {
      if (point != args[3]) return;
      // An uncatchable OS kill at the actual production IO boundary. No Dart
      // finally or VM shutdown cleanup can finish the partial publication.
      if (!Process.killPid(pid, ProcessSignal.sigkill)) {
        throw StateError('fixture_sigkill_failed');
      }
      await Completer<void>().future;
    },
    recursiveRemove: (dir) => dir.delete(recursive: true),
  );
  if (args.length > 4 && args[4] == 'journal') {
    await io.writeJournal(
      File(args[2]),
      (jsonDecode(await File(args[1]).readAsString()) as Map)
          .cast<String, Object?>(),
    );
  } else {
    await io.copy(File(args[1]), File(args[2]));
  }
}
