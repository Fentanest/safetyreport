import 'dart:ffi';
import 'dart:io';
import 'package:ffi/ffi.dart';

/// Test-only independent fstat observer. It does not consult product handles,
/// leases or close receipts. Remembered inode identities survive unlink.
final class OpenFdProbe {
  static final _lib = DynamicLibrary.open(
    Platform.environment['IOS_S1_FD_PROBE'] ??
        '${Directory.current.path}/.agent-runs/ios-s1/libsr_fd_probe.dylib',
  );
  static final _inode = _lib
      .lookupFunction<
        Int32 Function(Pointer<Utf8>, Pointer<Uint64>, Pointer<Uint64>),
        int Function(Pointer<Utf8>, Pointer<Uint64>, Pointer<Uint64>)
      >('sr_test_file_inode');
  static final _count = _lib
      .lookupFunction<
        Int32 Function(Uint64, Uint64, Pointer<Uint64>),
        int Function(int, int, Pointer<Uint64>)
      >('sr_test_inode_fds');
  static final _seen = <String, Set<(int, int)>>{};
  static List<String> family(String path) =>
      files([path, '$path-wal', '$path-shm', '$path-journal']);
  static List<String> directory(String dir) {
    final names = <String>{
      ..._seen.keys.where((name) => name.startsWith('$dir/')),
    };
    if (Directory(dir).existsSync()) {
      for (final entry in Directory(
        dir,
      ).listSync(recursive: true, followLinks: false)) {
        if (entry is File &&
            RegExp(r'\.db(-wal|-shm|-journal)?$').hasMatch(entry.path)) {
          names.add(entry.path);
        }
      }
    }
    return files(names);
  }

  static List<String> files(Iterable<String> paths) {
    final device = calloc<Uint64>(),
        inode = calloc<Uint64>(),
        count = calloc<Uint64>();
    final out = <String>[];
    try {
      for (final path in paths) {
        final name = path.toNativeUtf8();
        int result;
        try {
          result = _inode(name, device, inode);
        } finally {
          calloc.free(name);
        }
        if (result == 0) {
          _seen.putIfAbsent(path, () => {}).add((device.value, inode.value));
        } else if (result != 2) {
          throw StateError('independent inode probe:$result');
        }
        for (final identity in _seen[path] ?? <(int, int)>{}) {
          final error = _count(identity.$1, identity.$2, count);
          if (error != 0) throw StateError('independent full FD probe:$error');
          out.addAll(List.filled(count.value, path));
        }
      }
      return out;
    } finally {
      calloc.free(device);
      calloc.free(inode);
      calloc.free(count);
    }
  }
}
