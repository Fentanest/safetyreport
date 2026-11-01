import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:sqflite/sqflite.dart';
import '../../services/app_storage_scope.dart';
import '../attestation/handshake.dart';
import 'wire.dart';

const v3PendingStorageKey = 'community_v3_attestation_pending';

/// lane·세대별 head namespace. normal lane은 '' 그대로 쓴다.
/// campaign은 generation까지 포함해 lane·세대가 다르면 head/event_id를
/// 공유하지 않는다. 같은 report라도 normal head를 campaign이 재사용해
/// purpose가 섞이는 일이 없고, 기존 signed event를 변조하지도 않는다.
/// v3 state key 배치의 공유 계약이라 v3 층에 둔다 (P2-A).
String campaignHeadNamespace(Object? generation) =>
    'campaign:${generation ?? 'x'}:';

abstract class V3State {
  Future<Map<String, Object?>?> read(String key);
  Future<Map<String, Map<String, Object?>>> entries(String prefix);
  Future<void> write(String key, Map<String, Object?> value);
  Future<void> remove(String key);
}

class SqlV3State implements V3State {
  // M1b item6: Database가 아니라 DatabaseExecutor를 받는다. 호출자가 sqflite
  // transaction 콜백의 tx를 넘기면 v3 state 쓰기가 그 트랜잭션에 참여한다
  // (challenge store·campaign store와 같은 joint transaction).
  // Database는 DatabaseExecutor이므로 기존 호출(store.db)은 그대로 된다.
  SqlV3State(this.db, this.scope);
  final DatabaseExecutor db;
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
  Future<Map<String, Map<String, Object?>>> entries(String prefix) async {
    final rows = await db.query(
      'v3_client_state',
      where: 'scope=? AND substr(key,1,?)=?',
      whereArgs: [scope, prefix.length, prefix],
    );
    return {
      for (final r in rows)
        r['key'] as String: (jsonDecode(r['value'] as String) as Map)
            .cast<String, Object?>(),
    };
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

String v3StateScope({
  required String owner,
  required String local,
  required Object? dataset,
}) => v3Hash({'owner': owner, 'dataset': dataset, 'local': local});

/// Durable work, including a failure before the first successful run summary.
Future<DateTime?> v3NextDue(V3State state, {required DateTime now}) async {
  DateTime? due;
  void consider(DateTime value) {
    if (due == null || value.isBefore(due!)) due = value;
  }

  if ((await state.entries('batch:')).isNotEmpty) consider(now);
  for (final head in (await state.entries('head:')).values) {
    if (head['event'] is! Map) continue;
    final id = (head['event'] as Map)['event_id'];
    if (await state.read('blocked:$id') != null) continue;
    final ack = await state.read('ack:$id');
    if (ack == null) {
      consider(now);
      continue;
    }
    final results = ack['results'];
    if (results is List &&
        results.length == 1 &&
        (results.single as Map)['status'] == 'rejected') {
      continue;
    }
    final receipt = await state.read('receipt:$id');
    if (receipt?['attested'] == true &&
        ['published', 'not_public'].contains(receipt?['state'])) {
      continue;
    }
    consider(
      DateTime.fromMillisecondsSinceEpoch(
        receipt?['_next_poll_ms'] as int? ?? now.millisecondsSinceEpoch,
        isUtc: true,
      ),
    );
  }
  if (due == null) return null;
  final retry = (await state.read('retry'))?['after_ms'] as int?;
  if (retry != null) {
    final cooldown = DateTime.fromMillisecondsSinceEpoch(retry, isUtc: true);
    if (cooldown.isAfter(due!)) due = cooldown;
  }
  return due;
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
