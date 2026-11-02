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
