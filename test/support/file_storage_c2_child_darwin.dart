import 'dart:io';
import 'dart:convert';
import 'dart:async';
import 'package:path/path.dart' as p;
import 'package:app_file_storage/src/darwin_file_io.dart';
import 'package:app_file_storage/src/darwin_database_file_kernel.dart';

/// Mac counterpart of file_storage_c2_child.dart. The parent owns the exchange;
/// this separate process dies at the same real IO boundary, without finally.
Future<void> main(List<String> args) async {
  final root = Directory(args[0]).resolveSymbolicLinksSync();
  final io = await DarwinFileIo.openRoot(
    root,
    hostLibraryPath:
        Platform.environment['IOS_S1_HOST_CORE'] ??
        '${Directory.current.path}/.agent-runs/ios-s1/libsr_host_fixture.dylib',
  );
  String path(String value) =>
      p.join(root, p.relative(value, from: Directory(args[0]).absolute.path));
  final kernel = DarwinDatabaseFileKernel(
    root: root,
    files: io,
    admit: (path, {required read}) async {
      if (path != root && !p.isWithin(root, path)) {
        throw StateError('fixture_scope');
      }
    },
    fault: (point, path) async {
      if (point != args[3]) return;
      if (!Process.killPid(pid, ProcessSignal.sigkill)) {
        throw StateError('fixture_sigkill_failed');
      }
      await Completer<void>().future;
    },
  );
  if (args.length > 4 && args[4] == 'journal') {
    await kernel.writeJournal(
      File(path(args[2])),
      (jsonDecode(await File(args[1]).readAsString()) as Map)
          .cast<String, Object?>(),
    );
  } else {
    await kernel.copy(File(path(args[1])), File(path(args[2])));
  }
  await io.dispose();
}
