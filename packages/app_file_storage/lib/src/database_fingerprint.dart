import 'dart:convert';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';

typedef SnapshotSqlRead =
    Future<List<Map<String, Object?>>> Function(
      String sql, [
      List<Object?>? arguments,
    ]);
typedef ReadSnapshot =
    Future<String> Function(Future<String> Function(SnapshotSqlRead read) body);

/// Logical, typed, streaming fingerprint of one caller-held SQLite snapshot.
/// No schema/user_version/value/rowid changes; this API never opens or writes DBs.
/// C2 must pass a real read transaction, not a sequence of independent SELECTs.
class DatabaseFingerprint {
  static Future<String> capture(ReadSnapshot inReadTransaction) =>
      inReadTransaction(_capture);
  static String _quote(String name) => '"${name.replaceAll('"', '""')}"';
  static Uint8List _value(Object? value) {
    if (value == null) return Uint8List.fromList([0]);
    late List<int> payload;
    late int tag;
    if (value is int) {
      tag = 1;
      payload = utf8.encode('$value');
    } else if (value is double) {
      tag = 2;
      payload = (ByteData(8)..setFloat64(0, value)).buffer.asUint8List();
    } else if (value is String) {
      tag = 3;
      payload = utf8.encode(value);
    } else if (value is List<int>) {
      tag = 4;
      payload = value;
    } else {
      throw StateError('database_fingerprint_type');
    }
    return Uint8List.fromList([
      tag,
      ...(ByteData(4)..setUint32(0, payload.length)).buffer.asUint8List(),
      ...payload,
    ]);
  }

  static Future<String> _capture(SnapshotSqlRead read) async {
    final digest = _Digest();
    final sink = sha256.startChunkedConversion(digest);
    void add(Object? value) => sink.add(_value(value));
    add('personal-db-logical-v1');
    final version = await read('PRAGMA user_version');
    add(version.single.values.single);
    final schema = await read(
      "SELECT type,name,tbl_name,sql FROM sqlite_master ORDER BY type COLLATE BINARY,name COLLATE BINARY",
    );
    add('schema');
    add(schema.length);
    for (final row in schema) {
      for (final field in ['type', 'name', 'tbl_name', 'sql']) {
        add(row[field]);
      }
    }
    // Include engine-persisted tables, including sqlite_sequence/statistics.
    // A source with unsupported/uncopyable state must fail comparison, not have
    // a silently excluded table. No personal table exclusions exist here.
    final tables = schema.where((row) => row['type'] == 'table').toList();
    add('tables');
    add(tables.length);
    for (final table in tables) {
      final name = table['name']! as String;
      add(name);
      final columns = await read('PRAGMA table_xinfo(${_quote(name)})');
      final visible = columns
          .where((c) => c['hidden'] != 1)
          .map((c) => c['name']! as String)
          .toList();
      if (visible.isEmpty) throw StateError('database_fingerprint_columns');
      final withoutRowid = RegExp(
        r'WITHOUT\s+ROWID',
        caseSensitive: false,
      ).hasMatch(table['sql'] as String? ?? '');
      final alias = [
        'rowid',
        '_rowid_',
        'oid',
      ].where((a) => !visible.any((n) => n.toLowerCase() == a)).firstOrNull;
      if (!withoutRowid && alias == null) {
        throw StateError('database_fingerprint_hidden_rowid');
      }
      final pk = columns.where((c) => (c['pk'] as int) > 0).toList()
        ..sort((a, b) => (a['pk'] as int).compareTo(b['pk'] as int));
      final order = withoutRowid
          ? pk.map((c) => _quote(c['name']! as String)).join(',')
          : _quote(alias!);
      if (order.isEmpty) throw StateError('database_fingerprint_order');
      // Unique generated projection aliases avoid a user column shadowing rowid
      // or typeof output keys. SQL types are included independently of FFI types.
      final projection = <String>[
        if (!withoutRowid) '${_quote(alias!)} AS "__sr_rowid"',
        for (var i = 0; i < visible.length; i++)
          '${_quote(visible[i])} AS "__sr_v$i",typeof(${_quote(visible[i])}) AS "__sr_t$i"',
      ].join(',');
      var offset = 0;
      while (true) {
        final rows = await read(
          'SELECT $projection FROM ${_quote(name)} ORDER BY $order LIMIT 128 OFFSET $offset',
        );
        if (rows.isEmpty) break;
        for (final row in rows) {
          add('row');
          if (!withoutRowid) add(row['__sr_rowid']);
          for (var i = 0; i < visible.length; i++) {
            add(row['__sr_t$i']);
            add(row['__sr_v$i']);
          }
        }
        offset += rows.length;
      }
      add('end-table');
      add(offset);
    }
    sink.close();
    return digest.value!;
  }
}

class _Digest implements Sink<Digest> {
  String? value;
  @override
  void add(Digest data) {
    value = data.toString();
  }

  @override
  void close() {}
}

/// Dedicated connection only. sqflite readOnly.transaction() is not sufficient:
/// its current implementation skips BEGIN. Callers must not share this handle
/// or nest this envelope in a sourceSnapshot already held by their caller.
class SqliteReadSnapshot {
  static Future<T> run<T>({
    required Future<void> Function(String sql) execute,
    required SnapshotSqlRead read,
    required Future<T> Function(SnapshotSqlRead read) body,
  }) async {
    await execute('BEGIN DEFERRED');
    try {
      final result = await body(read);
      await execute('COMMIT');
      return result;
    } catch (_) {
      try {
        await execute('ROLLBACK');
      } catch (_) {
        /* Preserve first failure. */
      }
      rethrow;
    }
  }
}
