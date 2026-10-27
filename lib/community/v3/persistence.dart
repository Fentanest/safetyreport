import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:sqflite/sqflite.dart';
import '../../services/app_storage_scope.dart';
import '../attestation/handshake.dart';

const v3PendingStorageKey = 'community_v3_attestation_pending';

abstract class V3State {
  Future<Map<String, Object?>?> read(String key);
  Future<void> write(String key, Map<String, Object?> value);
  Future<void> remove(String key);
}

class SqlV3State implements V3State {
  SqlV3State(this.db, this.scope);
  final Database db;
  final String scope;
  Future<void> initialize() => db.execute(
    'CREATE TABLE IF NOT EXISTS v3_client_state(scope TEXT NOT NULL,key TEXT NOT NULL,value TEXT NOT NULL,PRIMARY KEY(scope,key))',
  );
  @override
  Future<Map<String, Object?>?> read(String key) async {
    final rows = await db.query(
      'v3_client_state',
      columns: ['value'],
      where: 'scope=? AND key=?',
      whereArgs: [scope, key],
    );
    return rows.isEmpty
        ? null
        : (jsonDecode(rows.single['value'] as String) as Map)
              .cast<String, Object?>();
  }

  @override
  Future<void> write(String key, Map<String, Object?> value) async {
    await db.insert('v3_client_state', {
      'scope': scope,
      'key': key,
      'value': jsonEncode(value),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  @override
  Future<void> remove(String key) async {
    await db.delete(
      'v3_client_state',
      where: 'scope=? AND key=?',
      whereArgs: [scope, key],
    );
  }
}

class SecureAttestationPending implements AttestationPendingStore {
  const SecureAttestationPending();
  static const storage = FlutterSecureStorage(
    aOptions: appSecureStorageOptions,
  );
  @override
  Future<Map<String, Object?>?> load(String scope) async {
    final raw = await storage.read(key: v3PendingStorageKey);
    if (raw == null) return null;
    final row = jsonDecode(raw) as Map;
    if (row['scope'] != scope) {
      await storage.delete(key: v3PendingStorageKey);
      return null;
    }
    return (row['value'] as Map).cast<String, Object?>();
  }

  @override
  Future<void> save(String scope, Map<String, Object?> request) =>
      storage.write(
        key: v3PendingStorageKey,
        value: jsonEncode({'scope': scope, 'value': request}),
      );
  @override
  Future<void> clear(String scope) async {
    final raw = await storage.read(key: v3PendingStorageKey);
    if (raw != null && (jsonDecode(raw) as Map)['scope'] == scope) {
      await storage.delete(key: v3PendingStorageKey);
    }
  }
}
