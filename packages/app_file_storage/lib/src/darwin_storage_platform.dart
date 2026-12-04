import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' show IsolateNameServer;

import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'darwin_database_file_kernel.dart';
import 'darwin_file_io.dart';
import 'darwin_owner_barrier.dart';
import 'darwin_worker_observer.dart';
import 'darwin_tree_scope.dart';
import 'database_file_operations.dart';
import 'storage_platform.dart';
import 'database_quarantine.dart';

part 'darwin_private_files.dart';

/// Product Darwin dispatch. A missing owner implementation is a capability
/// failure, never a fallback to Linux locks or to a successful no-op lease.
final class DarwinStoragePlatform implements StoragePlatform {
  DarwinStoragePlatform() : _hostLibraryPath = null;

  @visibleForTesting
  DarwinStoragePlatform.forMacHostTest(this._hostLibraryPath);

  final String? _hostLibraryPath;

  static const environmentChannel = MethodChannel(
    'com.fentanest.app_file_storage/darwin',
  );
  DarwinPrivateFiles get privateFiles => DarwinPrivateFiles(this);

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
      Directory.systemTemp.path,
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
    await _drainRegistration;
    if (_drainRegistrationFailure != null) {
      throw StateError('database_drain_failed:$_drainRegistrationFailure');
    }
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

  final _tokens = <String, (_Root, String)>{};
  ReceivePort? _drainPort;
  Future<void>? _drainRegistration;
  // Only a missing drain endpoint makes admission unsafe for this isolate.
  // Handler errors keep their existing connection/lease ownership; report them
  // and allow a later drain to close it without restarting the engine.
  Object? _drainRegistrationFailure;

  void _drainFailed(Object error, StackTrace stack) {
    FlutterError.reportError(
      FlutterErrorDetails(
        exception: error,
        stack: stack,
        library: 'app_file_storage',
        context: ErrorDescription('database drain failed'),
      ),
    );
  }

  Future<void> Function(String)? _onDrain;

  String _family(String path) {
    final name = p.basename(path);
    final match = RegExp(
      r'^(.+?\.db)(?:[.].*|-(?:wal|shm|journal)(?:[.].*)?)?$',
    ).firstMatch(name);
    return match == null ? path : p.join(p.dirname(path), match[1]!);
  }

  bool _isRebuildBackupFamily(String family) =>
      RegExp(r'^pre-rebuild-.+\.db$').hasMatch(p.basename(family)) &&
      p.basename(p.dirname(family)) == 'backups';

  Future<int> _owner() async {
    final environment = await environmentChannel
        .invokeMapMethod<String, Object?>('environment');
    final owner = environment?['owner'];
    if (owner is! String || !RegExp(r'^[0-9a-f]{16}$').hasMatch(owner)) {
      throw StateError('storage_owner_missing');
    }
    final id = int.parse('0x$owner');
    await DarwinFileWorkerObserver.watchOwner(id);
    return id;
  }

  String _ownerName(int owner) =>
      ((owner >> 32) & 0xffffffff).toRadixString(16).padLeft(8, '0') +
      (owner & 0xffffffff).toRadixString(16).padLeft(8, '0');

  Future<Object?> _coordinate(
    _Root root,
    int owner,
    String method,
    Map<String, Object?> args,
  ) async {
    try {
      return await (await _worker(root)).coordinate(owner, method, args);
    } on DarwinStorageException catch (error) {
      // EACCES means lock contention only for coordinator range acquisition.
      // File permission/protection failures are never translated to Busy.
      if (error.kind == 1) {
        throw PlatformException(code: 'DATABASE_BUSY', message: '자료를 사용 중이에요.');
      }
      rethrow;
    }
  }

  Future<Map> _snapshot(_Root root, int owner) async =>
      (await _coordinate(root, owner, 'snapshot', {}))! as Map;

  static const _connectionLockSuffix = '.file-storage-connection.lock';

  String _connectionLock(_Root root, String family) =>
      p.relative('$family$_connectionLockSuffix', from: root.canonical);

  Future<List<Map>> _rows(_Root root, String family, int owner) async {
    final identity = await (await _worker(root)).rootIdentity();
    final lock = _connectionLock(root, family);
    return ((await _snapshot(root, owner))['rows'] as List)
        .cast<Map>()
        .where(
          (r) =>
              r['rootDevice'] == identity[0] &&
              r['rootInode'] == identity[1] &&
              r['path'] == lock,
        )
        .toList();
  }

  Future<void> _checkedPath(
    _Root root,
    String path, {
    bool missing = false,
    bool directory = false,
  }) async {
    final io = await _worker(root);
    final relative = p.relative(path, from: root.canonical);
    if (relative == '.') throw StateError('database_root_operation');
    final parent = p.dirname(relative);
    if (parent != '.') {
      var current = '';
      for (final part in p.split(parent)) {
        current = current.isEmpty ? part : '$current/$part';
        try {
          final h = await io.open(current, DarwinFileIo.directory);
          await io.close(h);
        } on DarwinStorageException catch (error) {
          if (missing && error.errno == 2) return;
          rethrow;
        }
      }
    }
    try {
      final h = await io.open(
        relative,
        directory ? DarwinFileIo.directory : DarwinFileIo.readOnly,
      );
      try {
        if (!directory) await io.matches(relative, h);
      } finally {
        await io.close(h);
      }
    } on DarwinStorageException catch (e) {
      if (!missing || e.errno != 2) rethrow;
    }
  }

  Future<void> _prepareBackupDirectory(_Root root, String directory) async {
    try {
      await _checkedPath(root, directory, directory: true);
      return;
    } on DarwinStorageException catch (error) {
      if (error.errno != 2) rethrow;
    }
    // The per-run lock itself needs this parent. Only this fixed directory is
    // created before acquiring the exchange; all snapshot files need the lease.
    final io = await _worker(root);
    try {
      await io.mkdir(p.relative(directory, from: root.canonical));
    } on DarwinStorageException catch (error) {
      if (error.errno != 17) rethrow; // A concurrent drain created the parent.
      await _checkedPath(root, directory, directory: true);
    }
  }

  Future<Uint8List> readBytes(String path) => admitted(() async {
    final (root, canonical) = await _resolve(path);
    final io = await _worker(root),
        relative = p.relative(canonical, from: root.canonical);
    final h = await io.open(relative, DarwinFileIo.readOnly);
    try {
      final before = await io.identity(h), bytes = BytesBuilder(copy: false);
      while (true) {
        final chunk = await io.read(h);
        if (chunk.isEmpty) break;
        bytes.add(chunk);
      }
      final after = await io.identity(h);
      await io.matches(relative, h);
      if (before.size != after.size || bytes.length != before.size) {
        throw StateError('checked_read_changed');
      }
      return bytes.takeBytes();
    } finally {
      await io.close(h);
    }
  });

  /// Read-only preflight for a SQL-built private snapshot. This grants no
  /// file mutation permit: the subsequent SQLite open independently acquires
  /// the owner/helper reservation and connection/activity leases.
  Future<void> validateSqliteTarget(String path) => admitted(() async {
    final (root, canonical) = await _resolve(path);
    if (p.equals(root.canonical, canonical)) {
      throw StateError('database_root_operation');
    }
    await _checkedPath(root, canonical, missing: true);
  });

  /// A prepared input is a closed immutable file, not a mutation of the live
  /// destination. Inspect sidecars through checked read FDs without granting
  /// it the destination exchange's file-write authority.
  Future<void> requireStandalone(String path) => admitted(() async {
    final (root, canonical) = await _resolve(path);
    final rows = await _rows(root, _family(canonical), await _owner());
    if (rows.any((row) => row['kind'] == 1 || row['kind'] == 7)) {
      throw StateError('database_input_still_open');
    }
    final io = await _worker(root);
    for (final suffix in ['-wal', '-shm', '-journal']) {
      final relative = p.relative(canonical + suffix, from: root.canonical);
      int handle;
      try {
        handle = await io.open(relative, DarwinFileIo.readOnly);
      } on DarwinStorageException catch (error) {
        if (error.errno == 2) continue;
        rethrow;
      }
      try {
        if ((await io.identity(handle)).size != 0) {
          throw StateError('자료 저장이 끝난 뒤 다시 시도해 주세요.');
        }
        await io.matches(relative, handle);
      } finally {
        await io.close(handle);
      }
    }
  });

  Future<Directory> createTemporary(
    Directory parent,
    String prefix, {
    required bool database,
  }) => admitted(() async {
    final (root, canonical) = await _resolve(parent.absolute.path);
    final relative = p.equals(root.canonical, canonical)
        ? ''
        : p.relative(canonical, from: root.canonical);
    final created =
        await _coordinate(root, await _owner(), 'treeCreate', {
              'parent': relative,
              'prefix': prefix,
              'database': database,
            })
            as String;
    return Directory(p.join(root.canonical, created));
  });

  Future<T> _treeOperation<T>(
    String path,
    int mode,
    Future<T> Function(_Root root, String path, int owner, int permit) body,
  ) async {
    final (root, canonical) = await _resolve(path);
    if (p.equals(root.canonical, canonical)) {
      throw StateError('storage_root_operation');
    }
    final owner = await _owner();
    final permit =
        await _coordinate(root, owner, 'treeBegin', {
              'path': p.relative(canonical, from: root.canonical),
              'mode': mode,
              'held': darwinTreePermits,
            })
            as int;
    try {
      return await withDarwinTreePermit(
        permit,
        () => body(root, canonical, owner, permit),
      );
    } finally {
      await _coordinate(root, owner, 'treeEnd', {'permit': permit});
    }
  }

  Future<void> removeOwnedTree(String path) => admitted(
    () => _treeOperation(path, 2, (root, canonical, owner, permit) async {
      await _coordinate(root, owner, 'treeRemove', {
        'path': p.relative(canonical, from: root.canonical),
        'permit': permit,
      });
    }),
  );

  Future<T> databaseMutation<T>(
    String path,
    Future<void> Function() validate,
    Future<T> Function() body,
  ) async {
    try {
      await validate();
    } on StateError catch (error) {
      if (error.message != 'database_exchange_required') rethrow;
      return _treeOperation(path, 1, (_, _, _, permit) async {
        if (permit == 0) throw StateError('database_exchange_required');
        await validate();
        return body();
      });
    }
    return body();
  }

  Future<void> _firstCreation(String family) async {
    if (await File(family).exists()) return;
    final base = p.basename(family),
        allowed = <String>{'$family.file-storage-connection.lock'};
    final entries = await File(family).parent.list(followLinks: false).toList();
    // beforeOpen already validated every v1 manifest and archive's size/hash.
    // Only those exact archive destinations can justify an intentionally empty
    // family. An orphan backup/staging/unknown record is never a fresh DB.
    for (final entry in entries) {
      final name = p.basename(entry.path);
      if (name.startsWith('$base.quarantine-') &&
          name.endsWith('.manifest.json.complete')) {
        final data =
            jsonDecode(utf8.decode(await readBytes(entry.path))) as Map;
        allowed.add(entry.path);
        for (final item in (data['files'] as List).cast<Map>()) {
          if (item['was_present'] == true) {
            allowed.add(item['destination'] as String);
          }
        }
      }
    }
    for (final entry in entries) {
      final name = p.basename(entry.path);
      if ((name.startsWith('$base.') ||
              ['-wal', '-shm', '-journal'].any(
                (suffix) =>
                    name == base + suffix || name.startsWith('$base$suffix.'),
              )) &&
          !allowed.contains(entry.path)) {
        throw StateError('database_first_creation_unproven');
      }
    }
  }

  Future<String> _sqliteTarget(
    _Root root,
    String family,
    Map<String, Object?> args,
  ) async {
    final path = args['sqlitePath'];
    if (path == null) return family;
    final (actualRoot, canonical) = await _resolve(path as String);
    if (actualRoot.canonical != root.canonical ||
        _family(canonical) != family) {
      throw StateError('sqlite_family_scope');
    }
    return canonical;
  }

  Future<void> _startup(
    _Root root,
    String family,
    int owner,
    String token, {
    bool recover = false,
    String? sqlitePath,
  }) async {
    final target = sqlitePath ?? family;
    Future<bool> proof() async {
      await _coordinate(root, owner, 'dbCheck', {'token': token});
      return true;
    }

    await _checkedPath(root, target, missing: true);
    for (final suffix in ['-wal', '-shm', '-journal']) {
      await _checkedPath(root, target + suffix, missing: true);
    }
    // Exchange bytes must be recovered by LocalDatabaseExchange, never by
    // SQLite silently creating a new main file while a winning copy exists.
    if (!recover) {
      for (final member in {family, target}) {
        for (final suffix in ['.exchange.json', '.exchange.json.tmp']) {
          if (await File(member + suffix).exists()) {
            throw StateError('exchange_recovery_required');
          }
        }
      }
    }
    if (target != family) {
      await DatabaseQuarantine.beforeOpen(
        family,
        owner: proof,
        recover: recover,
      );
    }
    await DatabaseQuarantine.beforeOpen(target, owner: proof, recover: recover);
    await _firstCreation(target);
    final base = p.basename(target);
    for (final entry in await File(
      target,
    ).parent.list(followLinks: false).toList()) {
      if (p.basename(entry.path).startsWith('$base.quarantine-') &&
          entry.path.endsWith('.manifest.json.complete')) {
        // A previous archive rename may have completed before parent sync failed.
        final io = await _worker(root);
        final relative = p.relative(entry.path, from: root.canonical);
        final h = await io.open(relative, DarwinFileIo.readOnly);
        try {
          await io.sync(h);
          await io.matches(relative, h);
        } finally {
          await io.close(h);
        }
        final parent = p.dirname(relative);
        if (parent == '.') {
          await io.syncRoot();
        } else {
          final d = await io.open(parent, DarwinFileIo.directory);
          try {
            await io.sync(d);
          } finally {
            await io.close(d);
          }
        }
      }
    }
  }

  @override
  Future<dynamic> invoke(
    String method,
    Map<String, Object?> arguments,
  ) => admitted(() async {
    final owner = await _owner();
    if (method == 'dbOwner') return _ownerName(owner);
    if (method == 'dbIdentity') return identity(arguments['path']! as String);
    if (method == 'dbResolve') {
      final (root, path) = await _resolve(arguments['path']! as String);
      var family = _family(path);
      // `backups/` has no static family. While a rebuild destination is
      // exchanged, its live lease is the only writer of that directory.
      if (family == path && p.basename(path) == 'backups') {
        final identity = await (await _worker(root)).rootIdentity();
        final active = ((await _snapshot(root, owner))['rows'] as List)
            .cast<Map>()
            .where(
              (row) =>
                  row['kind'] == 3 &&
                  row['state'] == 0 &&
                  row['owner'] == _ownerName(owner) &&
                  row['rootDevice'] == identity[0] &&
                  row['rootInode'] == identity[1],
            )
            .map((row) => row['path'] as String)
            .where((lock) => lock.endsWith(_connectionLockSuffix))
            .map(
              (lock) => p.join(
                root.canonical,
                lock.substring(0, lock.length - _connectionLockSuffix.length),
              ),
            )
            .where((family) => p.dirname(family) == path)
            .where(_isRebuildBackupFamily)
            .toSet();
        if (active.length == 1) {
          family = active.single;
        }
      }
      return {'path': path, 'family': family};
    }
    late final _Root root;
    late final String family;
    String? canonical;
    if (arguments['path'] case final String path) {
      final resolved = await _resolve(path);
      root = resolved.$1;
      canonical = resolved.$2;
      family = _family(canonical);
    } else if (arguments['token'] case final String token) {
      final context = _tokens[token];
      if (context == null) throw StateError('database_lease_missing');
      root = context.$1;
      family = context.$2;
    } else {
      root = (await (_roots ??= _loadRoots())).first;
      family = '';
    }
    if (method == 'dbReferencedHosts') {
      final snapshot = await _snapshot(root, owner);
      return {
        'hosts': (snapshot['rows'] as List)
            .cast<Map>()
            .map((r) => r['host'] as String)
            .where((h) => h.isNotEmpty)
            .toSet()
            .toList(),
        'detaching': snapshot['detaching'],
        'claims': snapshot['claims'],
      };
    }
    if (method == 'dbValidateFile') {
      final path = canonical!;
      if (arguments['read'] == true) {
        await _checkedPath(root, path);
        return path;
      }
      if (p.equals(path, root.canonical)) {
        throw StateError('database_root_operation');
      }
      final token = arguments['token'];
      final context = token is String ? _tokens[token] : null;
      Future<String> ownedPermit() async {
        if (darwinTreePermits.isEmpty) {
          throw StateError('database_exchange_required');
        }
        await _coordinate(root, owner, 'treeCheck', {
          'path': p.relative(path, from: root.canonical),
          'held': darwinTreePermits,
          'private': false,
        });
        await _checkedPath(root, path, missing: true);
        return path;
      }

      if (context == null) return ownedPermit();
      final scopeFamily = context.$2;
      final rows = await _rows(context.$1, scopeFamily, owner);
      if (!rows.any(
        (r) =>
            r['id'] == token &&
            r['owner'] == _ownerName(owner) &&
            r['kind'] == 3,
      )) {
        throw StateError('database_exchange_required');
      }
      await _coordinate(context.$1, owner, 'dbCheck', {'token': token});
      final relative = p.relative(path, from: p.dirname(scopeFamily));
      final base = p.basename(scopeFamily);
      final own =
          relative == base ||
          relative.startsWith('$base.') ||
          [
            '-wal',
            '-shm',
            '-journal',
          ].any((s) => relative == base + s || relative.startsWith('$base$s.'));
      // A destination backup family owns its folder and its own file/temporaries;
      // another run's backup and the personal DB body are outside that scope.
      final backupDirectory =
          _isRebuildBackupFamily(scopeFamily) &&
          p.equals(path, p.dirname(scopeFamily));
      if (!own && !backupDirectory) {
        return ownedPermit();
      }
      await _checkedPath(root, path, missing: true, directory: backupDirectory);
      return path;
    }
    if (family.isEmpty && !{'dbReclaimDone'}.contains(method)) {
      throw StateError('database_scope');
    }
    final args = <String, Object?>{
      ...arguments,
      if (family.isNotEmpty) 'lock': _connectionLock(root, family),
    };
    if (method == 'dbDetachedOwners') {
      final rows = await _rows(root, family, owner);
      final grouped = <String, List<Map>>{};
      for (final r in rows.where((r) => r['state'] == 2)) {
        grouped.putIfAbsent(r['owner'] as String, () => []).add(r);
      }
      return [
        for (final entry in grouped.entries) _detached(entry.key, entry.value),
      ];
    }
    if (method == 'dbCheckExclusiveOpen') {
      final rows = await _rows(root, family, owner);
      if (!rows.any(
        (r) =>
            r['id'] == args['token'] &&
            r['owner'] == _ownerName(owner) &&
            r['kind'] == 3,
      )) {
        throw StateError('database_exchange_required');
      }
      await _startup(
        root,
        family,
        owner,
        args['token']! as String,
        recover: true,
        sqlitePath: await _sqliteTarget(root, family, arguments),
      );
      return null;
    }
    if (method == 'dbConnect' &&
        arguments['role'] != 'activity' &&
        arguments['hostId'] == null) {
      throw UnsupportedError('ios_owner_helper_required');
    }
    if (method == 'dbDrain' &&
        _isRebuildBackupFamily(family) &&
        p.dirname(p.dirname(family)) == root.canonical) {
      await _prepareBackupDirectory(root, p.dirname(family));
    }
    final result = await _coordinate(root, owner, method, args);
    if ({
      'dbConnect',
      'dbDrain',
      'dbExchange',
      'dbWrite',
      'dbBorrow',
    }.contains(method)) {
      _tokens[result! as String] = (root, family);
    }
    if (method == 'dbConnect') {
      try {
        await _startup(
          root,
          family,
          owner,
          result! as String,
          sqlitePath: await _sqliteTarget(root, family, arguments),
        );
      } catch (_) {
        await _coordinate(root, owner, 'dbRelease', {'token': result});
        rethrow;
      }
    }
    if (method == 'dbExchangeAdopt') {
      for (final token in (result! as Map).values) {
        _tokens[token as String] = (root, family);
      }
    }
    if (method == 'dbDrain') {
      final rows = await _rows(root, family, owner);
      final owners = rows
          .where((r) => r['state'] == 0 && (r['kind'] == 1 || r['kind'] == 7))
          .map((r) => r['owner'] as String)
          .toSet();
      for (final target in owners) {
        IsolateNameServer.lookupPortByName(
          'sr.storage.drain.$target',
        )?.send(family);
      }
    }
    return result;
  });

  Map<String, Object?> _detached(String owner, List<Map> rows) {
    final connections = rows
        .where((r) => r['kind'] == 1 || r['kind'] == 7)
        .toList();
    List<Map<String, Object>> resources(Set<int> roles) => [
      for (final r in connections.where(
        (r) => roles.contains(r['role']) && (r['host'] as String).isNotEmpty,
      ))
        {'host': r['host'] as String, 'id': r['resource'] as int},
    ];
    final unproven = connections
        .where((r) => ![1, 2, 3, 4].contains(r['role']))
        .toList();
    final exchange = rows.any((r) => r['kind'] == 3);
    return {
      'owner': owner,
      'handles': resources({1}),
      'workers': resources({3}),
      'reservations': resources({2, 4}),
      'exchange': exchange,
      'drainOnly': !exchange && rows.any((r) => r['kind'] == 2),
      'borrowed': rows.where((r) => r['kind'] == 7).length,
      'remaining': {
        'activity': unproven.where((r) => r['role'] == 3).length,
        'open_in_flight': unproven.length,
        'exchange': rows.where((r) => r['kind'] == 2 || r['kind'] == 3).length,
        'other': 0,
      },
      'provable': connections.isNotEmpty && unproven.isEmpty && !exchange,
    };
  }

  @override
  void listen(Future<void> Function(String) onDrain) {
    _onDrain = onDrain;
    if (_drainPort != null) return;
    final port = ReceivePort();
    _drainPort = port;
    port.listen((dynamic path) {
      if (path is String) {
        unawaited(
          Future<void>.sync(() async {
            await _onDrain?.call(path);
          }).catchError(_drainFailed),
        );
      }
    });
    _drainRegistration = _owner()
        .then((owner) {
          if (!IsolateNameServer.registerPortWithName(
            port.sendPort,
            'sr.storage.drain.${_ownerName(owner)}',
          )) {
            port.close();
            _drainPort = null;
            throw StateError('database_drain_registration');
          }
        })
        .catchError((Object error, StackTrace stack) {
          port.close();
          _drainPort = null;
          _drainRegistrationFailure = error;
          _drainFailed(error, stack);
        });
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
      () async => DarwinFileIo.openRoot(
        root.canonical,
        owner: await _owner(),
        hostLibraryPath: _hostLibraryPath,
      ),
    );
    try {
      final io = await loading;
      if (io.isClosed) {
        await io.waitForExitReceipt();
        if (identical(_workers[root.canonical], loading)) {
          _workers.remove(root.canonical);
        }
        return await _worker(root);
      }
      return io;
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
          if (!read &&
              p.isWithin(path, canonical) &&
              (p.equals(path, root.canonical) ||
                  p.isWithin(root.canonical, path))) {
            // The kernel ensures/syncs parents of an already authorized target.
            // Recheck that target's exchange authority; C still no-follows
            // every directory component. This grants no unrelated file access.
            await validate(checked.path);
          } else {
            await validate(path, read: read);
          }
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

  Future<T> _mutate<T>(String path, Future<T> Function() body) =>
      platform.admitted(
        () => platform.databaseMutation(path, () async {
          await validate(path);
        }, body),
      );

  @override
  Future<void> ensureDirectory(Directory directory) =>
      _mutate(directory.path, () async {
        final (k, f) = await _one(directory.path);
        await k.ensureDirectory(Directory(f.path));
      });

  @override
  Future<void> remove(FileSystemEntity entity, {bool recursive = false}) =>
      recursive
      ? platform.removeOwnedTree(entity.path)
      : _mutate(entity.path, () async {
          final (k, f) = await _one(entity.path);
          await k.remove(f);
        });

  @override
  Future<void> removeFamily(String path) => _mutate(path, () async {
    final (k, f) = await _one(path);
    await k.removeFamily(f.path);
  });

  @override
  Future<void> rename(File source, File target) =>
      _mutate(target.path, () async {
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
  }) => _mutate(target.path, () async {
    final (k, to) = await _one(target.path);
    final (sourceKernel, from) = await _one(source.path, read: true);
    final stage = stagingPath == null
        ? null
        : (await platform._resolve(stagingPath)).$2;
    await k.copyFrom(
      sourceKernel,
      from,
      to,
      replace: replace,
      stagingPath: stage,
    );
  });

  @override
  Future<void> writeBytes(File file, List<int> bytes) =>
      _mutate(file.path, () async {
        final (k, f) = await _one(file.path);
        await k.writeBytes(f, bytes);
      });

  @override
  Future<void> writeJournal(File file, Map<String, Object?> value) =>
      _mutate(file.path, () async {
        final (k, f) = await _one(file.path);
        await k.writeJournal(f, value);
      });

  @override
  Future<void> removeSidecars(String path) => _mutate(path, () async {
    final (k, f) = await _one(path);
    await k.removeSidecars(f.path);
  });

  @override
  Future<void> atomicPublish(File prepared, File target) =>
      _mutate(target.path, () async {
        final (k, from, to) = await _two(prepared, target);
        await k.atomicPublish(from, to);
      });
}
