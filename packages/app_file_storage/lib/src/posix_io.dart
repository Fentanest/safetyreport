import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';
import 'package:ffi/ffi.dart';

final class _Flock extends Struct {
  @Int16()
  external int type;
  @Int16()
  external int whence;
  @Int64()
  external int start;
  @Int64()
  external int length;
  @Int32()
  external int pid;
}

/// Checked POSIX primitives. Android and the Linux host are the supported ports.
/// No delete-then-rename fallback; unsupported directory fsync fails closed.
class PosixIo {
  static final DynamicLibrary _lib = DynamicLibrary.open(
    Platform.isAndroid ? 'libc.so' : 'libc.so.6',
  );
  static final _open = _lib
      .lookupFunction<
        Int32 Function(Pointer<Utf8>, Int32, Int32),
        int Function(Pointer<Utf8>, int, int)
      >('open');
  static final _sync = _lib
      .lookupFunction<Int32 Function(Int32), int Function(int)>('fsync');
  static final _close = _lib
      .lookupFunction<Int32 Function(Int32), int Function(int)>('close');
  static final _rename = _lib
      .lookupFunction<
        Int32 Function(Pointer<Utf8>, Pointer<Utf8>),
        int Function(Pointer<Utf8>, Pointer<Utf8>)
      >('rename');
  static final _fcntl = _lib
      .lookupFunction<
        Int32 Function(Int32, Int32, Pointer<_Flock>),
        int Function(int, int, Pointer<_Flock>)
      >('fcntl');
  static final _statx = _lib
      .lookupFunction<
        Int32 Function(Int32, Pointer<Utf8>, Int32, Uint32, Pointer<Uint8>),
        int Function(int, Pointer<Utf8>, int, int, Pointer<Uint8>)
      >('statx');
  static String identity(String path) {
    _checkPath(path);
    final name = path.toNativeUtf8();
    final data = calloc<Uint8>(256);
    try {
      if (_statx(-100, name, 256, 0x100, data) != 0) {
        throw const FileSystemException('파일 위치를 확인하지 못했어요.');
      }
      final bytes = ByteData.sublistView(data.asTypedList(256));
      return '${bytes.getUint32(136, Endian.host)}:${bytes.getUint32(140, Endian.host)}:${bytes.getUint64(32, Endian.host)}';
    } finally {
      calloc.free(name);
      calloc.free(data);
    }
  }

  static void _checkPath(String path) {
    if (path.contains('\x00')) throw ArgumentError('invalid_file_path');
  }

  static int open(String path, {bool lockFile = false}) {
    _checkPath(path);
    final name = path.toNativeUtf8();
    try {
      final fd = _open(name, lockFile ? 66 : 0, 384);
      if (fd < 0) throw const FileSystemException('파일을 열지 못했어요.');
      return fd;
    } finally {
      calloc.free(name);
    }
  }

  static void close(int fd) {
    if (_close(fd) != 0) throw const FileSystemException('파일을 닫지 못했어요.');
  }

  static void syncDirectory(String path) {
    final fd = open(path);
    try {
      if (_sync(fd) != 0) throw const FileSystemException('저장 완료를 확인하지 못했어요.');
    } finally {
      close(fd);
    }
  }

  static void rename(String from, String to) {
    _checkPath(from);
    _checkPath(to);
    final a = from.toNativeUtf8(), b = to.toNativeUtf8();
    try {
      if (_rename(a, b) != 0) {
        throw const FileSystemException('파일 저장을 마치지 못했어요.');
      }
    } finally {
      calloc.free(a);
      calloc.free(b);
    }
  }

  /// Linux-only OFD locks keep independent Dart isolates distinct. Android uses
  /// C1's process-wide JVM registry and existing FileChannel byte ranges instead.
  static bool range(
    int fd,
    int offset, {
    bool shared = false,
    bool unlock = false,
  }) {
    final lock = calloc<_Flock>();
    try {
      lock.ref
        ..type = unlock ? 2 : (shared ? 0 : 1)
        ..whence = 0
        ..start = offset
        ..length = 1
        ..pid = 0;
      return _fcntl(fd, 37, lock) == 0;
    } finally {
      calloc.free(lock);
    }
  }
}
