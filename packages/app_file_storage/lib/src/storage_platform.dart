import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import 'darwin_storage_platform.dart';
import 'database_file_kernel.dart';
import 'database_file_operations.dart';
import 'linux_storage_platform.dart';

/// Immutable family name produced by the platform's trusted-root policy.
final class ResolvedFamily {
  const ResolvedFamily(this.path, this.family);
  final String path, family;
}

/// Transport and file-driver boundary. The facade retains its public API and
/// exact coordinator payloads; the Android adapter forwards them unchanged.
/// Darwin must implement every recovery operation before admitting DB handles.
abstract interface class StoragePlatform {
  bool get coordinated;
  Future<dynamic> invoke(String method, Map<String, Object?> arguments);
  void listen(Future<void> Function(String) onDrain);
  int acquire(String path, int range, bool shared);
  void check(int token);
  void release(int token);
  Future<String> identity(String path);
  Future<DatabaseFileOperations> kernel({
    required Future<File> Function(String path, {bool read}) path,
    required FutureOr<void> Function(String point, String path) fault,
    required Future<void> Function(Directory) recursiveRemove,
  });
}

const storageChannel = MethodChannel('com.fentanest.app_file_storage/files');
final _android = AndroidStoragePlatform();
final _linux = LinuxStoragePlatform();
final _darwin = DarwinStoragePlatform();

/// Explicit host fixture injection; product initialization never sets this.
@visibleForTesting
StoragePlatform? storagePlatformForTest;

/// The sole product platform selection. The debug override preserves existing
/// Android channel-spy tests without changing any Android payload or ordering.
StoragePlatform storagePlatform({bool debugAndroidBridge = false}) {
  if (Platform.isAndroid || debugAndroidBridge) return _android;
  final fixture = storagePlatformForTest;
  if (fixture != null) return fixture;
  if (Platform.isIOS) return _darwin;
  return _linux;
}

final class AndroidStoragePlatform implements StoragePlatform {
  @override
  bool get coordinated => true;
  @override
  Future<dynamic> invoke(String method, Map<String, Object?> arguments) =>
      storageChannel.invokeMethod<dynamic>(method, arguments);
  @override
  void listen(Future<void> Function(String) onDrain) {
    storageChannel.setMethodCallHandler((call) async {
      if (call.method == 'databaseDrain') {
        await onDrain((call.arguments as Map)['path'] as String);
      }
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
  @override
  Future<String> identity(String path) async => (await storageChannel
      .invokeMethod<String>('dbIdentity', {'path': path}))!;
  @override
  Future<DatabaseFileOperations> kernel({
    required Future<File> Function(String path, {bool read}) path,
    required FutureOr<void> Function(String point, String path) fault,
    required Future<void> Function(Directory) recursiveRemove,
  }) async => DatabaseFileKernel(
    path: path,
    fault: fault,
    recursiveRemove: recursiveRemove,
  );
}
