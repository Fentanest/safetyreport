// GATE-RESTORE-DEVICE: real-device DB backup -> restore round trip (Android).
//
// Runs on a separate debug package (SR_TEST_APPLICATION_ID=...restoregate).
// Synthetic data only: no login, no network, no account, no personal data.
//
// Injected (test seams that already exist in product code):
//   * LocalDbService.currentKakaoId  -> the Kakao login check before a restore.
//   * DatabaseFiles.faultForTest     -> only in trace/kill phases: observe the
//     file-storage steps, or SIGKILL this process at one chosen step.
// Product code used as-is: BundledSqlite (Android SQLite engine), exportBackup,
// DbExportLocation.stage/publish, PrivateFiles.preparedImportsDirectory +
// DatabaseFiles.copy (what the settings screen does with a picked file),
// detectDbKind, replaceFromBackup (snapshot -> owner check -> 17->18 upgrade ->
// integrity check -> community dataset rotation -> exchange journal -> publish),
// and LocalDbService.db (startup recovery of an interrupted exchange).
//
// Phase: the file `<app support>/sr_gate_phase` (written by the host script via
// run-as) or --dart-define=SR_GATE_PHASE=...; default `suite`.
//   suite                   all non-kill checks (main round trip, a, c, d)
//   trace                   one restore, logs every file-storage step
//   kill:<point>:<substr>:<n>  restore, SIGKILL at the n-th <point> on a path
//                           containing <substr> (path relative to app data)
//   idle                    nothing (set by kill/verify against relaunch)
//   verify                  next launch after a kill: startup recovery, then
//                           state must be exactly the old or the new state
// Results are logged as single `SR_GATE ...` lines (logcat tag flutter).
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/bundled_sqlite.dart';
import 'package:safetyreport/services/cache_hygiene.dart';
import 'package:safetyreport/services/db_export_location.dart';
import 'package:safetyreport/services/duplicate_projection_service.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/sqlite_connection.dart';

import 'support/restore_gate_v264_schema.dart';

const _kakao = '910001'; // synthetic Kakao member number (same as host tests)
const _reports = 400;
const _phaseFile = 'sr_gate_phase';
const _stateFile = 'sr_gate_state.json';
const _backupFile = 'sr_gate_backup.db';

void _log(String line) {
  // ignore: avoid_print
  print('SR_GATE $line');
}

late String _dataRoot; // /data/user/0/<pkg>

String _rel(String path) {
  var r = path.startsWith(_dataRoot) ? path.substring(_dataRoot.length) : path;
  r = r.replaceAll(
    RegExp(r'[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'),
    '<uuid>',
  );
  return r.replaceAll(RegExp(r'\d{10,}'), '<n>');
}

// ── value encoding / snapshots ─────────────────────────────────────────────

String _enc(Object? v) {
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
  Snap(this.rows, this.canon, this.schema, this.version, this.integrity);
  final Map<String, List<String>> rows; // exact
  final Map<String, List<String>> canon; // without derived columns/rows
  final List<String> schema;
  final int version;
  final String integrity;

  Map<String, Object?> digest() => {
    'version': version,
    'integrity': integrity,
    'schema': _h(schema),
    'tables': {
      for (final t in canon.keys.toList()..sort())
        t: {'n': canon[t]!.length, 'h': _h(canon[t]!)},
    },
  };

  Map<String, int> counts() => {
    for (final t in rows.keys.toList()..sort()) t: rows[t]!.length,
  };
}

String _h(List<String> lines) =>
    sha256.convert(utf8.encode(lines.join('\n'))).toString().substring(0, 16);

Future<Snap> _snap(DatabaseExecutor db) async {
  final tables = [
    for (final r in await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name",
    ))
      r['name'] as String,
  ];
  final rows = <String, List<String>>{};
  final canon = <String, List<String>>{};
  for (final t in tables) {
    final cols = [
      for (final c in await db.rawQuery('PRAGMA table_info("$t")'))
        c['name'] as String,
    ];
    final exact = <String>[];
    final can = <String>[];
    for (final r in await db.rawQuery('SELECT * FROM "$t"')) {
      exact.add(cols.map((c) => '$c=${_enc(r[c])}').join('\u0001'));
      if (_derivedTables.contains(t)) continue;
      if (t == 'sync_meta' && _derivedMetaKeys.contains(r['key'])) continue;
      final skip = _derivedColumns[t] ?? const <String>{};
      can.add(
        cols
            .where((c) => !skip.contains(c))
            .map((c) => '$c=${_enc(r[c])}')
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
  return Snap(rows, canon, schema, version, integrity);
}

/// Differences of [b] against [a]. Empty = same. [canonical] compares without
/// the derived values listed above; otherwise exact.
List<String> _diff(Snap a, Snap b, {bool canonical = true}) {
  final out = <String>[];
  final ta = canonical ? a.canon : a.rows;
  final tb = canonical ? b.canon : b.rows;
  for (final t in {...ta.keys, ...tb.keys}.toList()..sort()) {
    final x = ta[t], y = tb[t];
    if (x == null || y == null) {
      out.add('table $t only in ${x == null ? 'second' : 'first'}');
      continue;
    }
    if (x.length != y.length) out.add('$t rows ${x.length} != ${y.length}');
    final sx = x.toSet(), sy = y.toSet();
    final miss = sx.difference(sy), extra = sy.difference(sx);
    if (miss.isNotEmpty || extra.isNotEmpty) {
      out.add(
        '$t values: -${miss.length} +${extra.length}'
        ' first-: ${_cut(miss.isEmpty ? '' : miss.first)}'
        ' first+: ${_cut(extra.isEmpty ? '' : extra.first)}',
      );
    }
  }
  if (a.version != b.version) {
    out.add('user_version ${a.version} != ${b.version}');
  }
  if (b.integrity != 'ok') out.add('integrity ${b.integrity}');
  return out;
}

List<String> _schemaDiff(Snap a, Snap b) {
  final sa = a.schema.toSet(), sb = b.schema.toSet();
  return [
    for (final s in sa.difference(sb)) '-${_cut(s, 120)}',
    for (final s in sb.difference(sa)) '+${_cut(s, 120)}',
  ];
}

String _cut(String s, [int n = 260]) =>
    s.length <= n ? s : '${s.substring(0, n)}…(${s.length})';

/// Tables whose exact (not canonical) rows differ — reported for transparency.
List<String> _exactOnlyDiffTables(Snap a, Snap b) => [
  for (final t in {...a.rows.keys, ...b.rows.keys}.toList()..sort())
    if (_h(a.rows[t] ?? const []) != _h(b.rows[t] ?? const [])) t,
];

// ── synthetic data ─────────────────────────────────────────────────────────

const _cats = ['traffic', 'parking', 'safety', 'living', 'other'];
const _entries = [
  '자동차·교통위반-신호위반',
  '불법 주정차-소화전',
  '안전-도로 파손',
  '생활불편-쓰레기',
  '기타-기타',
];

String _long(int seed, int len) {
  const chunk = '긴 본문 줄 — 한글/English/숫자 0123 "따옴표" \'홑\' <tag> & % _ \\ ✓🚗\n';
  final b = StringBuffer('[$seed]');
  while (b.length < len) {
    b.write(chunk);
  }
  return b.toString().substring(0, len);
}

/// NULL / '' / value rotation so both NULL and empty string appear per column.
Object? _tri(int i, int k, Object v) => switch ((i + k) % 3) {
  0 => null,
  1 => '',
  _ => v,
};

Map<String, Object?> _reportRow(int i) {
  final dup = i < 90 ? i ~/ 3 : -1; // 30 duplicate groups of 3
  final car = dup >= 0 ? '${10 + dup}가${1000 + dup}' : '${i % 90}나${2000 + i}';
  final body = dup >= 0
      ? '중복 신고 본문 $dup\n같은 차량 같은 장소\r\n두 번째 줄'
      : (i % 37 == 0 ? _long(i, 60000) : '신고 본문 $i\n줄바꿈 포함\t탭');
  return {
    'ID': 'G${i.toString().padLeft(5, '0')}',
    '상태': _tri(i, 0, i.isEven ? '처리완료' : '처리중'),
    '신고번호': 'SPP-2611-${(100000 + i)}',
    '신고명': _entries[i % 5],
    '신고일':
        '2026-${(1 + i % 12).toString().padLeft(2, '0')}-${(1 + i % 28).toString().padLeft(2, '0')}',
    '만족도조사여부': _tri(i, 1, i % 4 == 0 ? 'Y' : 'N'),
    '별점': i % 6 == 0 ? null : (i % 5) + 1,
    '별점사유': _tri(i, 2, '별점 사유 $i\n둘째 줄'),
    '감시목록': 'N',
    '처리상태': _tri(i, 0, ['수용', '불수용', '처리중', '취하'][i % 4]),
    '차량번호': car,
    '위반법규': _tri(i, 1, '도로교통법 제${i % 50}조'),
    '범칙금_과태료': _tri(i, 2, '${(i % 9 + 1) * 10000}원'),
    '벌점': _tri(i, 0, '${i % 30}'),
    '처리기관': '서울특별시 강서구${i % 7}',
    '처리기관코드': _tri(i, 1, '${3150000 + i % 7}'),
    '담당자': _tri(i, 2, '담당자$i'),
    '답변일': _tri(i, 0, '2026-10-${(1 + i % 28).toString().padLeft(2, '0')}'),
    '발생일자': dup >= 0
        ? '2026-09-0${1 + dup % 9}'
        : '2026-08-${(1 + i % 28).toString().padLeft(2, '0')}',
    '발생시각': dup >= 0
        ? '08:${(dup % 60).toString().padLeft(2, '0')}'
        : '${(i % 24).toString().padLeft(2, '0')}:15',
    '위반장소': dup >= 0 ? '서울 강서구 공항대로 $dup' : '서울 강서구 화곡로 $i',
    '주소정규화': _tri(i, 1, '서울특별시 강서구 화곡로 $i'),
    '행정구역': _tri(i, 2, '서울특별시 강서구'),
    '위도': i % 5 == 0 ? null : 37.5 + i / 100003.0,
    '경도': i % 5 == 0 ? null : 126.8 + i / 99991.0,
    '지오코딩상태': _tri(i, 0, i.isEven ? 'ok' : 'failed'),
    '종결여부': i % 3 == 0 ? 'Y' : 'N',
    '신고내용': body,
    '처리내용': _tri(i, 1, '처리 내용 $i\n「법」 조치'),
    '지도': _tri(i, 2, 'https://example.invalid/map?x=$i'),
    '첨부사진': _tri(i, 0, jsonEncode(['photo_$i.jpg', 'p2_$i.jpg'])),
    '첨부파일': _tri(i, 1, '[]'),
    'category': _cats[i % 5],
    'entry_value': _entries[i % 5],
    'ssnpc_cd': _tri(i, 2, 'SS${i % 40}'),
    'ssnpc_type': _tri(i, 0, 'T${i % 3}'),
    'raw_content': '',
    'synced_at': 1794000000000 + i * 1000,
    '보완횟수': i % 4,
    '보완_미응답': i % 11 == 0 ? 'Y' : 'N',
    '보완_요청자': _tri(i, 1, '요청자$i'),
    '보완_요청일시': _tri(i, 2, '2026-10-01 09:00'),
    '보완_완료일시': _tri(i, 0, '2026-10-02 10:00'),
    '보완_요청_내용': _tri(i, 1, '보완 요청\n내용 $i'),
    '보완_신고자_의견': _tri(i, 2, '의견 $i'),
    '사진_첫촬영': _tri(i, 0, '2026-08-01T08:00:00'),
    '사진_끝촬영': _tri(i, 1, '2026-08-01T08:00:05'),
    '사진_촬영수': i % 7 == 0 ? null : i % 4,
  };
}

/// Fills every table of [d] (current or v2.6.4 DDL) with synthetic rows.
Future<void> _fill(Database d, {required bool withDetailRaw}) async {
  final rnd = Random(7);
  final reportCols = {
    for (final c in await d.rawQuery('PRAGMA table_info("reports")'))
      c['name'] as String,
  };
  await d.transaction((tx) async {
    for (var i = 0; i < _reports; i++) {
      final row = _reportRow(i)..removeWhere((k, _) => !reportCols.contains(k));
      await tx.insert('reports', row);
      final dup = i < 90 ? i ~/ 3 : -1;
      if (dup >= 0 || i % 4 == 0) {
        await tx.insert('report_raw', {
          'ID': row['ID'],
          'raw_content': dup >= 0
              ? '원문 중복 $dup\n  같은   내용\r\n'
              : '원문 $i\n${i % 37 == 0 ? _long(i, 20000) : ''}',
          'raw_type': i.isEven ? 'report_body' : '',
          'saved_at': i % 9 == 0 ? null : 1794000000000 + i,
        });
      }
      if (withDetailRaw && i % 3 == 0) {
        final json = utf8.encode(
          jsonEncode({
            'result': {'n': i, 'text': '상세 원본 $i\n'},
          }),
        );
        final z = ZLibCodec().encode(json);
        await tx.insert('report_detail_raw', {
          'ID': row['ID'],
          'raw_zlib': Uint8List.fromList(z),
          'raw_sha256': sha256.convert(json).toString(),
          'raw_size': json.length,
          'fetched_at': '2026-11-0${1 + i % 9}T00:00:00Z',
          'source': i.isEven ? 'official_app' : 'portal',
        });
      }
      if (i % 10 == 0) {
        await tx.insert('report_override', {
          'ID': row['ID'],
          'column_name': '담당자',
          'value': i % 20 == 0 ? null : '고친 담당자 $i\n',
          'updated_at': 1794100000000 + i,
        });
        await tx.insert('report_override', {
          'ID': row['ID'],
          'column_name': '처리내용',
          'value': '',
          'updated_at': 1794100000001 + i,
        });
      }
      if (i % 8 == 0) {
        await tx.insert('geocode_cache', {
          '주소정규화': '서울특별시 강서구 화곡로 $i',
          '원본주소': _tri(i, 0, '서울 강서구 화곡로 $i'),
          '행정구역': '서울특별시 강서구',
          '위도': i % 16 == 0 ? null : 37.5 + rnd.nextDouble() / 10,
          '경도': i % 16 == 0 ? null : 126.8 + rnd.nextDouble() / 10,
          '상태': i % 16 == 0 ? 'failed' : 'ok',
          'source': 'kakao',
          'error_message': i % 16 == 0 ? '찾지 못함\n(404)' : '',
          'updated_at': 1794200000000 + i,
        });
      }
    }
    for (final e in {
      LocalDbService.kakaoMemberMetaKey: _kakao,
      'last_sync_at': '2026-11-12T00:00:00+09:00',
      'gate_note': '줄바꿈\n포함 값',
      'gate_empty': '',
      'map_backfill_state': '{"cursor":42}',
    }.entries) {
      await tx.insert('sync_meta', {
        'key': e.key,
        'value': e.value,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await tx.insert('sync_meta', {'key': 'gate_null', 'value': null});
  });
  // Duplicate projection through the product rebuild, so groups are canonical.
  await DuplicateProjectionService.refreshDuplicateGroups(d);
  final groups = await d.query(
    'duplicate_group',
    orderBy: 'group_id',
    limit: 3,
  );
  for (final g in groups) {
    await d.insert('duplicate_decision', {
      'group_id': g['group_id'],
      'status': 'confirmed_duplicate',
      'representative_mode': 'manual',
      'representative_id': g['representative_id'],
      'apply_globally': 1,
      'note': '사용자 판단\n메모',
      'updated_at': 1794300000000,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }
  await DuplicateProjectionService.refreshDuplicateGroups(d);
}

Future<void> _seedLive() async {
  final d = await LocalDbService.db;
  await _fill(d, withDetailRaw: true);
  // Watch list and ratings through product functions.
  await LocalDbService.setWatchlistNumbers({
    for (var i = 0; i < _reports; i += 13) 'SPP-2611-${100000 + i}',
  });
  await LocalDbService.updateReportRatingByNumber(
    'SPP-2611-100005',
    pollStatus: 'Y',
    rating: 5,
    ratingCause: '친절\n빠름',
  );
}

Report _newReport(int i) => Report(
  id: 'NEW$i',
  reportNumber: 'SPP-NEW-$i',
  name: '신호위반',
  date: '2026-11-12',
  responseDate: '',
  agency: '기관',
  manager: '담당',
  status: '처리중',
  result: '',
  fineInfo: '',
  penaltyPoints: '',
  carNumber: '99하$i',
  law: '',
  location: '서울 강서구 $i',
  occurrenceDate: '2026-11-11',
  occurrenceTime: '07:00',
  reportContent: '바뀐 뒤 추가된 신고 $i',
  processContent: '',
);

/// State A -> M: add, change, delete rows (product functions where they exist).
Future<void> _mutate() async {
  for (var i = 0; i < 5; i++) {
    await LocalDbService.upsertReport(
      _newReport(i),
      'traffic',
      '자동차·교통위반-신호위반',
      rawContent: '새 원문 $i',
    );
  }
  await LocalDbService.updateReportRatingByNumber(
    'SPP-2611-100001',
    pollStatus: 'Y',
    rating: 1,
    ratingCause: '바뀐 별점',
  );
  await LocalDbService.changeWatchlist(
    add: ['SPP-2611-100002'],
    remove: ['SPP-2611-100000'],
  );
  final d = await LocalDbService.db;
  await d.update(
    'reports',
    {'신고내용': '고친 본문', '담당자': null},
    where: 'ID = ?',
    whereArgs: ['G00037'],
  );
  await d.insert('report_override', {
    'ID': 'G00011',
    'column_name': '위반장소',
    'value': '고친 장소',
    'updated_at': 1794400000000,
  }, conflictAlgorithm: ConflictAlgorithm.replace);
  await d.delete(
    'geocode_cache',
    where: '주소정규화 = ?',
    whereArgs: ['서울특별시 강서구 화곡로 8'],
  );
  await LocalDbService.setMeta('gate_note', '바뀐 값');
  final keep =
      {
        for (final r in await d.query('reports', columns: ['ID']))
          r['ID'] as String,
      }..removeAll([
        for (var i = 300; i < 310; i++) 'G${i.toString().padLeft(5, '0')}',
      ]);
  await LocalDbService.removeReportsNotIn(keep);
}

Future<Snap> _liveSnap() async => _snap(await LocalDbService.db);

// ── environment ────────────────────────────────────────────────────────────

Future<Directory> _support() async => getApplicationSupportDirectory();

Future<void> _boot({bool clean = false}) async {
  final support = await _support();
  _dataRoot = support.parent.path;
  final prefs = await SharedPreferences.getInstance();
  if (clean) {
    await prefs.clear();
    await prefs.setString(AppPrefsKeys.appMode, 'standalone');
    await prefs.setBool(AppPrefsKeys.standaloneDemoMode, false);
  }
  // The only injected gate: who is logged in (no Kakao account on this device).
  LocalDbService.currentKakaoId = () async => _kakao;
  await BundledSqlite.initialize(); // same engine set-up as main()
  await CacheHygiene.runAtStartup(); // same start-up cleanup as main()
}

Future<String> _phase() async {
  final f = File(p.join((await _support()).path, _phaseFile));
  if (await f.exists()) return (await f.readAsString()).trim();
  return const String.fromEnvironment('SR_GATE_PHASE', defaultValue: 'suite');
}

/// What the settings screen does with a picked file: copy into
/// prepared-imports, check its kind, then replaceFromBackup.
Future<void> _restoreLikeSettings(String pickedPath) async {
  final stageDir = await PrivateFiles.preparedImportsDirectory();
  final staged =
      '${stageDir.path}/picked_db_${DateTime.now().microsecondsSinceEpoch}.db';
  await DatabaseFiles.copy(File(pickedPath), File(staged));
  final kind = await LocalDbService.detectDbKind(staged);
  if (kind != 'mobile') {
    throw Exception('쓸 수 없는 파일이에요 ($kind)');
  }
  await LocalDbService.replaceFromBackup(staged);
}

Future<String> _privateBackup(String name) async {
  final target = p.join((await _support()).path, name);
  await LocalDbService.exportBackup(target);
  return target;
}

Future<List<String>> _listTree() async {
  final out = <String>[];
  final root = Directory(_dataRoot);
  await for (final e in root.list(recursive: true, followLinks: false)) {
    final rel = e.path.substring(_dataRoot.length);
    if (rel.startsWith('/code_cache') ||
        rel.startsWith('/app_flutter/flutter_assets') ||
        rel.contains('/flutter_engine') ||
        rel.startsWith('/cache/flutter_engine')) {
      continue;
    }
    final st = await e.stat();
    out.add(
      '${st.type == FileSystemEntityType.directory ? 'd' : 'f'} $rel'
      '${st.type == FileSystemEntityType.file ? ' ${st.size}' : ''}',
    );
  }
  return out..sort();
}

Future<void> _logTree(String tag) async {
  for (final l in await _listTree()) {
    _log('tree $tag $l');
  }
}

Future<String> _datasetId() async =>
    (await CommunityStore.open()).localDatasetId();

// ── test ───────────────────────────────────────────────────────────────────

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('GATE-RESTORE-DEVICE', (tester) async {
    final phase = await _phase();
    _log('phase $phase pid $pid');
    if (phase == 'suite') {
      await _suite();
    } else if (phase == 'trace') {
      await _trace();
    } else if (phase.startsWith('kill:')) {
      await _kill(phase);
    } else if (phase == 'idle') {
      _log('idle (a relaunch after a kill does nothing)');
    } else if (phase == 'verify') {
      await _verify();
    } else {
      fail('unknown phase $phase');
    }
    _log('phase-done $phase');
  }, timeout: const Timeout(Duration(minutes: 40)));
}

final _failures = <String>[];
void _check(String name, bool ok, [String detail = '']) {
  _log('${ok ? 'PASS' : 'FAIL'} $name${detail.isEmpty ? '' : ' :: $detail'}');
  if (!ok) _failures.add(name);
}

Future<void> _expectRefused(String name, String path, Snap before) async {
  Object? error;
  try {
    await _restoreLikeSettings(path);
  } catch (e) {
    error = e;
  }
  final after = await _liveSnap();
  final d = _diff(before, after, canonical: false);
  _check(
    'c.$name refused',
    error != null,
    error == null ? 'restore SUCCEEDED' : _cut('$error', 200),
  );
  _check('c.$name live DB unchanged (exact)', d.isEmpty, d.join(' | '));
}

Future<void> _suite() async {
  await _boot(clean: true);
  await LocalDbService.closeDb();
  final dbPath = await LocalDbService.getDbPath();
  _log('db $dbPath');

  // ── main round trip ──
  await _seedLive();
  final a = await _liveSnap();
  _log(
    'A counts ${jsonEncode(a.counts())} version ${a.version} integrity ${a.integrity}',
  );
  for (final t in a.canon.keys) {
    _check('seed table $t has rows', a.rows[t]!.isNotEmpty);
  }
  final nulls = await (await LocalDbService.db).rawQuery(
    "SELECT SUM(담당자 IS NULL) n, SUM(담당자 = '') e, MAX(length(신고내용)) l FROM reports",
  );
  _log('A null/empty/long ${jsonEncode(nulls.first)}');

  // Backup exactly as the settings screen does: stage -> exportBackup -> publish.
  final staged = await DbExportLocation.stage(
    'backup_data_${DateTime.now().millisecondsSinceEpoch}.db',
  );
  await LocalDbService.exportBackup(staged.path);
  final stagedHash = sha256.convert(await staged.readAsBytes()).toString();
  final saved = await DbExportLocation.publish(staged);
  _log(
    'published ${saved?.filename} uri ${saved?.uri} location ${saved?.location}',
  );
  String source = staged.path;
  if (saved != null) {
    final public = File(
      '/storage/emulated/0/Documents/mysafetyreport/${saved.filename}',
    );
    if (await public.exists()) {
      final h = sha256.convert(await public.readAsBytes()).toString();
      _check('public backup bytes == staged backup', h == stagedHash);
      final copy = File(p.join((await _support()).path, 'picked_public.db'));
      await copy.writeAsBytes(await public.readAsBytes(), flush: true);
      source = copy.path;
      _log('restore source = public file copy (as file_picker copies it)');
    } else {
      _log('public file not readable by path; restore source = staged copy');
    }
  }
  final keep = File(p.join((await _support()).path, _backupFile));
  await File(source).copy(keep.path);
  final backupDb = await openAppDatabase(
    keep.path,
    readOnly: true,
    singleInstance: false,
  );
  final inFile = await _snap(backupDb);
  await backupDb.close();
  _check(
    'backup file == A (exact)',
    _diff(a, inFile, canonical: false).isEmpty,
    _diff(a, inFile, canonical: false).join(' | '),
  );

  await _mutate();
  final m = await _liveSnap();
  _check(
    'mutation changed data',
    _diff(a, m).isNotEmpty,
    _diff(a, m).take(4).join(' | '),
  );
  final datasetBefore = await _datasetId();

  await _restoreLikeSettings(keep.path);
  final r1 = await _liveSnap();
  final d1 = _diff(a, r1);
  _check('main restore == A (canonical)', d1.isEmpty, d1.join(' | '));
  _log('main exact-diff tables ${_exactOnlyDiffTables(a, r1)}');
  _check(
    'main schema same',
    _schemaDiff(a, r1).isEmpty,
    _schemaDiff(a, r1).join(' | '),
  );
  _check('main version ${r1.version}', r1.version == LocalDbService.dbVersion);
  _check('main integrity', r1.integrity == 'ok', r1.integrity);
  final backfill = await LocalDbService.getMeta('map_backfill_state');
  _check(
    'map_backfill_state cleared by restore (product rule)',
    backfill == null,
  );
  final datasetAfter = await _datasetId();
  _check('community dataset rotated', datasetAfter != datasetBefore);
  final undo = await LocalDbService.latestImportBackup();
  _check(
    'undo copy before_import exists',
    undo != null,
    undo == null ? '' : _rel(undo),
  );
  if (undo != null) {
    final u = await openAppDatabase(
      undo,
      readOnly: true,
      singleInstance: false,
    );
    final us = await _snap(u);
    await u.close();
    final du = _diff(m, us);
    _check('undo copy == M (canonical)', du.isEmpty, du.join(' | '));
  }

  // ── (a) restore twice in a row ──
  await _restoreLikeSettings(keep.path);
  final r2 = await _liveSnap();
  final d2 = _diff(a, r2);
  _check('a. second restore == A', d2.isEmpty, d2.join(' | '));
  final d12 = _diff(r1, r2, canonical: false);
  _log(
    'a. restore1 vs restore2 exact-diff ${d12.isEmpty ? 'none' : d12.join(' | ')}',
  );
  final undos = Directory(p.dirname(dbPath))
      .listSync()
      .where((e) => p.basename(e.path).contains('.before_import.'))
      .map((e) => p.basename(e.path))
      .toList();
  _log('a. before_import copies ${undos.length}');

  // revert to previous import (settings "되돌리기") and back.
  final reverted = await LocalDbService.revertToPreviousImport();
  final rv = await _liveSnap();
  _check(
    'a. revertToPreviousImport -> previous state (== A)',
    reverted && _diff(a, rv).isEmpty,
    _diff(a, rv).join(' | '),
  );

  // ── (c) damaged / wrong files are refused, live DB untouched ──
  await _restoreLikeSettings(keep.path); // known state A
  final before = await _liveSnap();
  final bytes = await keep.readAsBytes();
  final dir = (await _support()).path;
  Future<String> write(String n, List<int> b) async {
    final f = File(p.join(dir, n));
    await f.writeAsBytes(b, flush: true);
    return f.path;
  }

  await _expectRefused(
    'truncated-half',
    await write('bad_trunc.db', bytes.sublist(0, bytes.length ~/ 2)),
    before,
  );
  await _expectRefused(
    'empty-file',
    await write('bad_empty.db', const []),
    before,
  );
  await _expectRefused(
    'not-sqlite',
    await write('bad_text.db', utf8.encode('not a database\n' * 100)),
    before,
  );
  final header = Uint8List.fromList(bytes)
    ..setRange(0, 16, List.filled(16, 0x41));
  await _expectRefused(
    'bad-header',
    await write('bad_header.db', header),
    before,
  );
  // Overwrite the b-tree root page of `reports` (and of report_raw) with 0xFF.
  final probe = await openAppDatabase(
    keep.path,
    readOnly: true,
    singleInstance: false,
  );
  final pageSize = Sqflite.firstIntValue(
    await probe.rawQuery('PRAGMA page_size'),
  )!;
  final roots = {
    for (final r in await probe.rawQuery(
      "SELECT name, rootpage FROM sqlite_master WHERE name IN ('reports','report_raw','sync_meta')",
    ))
      r['name'] as String: r['rootpage'] as int,
  };
  await probe.close();
  for (final e in roots.entries) {
    final b = Uint8List.fromList(bytes);
    final off = (e.value - 1) * pageSize;
    b.setRange(off, off + pageSize, List.filled(pageSize, 0xFF));
    await _expectRefused(
      'page-${e.key}',
      await write('bad_page_${e.key}.db', b),
      before,
    );
  }
  // A page in the middle of the file (overflow/leaf data), 0xFF.
  {
    final b = Uint8List.fromList(bytes);
    final mid = (b.length ~/ pageSize ~/ 2) * pageSize;
    b.setRange(mid, mid + pageSize, List.filled(pageSize, 0xFF));
    await _expectRefused(
      'page-middle',
      await write('bad_page_mid.db', b),
      before,
    );
  }
  // Wrong owner and newer schema (copies edited with SQL, not bytes).
  Future<String> edited(String n, Future<void> Function(Database) edit) async {
    final path = p.join(dir, n);
    await File(keep.path).copy(path);
    final e = await openAppDatabase(path, singleInstance: false);
    await edit(e);
    await e.close();
    return path;
  }

  await _expectRefused(
    'foreign-owner',
    await edited(
      'bad_owner.db',
      (e) => e.update(
        'sync_meta',
        {'value': '999999'},
        where: 'key = ?',
        whereArgs: [LocalDbService.kakaoMemberMetaKey],
      ),
    ),
    before,
  );
  await _expectRefused(
    'no-owner',
    await edited(
      'bad_noowner.db',
      (e) => e.delete(
        'sync_meta',
        where: 'key = ?',
        whereArgs: [LocalDbService.kakaoMemberMetaKey],
      ),
    ),
    before,
  );
  await _expectRefused(
    'newer-version',
    await edited(
      'bad_v19.db',
      (e) => e.setVersion(LocalDbService.dbVersion + 1),
    ),
    before,
  );
  await _expectRefused(
    'too-old-v16',
    await edited('bad_v16.db', (e) => e.setVersion(16)),
    before,
  );

  // ── (d) old-schema backups from the v2.6.4 fixture DDL ──
  for (final v17 in [false, true]) {
    final label = v17 ? 'v2.6.4-ddl-as-v17' : 'v2.6.4-v18';
    final path = p.join(dir, 'fixture_$label.db');
    if (await File(path).exists()) await File(path).delete();
    final f = await openAppDatabase(path, singleInstance: false);
    for (final sql in v264PersonalDdl) {
      if (v17 && sql.contains('report_detail_raw')) continue;
      await f.execute(sql);
    }
    await _fill(f, withDetailRaw: !v17);
    await f.setVersion(v17 ? 17 : v264PersonalVersion);
    final fs = await _snap(f);
    await f.close();
    _log(
      'd.$label fixture counts ${jsonEncode(fs.counts())} digest $v264SchemaDigest',
    );
    await _restoreLikeSettings(path);
    final rs = await _liveSnap();
    final dd = _diff(fs, rs)
        .where(
          (l) =>
              !l.startsWith('user_version') &&
              !l.startsWith('table report_detail_raw only in second'),
        )
        .toList();
    _check(
      'd.$label restored data == fixture (canonical)',
      dd.isEmpty,
      dd.join(' | '),
    );
    _check(
      'd.$label upgraded to ${LocalDbService.dbVersion}',
      rs.version == LocalDbService.dbVersion,
      '${rs.version}',
    );
    _check('d.$label integrity', rs.integrity == 'ok', rs.integrity);
    if (v17) {
      _check(
        'd.$label report_detail_raw created empty',
        (rs.rows['report_detail_raw'] ?? const ['x']).isEmpty,
      );
    }
    final sd = _schemaDiff(fs, rs);
    _log('d.$label schema delta ${sd.join(' | ')}');
  }

  await LocalDbService.closeDb();
  await _logTree('suite-end');
  _log('suite failures ${_failures.length} ${_failures.join(', ')}');
  expect(_failures, isEmpty);
}

/// Common start for trace/kill: seed A, private backup, mutate to M, save digests.
Future<(String, Snap, Snap)> _prepareKillState() async {
  await _boot(clean: true);
  await LocalDbService.closeDb();
  await _seedLive();
  final a = await _liveSnap();
  final backup = await _privateBackup(_backupFile);
  await _mutate();
  final m = await _liveSnap();
  await LocalDbService.closeDb();
  final dataset = await _datasetId();
  await File(p.join((await _support()).path, _stateFile)).writeAsString(
    jsonEncode({'A': a.digest(), 'M': m.digest(), 'dataset': dataset}),
    flush: true,
  );
  return (backup, a, m);
}

Future<void> _trace() async {
  final (backup, a, _) = await _prepareKillState();
  final steps = <String>[];
  DatabaseFiles.faultForTest = (point, path) {
    steps.add('$point ${_rel(path)}');
  };
  try {
    await _restoreLikeSettings(backup);
  } finally {
    DatabaseFiles.faultForTest = null;
  }
  final counts = <String, int>{};
  for (var i = 0; i < steps.length; i++) {
    counts[steps[i]] = (counts[steps[i]] ?? 0) + 1;
    _log('trace $i ${steps[i]} #${counts[steps[i]]}');
  }
  final r = await _liveSnap();
  _check('trace restore == A', _diff(a, r).isEmpty, _diff(a, r).join(' | '));
  await LocalDbService.closeDb();
  await _logTree('trace-end');
  expect(_failures, isEmpty);
}

Future<void> _kill(String spec) async {
  final parts = spec.split(':');
  final point = parts[1], sub = parts[2], nth = int.parse(parts[3]);
  final (backup, _, _) = await _prepareKillState();
  await _setIdle(); // if Android relaunches the activity, do not re-seed
  var seen = 0;
  final marker = File(p.join((await _support()).path, 'sr_gate_killed'));
  DatabaseFiles.faultForTest = (pt, path) {
    if (pt != point || !_rel(path).contains(sub)) return;
    seen++;
    if (seen != nth) return;
    marker.writeAsStringSync('$pt ${_rel(path)} #$seen', flush: true);
    _log('KILL at $pt ${_rel(path)} #$seen');
    Process.killPid(pid, ProcessSignal.sigkill);
    sleep(const Duration(seconds: 5));
  };
  try {
    await _restoreLikeSettings(backup);
    _log('NOKILL restore finished; step seen $seen times');
  } catch (e) {
    _log('NOKILL restore threw: ${_cut('$e')}');
  } finally {
    DatabaseFiles.faultForTest = null;
  }
}

Future<void> _setIdle() async => File(
  p.join((await _support()).path, _phaseFile),
).writeAsString('idle', flush: true);

Future<void> _verify() async {
  await _boot();
  await _setIdle();
  final support = (await _support()).path;
  final killed = File(p.join(support, 'sr_gate_killed'));
  _log(
    'verify killed-at ${await killed.exists() ? await killed.readAsString() : 'none'}',
  );
  await _logTree('after-kill-before-open');
  final state =
      jsonDecode(await File(p.join(support, _stateFile)).readAsString()) as Map;
  Snap? s;
  Object? openError;
  try {
    s = await _liveSnap(); // product open: runs exchange recovery
  } catch (e) {
    openError = e;
  }
  _check(
    'verify product open after kill',
    openError == null,
    '${openError ?? ''}',
  );
  if (s != null) {
    final dg = jsonEncode(s.digest()['tables']);
    final isA = dg == jsonEncode((state['A'] as Map)['tables']);
    final isM = dg == jsonEncode((state['M'] as Map)['tables']);
    final dataset = await _datasetId();
    final rotated = dataset != state['dataset'];
    _log(
      'verify result ${isA
          ? 'NEW(A)'
          : isM
          ? 'OLD(M)'
          : 'MIXED'} integrity ${s.integrity} version ${s.version} dataset ${rotated ? 'rotated' : 'previous'}',
    );
    _check(
      'verify state is exactly old or new',
      isA || isM,
      isA || isM ? '' : _mixedDetail(s, state),
    );
    _check('verify integrity', s.integrity == 'ok', s.integrity);
    _check(
      'verify community dataset matches DB (new->rotated, old->previous)',
      (isA && rotated) || (isM && !rotated),
      'isA=$isA rotated=$rotated',
    );
    await LocalDbService.closeDb();
    await _logTree('after-kill-after-open');
    // Still usable: restore the same backup again must give A.
    Object? again;
    try {
      await _restoreLikeSettings(p.join(support, _backupFile));
    } catch (e) {
      again = e;
    }
    _check('verify restore again works', again == null, '${again ?? ''}');
    if (again == null) {
      final r = await _liveSnap();
      final ok =
          jsonEncode(r.digest()['tables']) ==
          jsonEncode((state['A'] as Map)['tables']);
      _check('verify restore again == A', ok);
    }
    await LocalDbService.closeDb();
    await _logTree('verify-end');
  }
  _log('verify failures ${_failures.length} ${_failures.join(', ')}');
  expect(_failures, isEmpty);
}

String _mixedDetail(Snap s, Map state) {
  final t = s.digest()['tables'] as Map;
  final a = (state['A'] as Map)['tables'] as Map;
  final m = (state['M'] as Map)['tables'] as Map;
  return [
    for (final k in t.keys)
      '$k:${jsonEncode(t[k]) == jsonEncode(a[k])
          ? 'A'
          : jsonEncode(t[k]) == jsonEncode(m[k])
          ? 'M'
          : '?'}',
  ].join(',');
}
