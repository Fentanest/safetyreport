import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:safetyreport/services/community_session_fence.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';

/// Real mock platform storage, with an explicit ban on I/O inside the fence.
class AccountChangeStorageProbe extends FlutterSecureStorage {
  final events = <String>[];
  bool failDelete = false;
  void _outside(String action) {
    if (AccountChangeGuard.current?.insideWriteForTest == true) {
      throw StateError('secure storage inside community transaction');
    }
    events.add(action);
  }

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) {
    _outside('read');
    return super.read(key: key);
  }

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) {
    _outside('write');
    return super.write(key: key, value: value);
  }

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) {
    _outside('delete');
    if (failDelete) {
      failDelete = false;
      throw StateError('secure delete failed');
    }
    return super.delete(key: key);
  }
}

/// Host substitute for the new native primitive only. The real admission,
/// generation, storage I/O probe and every account-change assertion stay live.
void installAccountSessionFence() {
  String? owner;
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(CommunitySessionFence.channel, (call) async {
        final id = (call.arguments as Map)['lease_id'] as String;
        if (call.method == 'authLockSessionAcquire') {
          if (owner != null && owner != id) return false;
          owner = id;
          return true;
        }
        if (call.method == 'authLockSessionRelease') {
          if (owner == id) owner = null;
          return null;
        }
        throw MissingPluginException();
      });
}

void clearAccountSessionFence() {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(CommunitySessionFence.channel, null);
}
