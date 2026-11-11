import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'darwin_database_file_kernel.dart';
import 'darwin_file_io.dart';
import 'darwin_owner_barrier.dart';
import 'database_file_operations.dart';
import 'storage_platform.dart';

/// Product Darwin dispatch. A missing owner implementation is a capability
/// failure, never a fallback to Linux locks or to a successful no-op lease.
final class DarwinStoragePlatform implements StoragePlatform {
  static const environmentChannel = MethodChannel(
    'com.fentanest.app_file_storage/darwin',
  );
  Future<List<_Root>>? _roots;
  final _workers = <String, Future<DarwinFileIo>>{};
  @override
  bool get coordinated => true;

  Future<List<_Root>> _loadRoots() async {
    final environment = await environmentChannel
        .invokeMapMethod<String, Object?>('environment');
    if (environment == null || environment['abi'] != 1) {
      throw StateError('자료 저장 위치를 확인하지 못했어요.');
    }
    final temporary = await getTemporaryDirectory();
    final roots = <_Root>[];
    for (final path in [
      environment['legacyDatabaseRoot'] as String,
      temporary.path,
    ]) {
      final canonical = await Directory(path).resolveSymbolicLinks();
      roots.add(_Root(path, canonical));
    }
    // Application Support can be absent on an existing installation. Obtain
    // it through the OS provider (which owns creation), never move Documents.
    final support = await getApplicationSupportDirectory();
    roots.add(_Root(support.path, await support.resolveSymbolicLinks()));
    return List.unmodifiable(roots);
  }

  Future<(_Root, String)> _resolve(String path) async {
    if (!p.isAbsolute(path) ||
        path.contains('\x00') ||
        p.split(path).any((part) => part == '..' || part == '.')) {
      throw ArgumentError('invalid_file_path');
    }
    final loading = _roots ??= _loadRoots();
    late final List<_Root> roots;
    try {
      roots = await loading;
    } catch (_) {
      if (identical(_roots, loading)) _roots = null;
      rethrow;
    }
    for (final root in roots) {
      for (final spelling in [root.osPath, root.canonical]) {
        if (p.equals(spelling, path)) return (root, root.canonical);
        if (p.isWithin(spelling, path)) {
          return (
            root,
            p.join(root.canonical, p.relative(path, from: spelling)),
          );
        }
      }
    }
    throw StateError('앱의 자료 저장 위치가 아니에요.');
  }

  Future<void> _protectedData() async {
    final environment = await environmentChannel
        .invokeMapMethod<String, Object?>('environment');
    if (environment?['protectedDataAvailable'] != true) {
      throw StateError('기기 잠금을 해제한 뒤 다시 시도해 주세요.');
    }
  }

  Future<T> admitted<T>(Future<T> Function() operation) async {
    final environment = await environmentChannel
        .invokeMapMethod<String, Object?>('environment');
    if (environment?['protectedDataAvailable'] != true) {
      throw StateError('기기 잠금을 해제한 뒤 다시 시도해 주세요.');
    }
    final owner = environment?['owner'];
    if (owner is! String || !RegExp(r'^[0-9a-f]{16}$').hasMatch(owner)) {
      throw StateError('자료 저장 연결을 확인하지 못했어요.');
    }
    // Hex parsing preserves the complete native uint64 bit pattern in Dart's
    // signed int representation. Only short C registry calls occur here.
    return DarwinOwnerBarrier(int.parse('0x$owner')).run(operation);
  }

  @override
  Future<dynamic> invoke(String method, Map<String, Object?> arguments) async {
    await _protectedData();
    if (method == 'dbResolve') {
      final (_, path) = await _resolve(arguments['path'] as String);
      final name = p.basename(path), index = p.basename(path).indexOf('.db.');
      final resolved = ResolvedFamily(
        path,
        index < 0
            ? path
            : p.join(p.dirname(path), name.substring(0, index + 3)),
      );
      return {'path': resolved.path, 'family': resolved.family};
    }
    if (method == 'dbIdentity') return identity(arguments['path'] as String);
    if (method == 'dbValidateFile') {
      final (_, path) = await _resolve(arguments['path'] as String);
      // Reading immutable snapshots is permitted; mutable file admission must
      // be tied to the C exchange token before the driver can create anything.
      if (arguments['read'] == true) return path;
    }
    // S1b implements owner registration/lease/recovery here. Do not claim that
    // a lifecycle observation, Dart mutex, or absent channel is an admission.
    throw UnsupportedError('iOS 자료 저장 연결이 아직 준비되지 않았어요.');
  }

  @override
  void listen(Future<void> Function(String) onDrain) {
    // No engine registration is claimed until the native admission/barrier
    // implementation exists. All coordinated opens above remain refused.
  }
  @override
  int acquire(String path, int range, bool shared) =>
      throw UnsupportedError('native_coordinator_required');
  @override
  void check(int token) =>
      throw UnsupportedError('native_coordinator_required');
  @override
  void release(int token) =>
      throw UnsupportedError('native_coordinator_required');

  Future<DarwinFileIo> _worker(_Root root) async {
    final loading = _workers.putIfAbsent(
      root.canonical,
      () => DarwinFileIo.openRoot(root.canonical),
    );
    try {
      return await loading;
    } catch (_) {
      if (identical(_workers[root.canonical], loading)) {
        _workers.remove(root.canonical);
      }
      rethrow;
    }
  }

  @override
  Future<String> identity(String path) => admitted(() async {
    await _protectedData();
    final (root, canonical) = await _resolve(path);
    final io = await _worker(root);
    final relative = p.relative(canonical, from: root.canonical);
    final h = await io.open(relative, DarwinFileIo.readOnly);
    try {
      final identity = await io.identity(h);
      await io.matches(relative, h);
      return '${identity.device}:${identity.inode}';
    } finally {
      await io.close(h);
    }
  });

  @override
  Future<DatabaseFileOperations> kernel({
    required Future<File> Function(String path, {bool read}) path,
    required FutureOr<void> Function(String point, String path) fault,
    required Future<void> Function(Directory) recursiveRemove,
  }) async => _DarwinFiles(this, path, fault);
}

final class _Root {
  const _Root(this.osPath, this.canonical);
  final String osPath, canonical;
}

/// Route only after facade validation. Both participants must belong to one
/// pinned private root; cross-root import snapshots need a separate checked-copy
/// operation, not an unchecked File.open fallback.
final class _DarwinFiles implements DatabaseFileOperations {
  _DarwinFiles(this.platform, this.validate, this.fault);
  final DarwinStoragePlatform platform;
  final Future<File> Function(String path, {bool read}) validate;
  final FutureOr<void> Function(String point, String path) fault;

  Future<(DarwinDatabaseFileKernel, File)> _one(
    String path, {
    bool read = false,
  }) async {
    final checked = await validate(path, read: read);
    final (root, canonical) = await platform._resolve(checked.path);
    return (
      DarwinDatabaseFileKernel(
        root: root.canonical,
        files: await platform._worker(root),
        admit: (path, {required read}) async {
          await validate(path, read: read);
        },
        fault: fault,
      ),
      File(canonical),
    );
  }

  Future<(DarwinDatabaseFileKernel, File, File)> _two(
    File source,
    File target,
  ) async {
    final (kernel, to) = await _one(target.path);
    final from = await validate(source.path, read: true);
    final (root, canonical) = await platform._resolve(from.path);
    if (root.canonical != kernel.root) {
      throw UnsupportedError('checked_cross_root_copy_required');
    }
    return (kernel, File(canonical), to);
  }

  @override
  Future<void> sync(File file) => platform.admitted(() async {
    final (k, f) = await _one(file.path, read: true);
    await k.sync(f);
  });

  @override
  Future<void> ensureDirectory(Directory directory) =>
      platform.admitted(() async {
        final (k, f) = await _one(directory.path);
        await k.ensureDirectory(Directory(f.path));
      });

  @override
  Future<void> remove(FileSystemEntity entity, {bool recursive = false}) =>
      platform.admitted(() async {
        final (k, f) = await _one(entity.path);
        await k.remove(f, recursive: recursive);
      });

  @override
  Future<void> removeFamily(String path) => platform.admitted(() async {
    final (k, f) = await _one(path);
    await k.removeFamily(f.path);
  });

  @override
  Future<void> rename(File source, File target) => platform.admitted(() async {
    final (k, from, to) = await _two(source, target);
    await k.rename(from, to);
  });

  @override
  Future<String> hash(File file) => platform.admitted(() async {
    final (k, f) = await _one(file.path, read: true);
    return k.hash(f);
  });

  @override
  Future<void> copy(
    File source,
    File target, {
    bool replace = true,
    String? stagingPath,
  }) => platform.admitted(() async {
    final (k, from, to) = await _two(source, target);
    final stage = stagingPath == null
        ? null
        : (await platform._resolve(stagingPath)).$2;
    await k.copy(from, to, replace: replace, stagingPath: stage);
  });

  @override
  Future<void> writeBytes(File file, List<int> bytes) =>
      platform.admitted(() async {
        final (k, f) = await _one(file.path);
        await k.writeBytes(f, bytes);
      });

  @override
  Future<void> writeJournal(File file, Map<String, Object?> value) =>
      platform.admitted(() async {
        final (k, f) = await _one(file.path);
        await k.writeJournal(f, value);
      });

  @override
  Future<void> removeSidecars(String path) => platform.admitted(() async {
    final (k, f) = await _one(path);
    await k.removeSidecars(f.path);
  });

  @override
  Future<void> atomicPublish(File prepared, File target) =>
      platform.admitted(() async {
        final (k, from, to) = await _two(prepared, target);
        await k.atomicPublish(from, to);
      });
}
