import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'durable_file_io.dart';
import 'darwin_coordinator_native.dart';
import 'darwin_worker_observer.dart';
import 'darwin_tree_scope.dart';
import 'darwin_tree_native.dart';

/// File-layer error only. The owner coordinator must interpret contention in
/// context; EACCES from a path operation is not automatically a busy lease.
class DarwinStorageException implements Exception {
  const DarwinStorageException(this.operation, this.errno, this.kind);
  final String operation;
  final int errno, kind;

  @override
  String toString() => '자료 저장을 마치지 못했어요. ($operation: $errno)';
}

class DarwinFileIdentity extends FileIdentity {
  const DarwinFileIdentity(super.device, super.inode, super.size, super.links);
}

/// Staged Darwin driver. Not yet selected by DatabaseStorage: owner admission,
/// protection attributes, checked paths and close receipts must be connected
/// before using this driver for an application DB. Handles are opaque C IDs.
/// One worker serializes this root's IO; no FULLFSYNC or bulk IO runs on the UI
/// isolate. The process must link exactly one native core, shared by engines.
class DarwinFileIo implements DurableFileIo {
  DarwinFileIo._(this._exit, this._errors, this._workerId, this._library) {
    _errors.listen((_) {
      _closed = true;
    });
    _exit.listen((event) async {
      _closed = true;
      try {
        if (_workerId != null) {
          await DarwinFileWorkerObserver.closed(_workerId, library: _library);
        }
      } catch (e) {
        _exitError = e;
      }
      for (final reply in _pending.toList()) {
        reply.sendPort.send(null);
      }
      if (!_terminated.isCompleted) _terminated.complete();
      _exit.close();
      _errors.close();
    });
  }
  final ReceivePort _errors;
  final int? _workerId;
  final String? _library;
  Object? _exitError;
  late final SendPort _port;
  final ReceivePort _exit;
  final _pending = <ReceivePort>{};
  final _terminated = Completer<void>();
  bool _closed = false;
  bool get isClosed => _closed;
  Future<void> waitForExitReceipt() async {
    await _terminated.future;
    if (_exitError != null) {
      throw StateError('file_worker_close_unproven:$_exitError');
    }
  }

  static const readOnly = 1, createExclusive = 2, lockFile = 3, directory = 4;

  static Future<DarwinFileIo> openRoot(
    String trustedRoot, {
    String? hostLibraryPath,
    int? owner,
  }) async {
    if (!Platform.isIOS && !(Platform.isMacOS && hostLibraryPath != null)) {
      throw UnsupportedError('Darwin native core required');
    }
    int? workerId;
    if (owner != null) {
      await DarwinFileWorkerObserver.watchOwner(
        owner,
        library: hostLibraryPath,
      );
      workerId = await DarwinFileWorkerObserver.registerWorker(
        owner,
        library: hostLibraryPath,
      );
    }
    final ready = ReceivePort(), exit = ReceivePort(), errors = ReceivePort();
    final client = DarwinFileIo._(exit, errors, workerId, hostLibraryPath);
    Isolate? isolate;
    var resumed = false, watched = false;
    try {
      isolate = await Isolate.spawn(
        _worker,
        [ready.sendPort, trustedRoot, hostLibraryPath, workerId],
        onExit: exit.sendPort,
        onError: errors.sendPort,
        errorsAreFatal: true,
        paused: workerId != null,
      );
      if (workerId != null) {
        await DarwinFileWorkerObserver.watchWorker(
          workerId,
          isolate,
          library: hostLibraryPath,
        );
        watched = true;
        isolate.resume(isolate.pauseCapability!);
      }
      resumed = true;
      final response = await Future.any<Object?>([
        ready.first,
        client._terminated.future.then<Object?>((_) => null),
      ]);
      if (response is! SendPort || client._closed) {
        throw StateError('Darwin storage initialization failed: $response');
      }
      client._port = response;
      if (workerId != null) {
        await DarwinFileWorkerObserver.bind(
          workerId,
          response,
          library: hostLibraryPath,
        );
      }
      return client;
    } catch (_) {
      if (isolate != null) isolate.kill(priority: Isolate.immediate);
      if (workerId != null && !watched && !resumed) {
        await DarwinFileWorkerObserver.spawnFailed(
          workerId,
          library: hostLibraryPath,
        );
      }
      if (isolate != null) {
        await client._terminated.future;
      } else {
        exit.close();
        errors.close();
      }
      rethrow;
    } finally {
      ready.close();
    }
  }

  Future<Object?> _call(String op, List<Object?> arguments) async {
    if (_closed) throw StateError('storage_closed');
    final reply = ReceivePort();
    _port.send([reply.sendPort, op, arguments, darwinTreePermits]);
    try {
      _pending.add(reply);
      final message = await reply.first;
      if (message == null) throw StateError('storage_worker_terminated');
      final response = message as List;
      if (response[0] != 0) {
        throw DarwinStorageException(
          op,
          response[0] as int,
          response[1] as int,
        );
      }
      return response[1];
    } finally {
      _pending.remove(reply);
      reply.close();
    }
  }

  Future<List<int>> rootIdentity() async =>
      ((await _call('statRoot', []))! as List).cast<int>();

  Future<Object?> coordinate(
    int owner,
    String method,
    Map<String, Object?> args,
  ) => _call('coordinator', [owner, method, args]);

  @override
  Future<int> open(String relativePath, int purpose) async =>
      (await _call('open', [relativePath, purpose]))! as int;
  @override
  Future<void> close(int handle) async => _call('close', [handle]);
  @override
  Future<DarwinFileIdentity> identity(int handle) async {
    final values = (await _call('stat', [handle]))! as List;
    return DarwinFileIdentity(
      values[0] as int,
      values[1] as int,
      values[2] as int,
      values[3] as int,
    );
  }

  @override
  Future<void> matches(String path, int handle) async =>
      _call('matches', [path, handle]);
  @override
  Future<Uint8List> read(int handle, {int length = 65536}) async {
    if (length < 0 || length > 1024 * 1024) throw ArgumentError.value(length);
    return ((await _call('read', [handle, length]))! as TransferableTypedData)
        .materialize()
        .asUint8List();
  }

  @override
  Future<void> write(int handle, Uint8List bytes) async => _call('write', [
    handle,
    TransferableTypedData.fromList([bytes]),
  ]);
  Future<int> protectionClass(int handle) async =>
      (await _call('protection', [handle]))! as int;
  @override
  Future<void> sync(int handle) async => _call('sync', [handle]);
  @override
  Future<void> syncRoot() async => _call('syncRoot', []);
  Future<void> range(int handle, int offset, int mode) async =>
      _call('range', [handle, offset, mode]);
  @override
  Future<void> mkdir(String path) async => _call('mkdir', [path]);
  @override
  Future<void> rename(String from, String to) async =>
      _call('rename', [from, to]);
  @override
  Future<void> unlink(String path) async => _call('unlink', [path]);

  /// Refuses shutdown while any file handle remains open. No forced release.
  Future<void> dispose() async {
    await _call('dispose', []);
    _closed = true;
    await _terminated.future;
    if (_exitError != null) {
      throw StateError('file_worker_close_unproven:$_exitError');
    }
  }
}

final class _Identity extends Struct {
  @Uint64()
  external int device;
  @Uint64()
  external int inode;
  @Uint64()
  external int size;
  @Uint64()
  external int links;
  @Uint32()
  external int kind;
  @Uint32()
  external int reserved;
}

// Only this worker touches FFI buffers. Every allocation is scoped to a call.
void _worker(List<Object?> args) {
  final ready = args[0]! as SendPort;
  final receive = ReceivePort();
  try {
    final native = _Native(args[2] as String?, worker: args[3] as int?);
    final root = native.root(args[1]! as String);
    final files = <int>{};
    final coordinator = DarwinCoordinatorNative(native.lib, root);
    final trees = DarwinTreeNative(native.lib, root);
    ready.send(receive.sendPort);
    receive.listen((dynamic message) {
      final request = message as List;
      final reply = request[0] as SendPort?;
      final op = request[1] as String, a = request[2] as List;
      native.permits = request.length > 3
          ? (request[3] as List).cast<int>()
          : const [];
      try {
        Object? value;
        if (!{'close', 'dispose', 'quiesce'}.contains(op)) {
          native.check(native.health());
        }
        if (const {
              'close',
              'stat',
              'protection',
              'read',
              'write',
              'sync',
              'range',
            }.contains(op) &&
            !files.contains(a[0])) {
          throw const _NativeError(-1, 3);
        }
        if (op == 'matches' && !files.contains(a[1])) {
          throw const _NativeError(-1, 3);
        }
        switch (op) {
          case 'quiesce':
            var error = 0;
            for (final handle in files.toList()) {
              final closed = native.close(handle);
              if (closed != 16) files.remove(handle);
              if (error == 0) error = closed;
            }
            final rootClosed = native.close(root);
            if (error == 0) error = rootClosed;
            receive.close();
            native.check(error);
          case 'statRoot':
            value = native.identity(root);
          case 'coordinator':
            final method = a[1] as String,
                args = (a[2] as Map).cast<String, Object?>();
            value = (method.startsWith('tree') || method.startsWith('activity'))
                ? trees.call(a[0] as int, method, args)
                : coordinator.call(a[0] as int, method, args);
          case 'open':
            final h = native.open(root, a[0] as String, a[1] as int);
            files.add(h);
            value = h;
          case 'close':
            final h = a[0] as int;
            if (!files.contains(h)) throw const _NativeError(-1, 3);
            final error = native.close(h);
            // sr_close consumes the native handle on every result except
            // EBUSY (16 on Darwin). Never retry an EINTR/IO close on a stale ID.
            if (error != 16) files.remove(h);
            native.check(error);
          case 'protection':
            value = native.protectionClass(a[0] as int);
          case 'stat':
            value = native.identity(a[0] as int);
          case 'read':
            value = TransferableTypedData.fromList([
              native.read(a[0] as int, a[1] as int),
            ]);
          case 'write':
            native.write(
              a[0] as int,
              (a[1] as TransferableTypedData).materialize().asUint8List(),
            );
          case 'sync':
            native.check(native.sync(a[0] as int));
          case 'syncRoot':
            native.check(native.sync(root));
          case 'range':
            native.check(native.range(a[0] as int, a[1] as int, a[2] as int));
          case 'matches':
            native.matches(root, a[0] as String, a[1] as int);
          case 'mkdir':
          case 'unlink':
            native.pathOp(op, root, a[0] as String);
          case 'rename':
            native.rename(root, a[0] as String, a[1] as String);
          case 'dispose':
            if (files.isNotEmpty) throw const _NativeError(-1, 3);
            final error = native.close(root);
            if (error != 16) receive.close();
            native.check(error);
          default:
            throw StateError('unknown_storage_operation');
        }
        reply?.send([0, value]);
      } on DarwinStorageException catch (error) {
        reply?.send([error.errno, error.kind]);
      } on _NativeError catch (error) {
        reply?.send([error.errno, error.kind]);
      } catch (_) {
        // Malformed requests never become successful IO.
        reply?.send([-1, 3]);
      }
    });
  } catch (error) {
    ready.send(error.toString());
    receive.close();
  }
}

class _NativeError implements Exception {
  const _NativeError(this.errno, this.kind);
  final int errno, kind;
}

class _Native {
  _Native(String? path, {this.worker})
    : lib = path == null
          ? DynamicLibrary.process()
          : DynamicLibrary.open(path) {
    final version = lib.lookupFunction<Uint32 Function(), int Function()>(
      'sr_storage_abi_version',
    )();
    if (version != 1) throw StateError('storage_abi_mismatch');
  }
  final DynamicLibrary lib;
  final int? worker;
  List<int> permits = const [];
  T withPermits<T>(T Function(Pointer<Uint64>, int) body) {
    final out = calloc<Uint64>(permits.isEmpty ? 1 : permits.length);
    try {
      for (var i = 0; i < permits.length; i++) {
        out[i] = permits[i];
      }
      return body(out, permits.length);
    } finally {
      calloc.free(out);
    }
  }

  late final _close = lib
      .lookupFunction<Int32 Function(Uint64), int Function(int)>('sr_close');
  int close(int handle) => worker == null
      ? _close(handle)
      : lib.lookupFunction<
          Int32 Function(Uint64, Uint64),
          int Function(int, int)
        >('sr_io_worker_close')(worker!, handle);
  late final sync = lib
      .lookupFunction<Int32 Function(Uint64), int Function(int)>('sr_sync');
  late final range = lib
      .lookupFunction<
        Int32 Function(Uint64, Uint32, Uint32),
        int Function(int, int, int)
      >('sr_range');
  late final _errorKind = lib
      .lookupFunction<Uint32 Function(Int32), int Function(int)>(
        'sr_error_kind',
      );
  late final health = lib.lookupFunction<Int32 Function(), int Function()>(
    'sr_storage_health',
  );
  void check(int error) {
    if (error == 0) error = health();
    if (error != 0) throw _NativeError(error, _errorKind(error));
  }

  T _path<T>(String path, T Function(Pointer<Uint8>, int) body) {
    // Explicit byte length preserves embedded NUL for C's rejection.
    final bytes = utf8.encode(path);
    final pointer = path.toNativeUtf8();
    try {
      return body(pointer.cast(), bytes.length);
    } finally {
      calloc.free(pointer);
    }
  }

  int root(String path) => _path(path, (p, n) {
    final out = calloc<Uint64>();
    try {
      if (worker != null) {
        check(
          lib.lookupFunction<
            Int32 Function(Uint64, Pointer<Uint8>, Uint64, Pointer<Uint64>),
            int Function(int, Pointer<Uint8>, int, Pointer<Uint64>)
          >('sr_io_worker_root')(worker!, p, n, out),
        );
      } else {
        check(
          lib.lookupFunction<
            Int32 Function(Pointer<Uint8>, Uint64, Pointer<Uint64>),
            int Function(Pointer<Uint8>, int, Pointer<Uint64>)
          >('sr_root_open')(p, n, out),
        );
      }
      return out.value;
    } finally {
      calloc.free(out);
    }
  });
  int open(int root, String path, int purpose) => _path(path, (p, n) {
    final out = calloc<Uint64>();
    try {
      if (worker != null) {
        withPermits((ids, count) {
          check(
            lib.lookupFunction<
              Int32 Function(
                Uint64,
                Uint64,
                Pointer<Uint8>,
                Uint64,
                Uint32,
                Pointer<Uint64>,
                Uint64,
                Pointer<Uint64>,
              ),
              int Function(
                int,
                int,
                Pointer<Uint8>,
                int,
                int,
                Pointer<Uint64>,
                int,
                Pointer<Uint64>,
              )
            >('sr_io_worker_open_permitted')(
              worker!,
              root,
              p,
              n,
              purpose,
              ids,
              count,
              out,
            ),
          );
        });
      } else {
        check(
          lib.lookupFunction<
            Int32 Function(
              Uint64,
              Pointer<Uint8>,
              Uint64,
              Uint32,
              Pointer<Uint64>,
            ),
            int Function(int, Pointer<Uint8>, int, int, Pointer<Uint64>)
          >('sr_open')(root, p, n, purpose, out),
        );
      }
      return out.value;
    } finally {
      calloc.free(out);
    }
  });
  int protectionClass(int handle) {
    final out = calloc<Uint32>();
    try {
      check(
        lib.lookupFunction<
          Int32 Function(Uint64, Pointer<Uint32>),
          int Function(int, Pointer<Uint32>)
        >('sr_protection_class')(handle, out),
      );
      return out.value;
    } finally {
      calloc.free(out);
    }
  }

  List<int> identity(int handle) {
    final out = calloc<_Identity>();
    try {
      check(
        lib.lookupFunction<
          Int32 Function(Uint64, Pointer<_Identity>),
          int Function(int, Pointer<_Identity>)
        >('sr_stat')(handle, out),
      );
      return [out.ref.device, out.ref.inode, out.ref.size, out.ref.links];
    } finally {
      calloc.free(out);
    }
  }

  Uint8List read(int handle, int length) {
    final buffer = calloc<Uint8>(length == 0 ? 1 : length),
        count = calloc<Uint64>();
    try {
      check(
        lib.lookupFunction<
          Int32 Function(Uint64, Pointer<Uint8>, Uint64, Pointer<Uint64>),
          int Function(int, Pointer<Uint8>, int, Pointer<Uint64>)
        >('sr_read')(handle, buffer, length, count),
      );
      return Uint8List.fromList(buffer.asTypedList(count.value));
    } finally {
      calloc.free(buffer);
      calloc.free(count);
    }
  }

  void write(int handle, Uint8List bytes) {
    final buffer = calloc<Uint8>(bytes.isEmpty ? 1 : bytes.length);
    try {
      buffer.asTypedList(bytes.length).setAll(0, bytes);
      check(
        lib.lookupFunction<
          Int32 Function(Uint64, Pointer<Uint8>, Uint64),
          int Function(int, Pointer<Uint8>, int)
        >('sr_write')(handle, buffer, bytes.length),
      );
    } finally {
      calloc.free(buffer);
    }
  }

  void matches(int root, String path, int handle) => _path(path, (p, n) {
    check(
      lib.lookupFunction<
        Int32 Function(Uint64, Pointer<Uint8>, Uint64, Uint64),
        int Function(int, Pointer<Uint8>, int, int)
      >('sr_matches')(root, p, n, handle),
    );
  });
  void pathOp(String op, int root, String path) => _path(path, (p, n) {
    if (worker != null) {
      withPermits((ids, count) {
        check(
          lib.lookupFunction<
            Int32 Function(
              Uint64,
              Uint64,
              Uint32,
              Pointer<Uint8>,
              Uint64,
              Pointer<Uint8>,
              Uint64,
              Pointer<Uint64>,
              Uint64,
            ),
            int Function(
              int,
              int,
              int,
              Pointer<Uint8>,
              int,
              Pointer<Uint8>,
              int,
              Pointer<Uint64>,
              int,
            )
          >('sr_io_worker_path')(
            worker!,
            root,
            op == 'mkdir' ? 1 : 2,
            p,
            n,
            nullptr,
            0,
            ids,
            count,
          ),
        );
      });
      return;
    }
    check(
      lib.lookupFunction<
        Int32 Function(Uint64, Pointer<Uint8>, Uint64),
        int Function(int, Pointer<Uint8>, int)
      >('sr_$op')(root, p, n),
    );
  });
  void rename(int root, String from, String to) => _path(
    from,
    (a, an) => _path(to, (b, bn) {
      if (worker != null) {
        withPermits((ids, count) {
          check(
            lib.lookupFunction<
              Int32 Function(
                Uint64,
                Uint64,
                Uint32,
                Pointer<Uint8>,
                Uint64,
                Pointer<Uint8>,
                Uint64,
                Pointer<Uint64>,
                Uint64,
              ),
              int Function(
                int,
                int,
                int,
                Pointer<Uint8>,
                int,
                Pointer<Uint8>,
                int,
                Pointer<Uint64>,
                int,
              )
            >('sr_io_worker_path')(worker!, root, 3, a, an, b, bn, ids, count),
          );
        });
        return;
      }
      check(
        lib.lookupFunction<
          Int32 Function(
            Uint64,
            Pointer<Uint8>,
            Uint64,
            Pointer<Uint8>,
            Uint64,
          ),
          int Function(int, Pointer<Uint8>, int, Pointer<Uint8>, int)
        >('sr_rename')(root, a, an, b, bn),
      );
    }),
  );
}
