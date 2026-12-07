// A single source of truth for the Android `DatabaseBridge.kt` file rules used
// by host tests (`DatabaseStorage.debugNativeBridge = true`).
//
// The product bridge validates every non-read write below `databases/` against
// the active Exchange lease (DatabaseBridge.kt `dbValidateFile`). Keeping that
// judgment in one place stops individual tests from re-implementing (and
// disagreeing about) the rule. It also models `dbExchange` failing while a
// Connection lease is still open, so a leaked staging handle is caught the same
// way the device catches it.
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:safetyreport/services/file_storage.dart';

/// Lets a test inject one `dbValidateFile` failure (the arguments are the call
/// arguments, including `token`/`read`). Return null to let the call pass.
typedef ValidateFileHook =
    PlatformException? Function(Map<String, Object?> arguments);

enum _FakeTokenKind { connection, drain, exchange, write, borrow }

class _FakeToken {
  _FakeToken(this.id, this.family, this.kind);
  final String id;
  final String family;
  final _FakeTokenKind kind;
}

class AndroidDatabaseBridgeFake {
  AndroidDatabaseBridgeFake({
    required String dbRoot,
    Set<String>? privateRoots,
    this.owner = 'test-owner',
  }) : dbRoot = p.normalize(p.absolute(dbRoot)),
       privateRoots = {
         p.normalize(p.absolute(dbRoot)),
         ...?privateRoots?.map((r) => p.normalize(p.absolute(r))),
       };

  final String dbRoot;
  final Set<String> privateRoots;
  final String owner;

  final Map<String, _FakeToken> _tokens = {};
  int _sequence = 0;

  /// Every `dbValidateFile` call, with the token and whether it was an active
  /// Exchange lease at the moment of the call.
  final List<Map<String, Object?>> validateCalls = [];

  /// Every method name the product bridge called, in order.
  final List<String> methods = [];

  ValidateFileHook? onValidateFile;

  bool _installed = false;

  static const _personalNames = {
    'standalone_reports.db',
    'standalone_reports_demo.db',
  };

  void install() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(DatabaseStorage.channel, _handle);
    _installed = true;
  }

  void uninstall() {
    if (!_installed) return;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(DatabaseStorage.channel, null);
    _installed = false;
  }

  void resetTokens() {
    _tokens.clear();
  }

  /// The `family` the real bridge resolves for [raw] (`DatabaseBridge.family`).
  String familyFor(String raw) {
    final path = p.normalize(p.absolute(raw));
    for (final name in _personalNames) {
      final base = p.join(dbRoot, name);
      if (path == base || path.startsWith('$base.')) return base;
      for (final suffix in const ['-wal', '-shm', '-journal']) {
        if (path == '$base$suffix' || path.startsWith('$base$suffix.')) {
          return base;
        }
      }
    }
    final backups = p.join(dbRoot, 'backups');
    if (p.dirname(path) == backups) {
      final match = RegExp(
        r'^(pre-rebuild-.+?\.db)(?:[.].*|-(?:wal|shm|journal)(?:[.].*)?)?$',
      ).firstMatch(p.basename(path));
      if (match != null) return p.join(backups, match.group(1)!);
    }
    if (path == backups) {
      final active = _tokens.values
          .where(
            (t) =>
                t.kind == _FakeTokenKind.exchange &&
                p.dirname(t.family) == backups &&
                p.basename(t.family).startsWith('pre-rebuild-'),
          )
          .map((t) => t.family)
          .toSet();
      if (active.length == 1) return active.single;
    }
    return '';
  }

  bool _insideDbRoot(String path) =>
      path == dbRoot || p.isWithin(dbRoot, path);

  bool _isExchange(String? token) =>
      token != null && _tokens[token]?.kind == _FakeTokenKind.exchange;

  String _issue(String family, _FakeTokenKind kind) {
    final id = 'token-${_sequence++}';
    _tokens[id] = _FakeToken(id, family, kind);
    return id;
  }

  PlatformException _leaseMissing(String method) => PlatformException(
    code: 'FILE_STORAGE',
    message: '파일을 저장하지 못했어요.',
    details: {
      'method': method,
      'error': 'java.lang.IllegalStateException',
    },
  );

  PlatformException _scopeViolation(String method) => PlatformException(
    code: 'FILE_STORAGE',
    message: '파일을 저장하지 못했어요.',
    details: {
      'method': method,
      'error': 'java.lang.IllegalArgumentException',
    },
  );

  PlatformException _busy(String method) => PlatformException(
    code: 'DATABASE_BUSY',
    message: '파일을 저장하지 못했어요.',
    details: {'method': method, 'range': 'exchange'},
  );

  /// `DatabaseBridge.kt` `dbValidateFile` (241-287, 349, 488-505).
  String validateFile(Map<String, Object?> args) {
    final raw = args['path']! as String;
    final path = p.normalize(p.absolute(raw));
    final read = args['read'] == true;
    final token = args['token'] as String?;
    validateCalls.add({
      ...args,
      'exchange': _isExchange(token),
    });
    final hook = onValidateFile;
    if (hook != null) {
      final injected = hook({...args});
      if (injected != null) throw injected;
    }
    if (path.contains('\x00')) throw ArgumentError('invalid_path');
    // Kotlin `DatabaseBridge.kt`: `if (args["read"] == true)
    // requested.canonicalFile.also { require(it.isFile) }` runs before any root
    // scope check, so a read of a missing file or a directory fails even when the
    // path is outside `dbRoot`.
    if (read) {
      if (FileSystemEntity.typeSync(path, followLinks: true) !=
          FileSystemEntityType.file) {
        throw _scopeViolation('dbValidateFile');
      }
      return File(path).resolveSymbolicLinksSync();
    }
    if (!_insideDbRoot(path)) return raw;
    final active = _tokens[token];
    if (active == null || active.kind != _FakeTokenKind.exchange) {
      throw _leaseMissing('dbValidateFile');
    }
    if (path == dbRoot) throw _scopeViolation('dbValidateFile');
    final relative = p.relative(path, from: dbRoot);
    final target = p.relative(active.family, from: dbRoot);
    final own =
        relative == target ||
        relative.startsWith('$target.') ||
        const ['-wal', '-shm', '-journal'].any(
          (suffix) =>
              relative == '$target$suffix' ||
              relative.startsWith('$target$suffix.'),
        );
    final backupDestination =
        p.dirname(active.family) == p.join(dbRoot, 'backups') &&
        p.basename(active.family).startsWith('pre-rebuild-');
    if (!own &&
        !(backupDestination &&
            path == p.join(dbRoot, 'backups') &&
            relative == 'backups')) {
      throw _scopeViolation('dbValidateFile');
    }
    return raw;
  }

  Future<dynamic> _handle(MethodCall call) async {
    methods.add(call.method);
    final args = <String, Object?>{
      for (final entry in (call.arguments as Map? ?? const {}).entries)
        '${entry.key}': entry.value,
    };
    switch (call.method) {
      case 'dbResolve':
        final path = p.normalize(p.absolute(args['path']! as String));
        return {'path': path, 'family': familyFor(path)};
      case 'dbDrain':
        final family = familyFor(args['path']! as String);
        return _issue(family, _FakeTokenKind.drain);
      case 'dbExchange':
        final parent = _tokens[args['token']! as String];
        if (parent == null || parent.kind != _FakeTokenKind.drain) {
          throw _leaseMissing('dbExchange');
        }
        // A live Connection lease still belongs to this family: the real
        // `Drain.tryExchange()` refuses with DatabaseCoordinator.Busy.
        final busy = _tokens.values.any(
          (t) =>
              t.family == parent.family && t.kind == _FakeTokenKind.connection,
        );
        if (busy) throw _busy('dbExchange');
        return _issue(parent.family, _FakeTokenKind.exchange);
      case 'dbConnect':
        final family = familyFor(args['path']! as String);
        return _issue(family, _FakeTokenKind.connection);
      case 'dbWrite':
        final connection = _tokens[args['token']! as String];
        if (connection == null ||
            connection.kind != _FakeTokenKind.connection) {
          throw _leaseMissing('dbWrite');
        }
        return _issue(connection.family, _FakeTokenKind.write);
      case 'dbBorrow':
        final parent = _tokens[args['token']! as String];
        if (parent == null) throw _leaseMissing('dbBorrow');
        return _issue(parent.family, _FakeTokenKind.borrow);
      case 'dbCheck':
        final token = _tokens[args['token']! as String];
        if (token == null) throw _leaseMissing('dbCheck');
        return null;
      case 'dbCheckExclusiveOpen':
        final token = _tokens[args['token']! as String];
        if (token == null || token.kind != _FakeTokenKind.exchange) {
          throw _leaseMissing('dbCheckExclusiveOpen');
        }
        final open = _tokens.values.any(
          (t) => t.family == token.family && t.kind == _FakeTokenKind.connection,
        );
        if (open) throw _busy('dbCheckExclusiveOpen');
        return null;
      case 'dbRelease':
        _tokens.remove(args['token']! as String);
        return null;
      case 'dbTag':
        return null;
      case 'dbOwner':
        return owner;
      case 'dbDetachedOwners':
        return <Object>[];
      case 'dbReferencedHosts':
        return {'hosts': <Object>[], 'detaching': 0, 'claims': 0};
      case 'dbEnsureDatabaseParent':
        return true;
      case 'dbNoBackupRoot':
        return p.dirname(dbRoot);
      case 'dbIdentity':
        final raw = args['path']! as String;
        return '1:${p.normalize(p.absolute(raw)).hashCode}';
      case 'dbValidateFile':
        return validateFile(args);
      default:
        throw StateError('unexpected bridge call ${call.method}');
    }
  }
}
