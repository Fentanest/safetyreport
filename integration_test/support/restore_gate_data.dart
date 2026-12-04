// Exact value and explicit migration expectations shared with host tests.
import 'dart:convert';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart';
import 'restore_gate_v264_schema.dart';

String encodeGateValue(Object? v) {
  if (v == null) return 'N';
  if (v is int) return 'I$v';
  if (v is double) return 'R${v.toString()}';
  if (v is String) return 'S${jsonEncode(v)}';
  if (v is Uint8List) return 'B${sha256.convert(v)}:${v.length}';
  if (v is List<int>) return 'B${sha256.convert(v)}:${v.length}';
  return 'U${v.runtimeType}:$v';
}

/// Columns/rows the product deliberately recomputes on restore.
const _derivedColumns = {
  'duplicate_group': {'updated_at'},
  'duplicate_member': {'updated_at'},
};
const _derivedTables = {'sr_duplicate_revision_v1', 'sr_duplicate_input_v1'};
const _derivedMetaKeys = {'map_backfill_state'};

class Snap {
  Snap(
    this.rows,
    this.canon,
    this.schema,
    this.version,
    this.integrity,
    this.columns,
  );
  final Map<String, List<String>> columns;
  final Map<String, List<String>> rows; // exact
  final Map<String, List<String>> canon; // without derived columns/rows
  final List<String> schema;
  final int version;
  final String integrity;

  Map<String, Object?> digest() => {
    'version': version,
    'integrity': integrity,
    'schema': hashGateLines(schema),
    'columns': columns,
    'tables': {
      for (final t in canon.keys.toList()..sort())
        t: {'n': canon[t]!.length, 'h': hashGateLines(canon[t]!)},
    },
  };

  Map<String, int> counts() => {
    for (final t in rows.keys.toList()..sort()) t: rows[t]!.length,
  };
}

String hashGateLines(List<String> lines) =>
    sha256.convert(utf8.encode(lines.join('\n'))).toString().substring(0, 16);

Future<Snap> snapshotGateDb(DatabaseExecutor db) async {
  final tables = [
    for (final r in await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name",
    ))
      r['name'] as String,
  ];
  final columns = <String, List<String>>{};
  final rows = <String, List<String>>{};
  final canon = <String, List<String>>{};
  for (final t in tables) {
    final info = await db.rawQuery('PRAGMA table_info("$t")');
    columns[t] = [
      for (final c in info)
        jsonEncode([
          c['name'],
          c['type'],
          c['notnull'],
          c['dflt_value'],
          c['pk'],
        ]),
    ]..sort();
    final cols = [for (final c in info) c['name'] as String]..sort();
    final exact = <String>[];
    final can = <String>[];
    for (final r in await db.rawQuery('SELECT * FROM "$t"')) {
      exact.add(cols.map((c) => '$c=${encodeGateValue(r[c])}').join('\u0001'));
      if (_derivedTables.contains(t)) continue;
      if (t == 'sync_meta' && _derivedMetaKeys.contains(r['key'])) continue;
      final skip = _derivedColumns[t] ?? const <String>{};
      can.add(
        cols
            .where((c) => !skip.contains(c))
            .map((c) => '$c=${encodeGateValue(r[c])}')
            .join('\u0001'),
      );
    }
    rows[t] = exact..sort();
    if (!_derivedTables.contains(t)) canon[t] = can..sort();
  }
  final schema = [
    for (final r in await db.rawQuery(
      "SELECT type, name, tbl_name, sql FROM sqlite_master WHERE name NOT LIKE 'sqlite_%'",
    ))
      '${r['type']}|${r['name']}|${r['tbl_name']}|${r['sql']}',
  ]..sort();
  final version =
      Sqflite.firstIntValue(await db.rawQuery('PRAGMA user_version')) ?? -1;
  final integrity =
      (await db.rawQuery('PRAGMA integrity_check')).first.values.first
          as String;
  return Snap(rows, canon, schema, version, integrity, columns);
}

/// Differences of [b] against [a]. Empty = same. [canonical] compares without
/// the derived values listed above; otherwise exact.
List<String> diffGateSnapshots(Snap a, Snap b, {bool canonical = true}) {
  final out = <String>[];
  final ta = canonical ? a.canon : a.rows;
  final tb = canonical ? b.canon : b.rows;
  for (final t in {...ta.keys, ...tb.keys}.toList()..sort()) {
    if (jsonEncode(a.columns[t]) != jsonEncode(b.columns[t])) {
      out.add('$t column definitions differ');
    }
    final x = ta[t], y = tb[t];
    if (x == null || y == null) {
      out.add('table $t only in ${x == null ? 'second' : 'first'}');
      continue;
    }
    if (x.length != y.length) out.add('$t rows ${x.length} != ${y.length}');
    final sx = x.toSet(), sy = y.toSet();
    final miss = sx.difference(sy), extra = sy.difference(sx);
    if (jsonEncode(x) != jsonEncode(y)) {
      out.add(
        '$t values: -${miss.length} +${extra.length}'
        ' first-: ${shortenGateValue(miss.isEmpty ? '' : miss.first)}'
        ' first+: ${shortenGateValue(extra.isEmpty ? '' : extra.first)}',
      );
    }
  }
  if (a.version != b.version) {
    out.add('user_version ${a.version} != ${b.version}');
  }
  if (b.integrity != 'ok') out.add('integrity ${b.integrity}');
  return out;
}

List<String> diffGateSchema(Snap a, Snap b) {
  final sa = a.schema.toSet(), sb = b.schema.toSet();
  return [
    for (final s in sa.difference(sb)) '-${shortenGateValue(s, 120)}',
    for (final s in sb.difference(sa)) '+${shortenGateValue(s, 120)}',
  ];
}

String shortenGateValue(String s, [int n = 260]) =>
    s.length <= n ? s : '${s.substring(0, n)}…(${s.length})';

/// Tables whose exact (not canonical) rows differ — reported for transparency.
List<String> exactGateDiffTables(Snap a, Snap b) => [
  for (final t in {...a.rows.keys, ...b.rows.keys}.toList()..sort())
    if (hashGateLines(a.rows[t] ?? const []) !=
        hashGateLines(b.rows[t] ?? const []))
      t,
];

const gateV19Columns = {'보완_첨부사진', '보완_첨부파일'};

/// Change only a separate expected DB, never the fixture sent to the product.
/// This is the independent contract for 17->18->19, not the product migrator.
Future<void> applyGateLegacyExpectation(Database db, int targetVersion) async {
  var version = await db.getVersion();
  if (!{17, 18}.contains(version) || !{18, 19}.contains(targetVersion)) {
    throw StateError(
      'Write an explicit migration expectation for $version->$targetVersion',
    );
  }
  if (version == 17) {
    await db.execute(
      v264PersonalDdl.singleWhere(
        (s) => s.contains('CREATE TABLE IF NOT EXISTS report_detail_raw'),
      ),
    );
    version = 18;
  }
  if (version == 18 && targetVersion == 19) {
    for (final column in gateV19Columns) {
      await db.execute('ALTER TABLE reports ADD COLUMN "$column" TEXT');
    }
  }
  await db.setVersion(targetVersion);
}

/// An unknown/new column must be seeded deliberately, not silently discarded.
Map<String, Object?> checkedGateReportRow(
  Map<String, Object?> seed,
  Set<String> columns, {
  required int schemaVersion,
}) {
  final permittedAbsent = schemaVersion < 19 ? gateV19Columns : <String>{};
  final supplied = seed.keys.toSet().difference(permittedAbsent);
  if (columns.difference(supplied).isNotEmpty ||
      supplied.difference(columns).isNotEmpty) {
    throw StateError(
      'Seed/schema mismatch: missing=${columns.difference(supplied)}, extra=${supplied.difference(columns)}',
    );
  }
  return Map.of(seed)..removeWhere((key, _) => permittedAbsent.contains(key));
}

/// Every column of every current table must have at least one non-NULL value.
Future<void> requireGateSeedCoverage(DatabaseExecutor db) async {
  final missing = <String>[];
  for (final table in await db.rawQuery(
    "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'",
  )) {
    final name = (table['name'] as String).replaceAll('"', '""');
    for (final column in await db.rawQuery('PRAGMA table_info("$name")')) {
      final col = (column['name'] as String).replaceAll('"', '""');
      final count = Sqflite.firstIntValue(
        await db.rawQuery('SELECT COUNT("$col") FROM "$name"'),
      );
      if (count == null || count == 0) missing.add('$name.$col');
    }
  }
  if (missing.isNotEmpty) {
    throw StateError('Unseeded columns: ${missing.join(', ')}');
  }
}

/// Canonical values plus every persistent column definition and schema version.
bool matchesGateState(Map expected, Snap actual) {
  final digest = actual.digest();
  Map persistentColumns(Map columns) => Map.fromEntries(
    columns.entries.where((e) => !_derivedTables.contains(e.key)),
  );
  return expected['version'] == actual.version &&
      actual.integrity == 'ok' &&
      jsonEncode(expected['tables']) == jsonEncode(digest['tables']) &&
      jsonEncode(persistentColumns(expected['columns'] as Map)) ==
          jsonEncode(persistentColumns(actual.columns));
}


/// 복원이 설계상 더하는 개인 다시 불러오기 행(이슈 152): 새 개인 세대 한 행, 기준을 만족한 백업이면 그 세대의 면제
/// 근거 한 행. 실제 복원 결과에서 모양(UUID·텍스트 형식·면제 키가 새 세대에 묶임·값)을 단언한 뒤 같은 행을 기대 DB 에
/// **명시해서** 넣는다. 그 밖의 `sync_meta` 값과 형식은 기대 변환과 한 칸씩 대조된다(느슨하게 하지 않는다).
Future<void> addDesignedRestoreRebuildRows(
  Database expected,
  Database actual, {
  required int sourceSchema,
}) async {
  final rows = await actual.rawQuery(
    "SELECT key,value,typeof(value) AS t FROM sync_meta WHERE key GLOB 'rebuild_v2:*' ORDER BY key",
  );
  final gen = rows.where((r) => r['key'] == 'rebuild_v2:gen').toList();
  if (gen.length != 1 ||
      gen.single['t'] != 'text' ||
      !RegExp(
        r'^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
      ).hasMatch(gen.single['value']! as String)) {
    throw StateError('restore must add exactly one text UUID rebuild_v2:gen');
  }
  final generation = gen.single['value']! as String;
  for (final r in rows) {
    final key = r['key']! as String;
    if (key == 'rebuild_v2:gen') continue;
    if (key != 'rebuild_v2:exempt:${Uri.encodeComponent(generation)}' ||
        r['t'] != 'text') {
      throw StateError('unexpected restore-added row $key');
    }
    final value = jsonDecode(r['value']! as String) as Map;
    if (value['kind'] != 'restore_current' ||
        value['version'] != 'source-rebuild-2026-10-11.1' ||
        value['source_schema'] != sourceSchema) {
      throw StateError('unexpected exemption evidence $value');
    }
  }
  for (final r in rows) {
    await expected.insert('sync_meta', {'key': r['key'], 'value': r['value']});
  }
}
