// GATE-RESTORE-DEVICE: real-device DB backup -> restore round trip (Android).
//
// Runs on a separate debug package (SR_TEST_APPLICATION_ID=...restoregate).
// Synthetic data only: no login, no network, no account, no personal data.
//
// Injected (test seams that already exist in product code):
//   * Synthetic Kakao owner and backend -> issue a real one-use restore ticket.
//   * DatabaseFiles.faultForTest     -> only in trace/kill phases: observe the
//     file-storage steps, or SIGKILL this process at one chosen step.
// Product code used as-is: BundledSqlite (Android SQLite engine), exportBackup,
// DbExportLocation.stage/publish, PrivateFiles.preparedImportsDirectory +
// DatabaseFiles.copy (what the settings screen does with a picked file),
// detectDbKind, replaceFromBackup (snapshot -> owner check -> 17->18->19 upgrade ->
// integrity check -> community dataset rotation -> exchange journal -> publish),
// and LocalDbService.db (startup recovery of an interrupted exchange).
//
// Phase and fresh run nonce: `<app support>/sr_gate_request.json`, written by
// the host runner via run-as. See docs/testing/restore-gate-device.md.
//   suite                   all non-kill checks (main round trip, a, c, d)
//   trace                   one restore, logs every file-storage step
//   kill:<point>:<substr>:<n>  restore, SIGKILL at the n-th <point> on a path
//                           containing <substr> (path relative to app data)
//   idle                    nothing (set by kill/verify against relaunch)
//   verify                  next launch after a kill: startup recovery, then
//                           state must be exactly the old or the new state
// Results are logged as single `SR_GATE ...` lines (logcat tag flutter).
import 'dart:async';
import 'dart:convert';
import 'dart:io';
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
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:safetyreport/services/sqlite_connection.dart';

import '../test/support/kakao_owner.dart' show freshTicketForTest;
import 'support/restore_gate_v264_schema.dart';
import 'support/restore_gate_data.dart';
import 'support/restore_gate_seed.dart';
import 'support/restore_gate_protocol.dart';

const _kakao = '910001'; // synthetic Kakao member number (same as host tests)
const _reports = 400;
const _requestFile = 'sr_gate_request.json';
late Map<String, dynamic> _request;
late String _runPhase;
const _stateFile = 'sr_gate_state.json';
const _backupFile = 'sr_gate_backup.db';

void _log(String line) {
  // ignore: avoid_print
  print(
    'SR_GATE ${jsonEncode({..._identity, 'event': 'log', 'message': line})}',
  );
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

Map<String, Object?> get _identity => {
  'run': _request['run'],
  'phase': _runPhase,
  'pid': pid,
};
void _event(String event, [Map<String, Object?> fields = const {}]) {
  // ignore: avoid_print
  print('SR_GATE ${jsonEncode({..._identity, 'event': event, ...fields})}');
}

// ── synthetic data ─────────────────────────────────────────────────────────

Future<void> _seedLive() async {
  final d = await LocalDbService.db;
  await fillGateDb(
    d,
    withDetailRaw: true,
    schemaVersion: LocalDbService.dbVersion,
  );
  await requireGateSeedCoverage(d);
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

Future<Snap> _liveSnap() async => snapshotGateDb(await LocalDbService.db);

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
  // The fixture supplies the same synthetic owner to the login check and ticket issuer.
  LocalDbService.currentKakaoId = () async => _kakao;
  await BundledSqlite.initialize(); // same engine set-up as main()
  await CacheHygiene.runAtStartup(); // same start-up cleanup as main()
}

Future<String> _phase() async {
  final f = File(p.join((await _support()).path, _requestFile));
  _request = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
  if (_request['run'] is! String ||
      !RegExp(r'^[0-9a-f]{32}$').hasMatch(_request['run'] as String)) {
    throw StateError('missing/invalid host run nonce');
  }
  _runPhase = _request['phase'] as String;
  return _runPhase;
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
  await LocalDbService.replaceFromBackup(
    staged,
    ticket: await freshTicketForTest(
      staged,
      memberId: _kakao,
      purpose: ImportPurpose.backupRestore,
    ),
  );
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
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  // A body returning is not the framework's final result (teardown may fail).
  unawaited(
    binding.allTestsPassed.future.then((passed) {
      _event(passed ? 'done' : 'failed');
    }),
  );

  testWidgets('GATE-RESTORE-DEVICE', (tester) async {
    final phase = await _phase();
    _event('start');
    try {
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
      _event('body-done');
    } catch (error) {
      _event('failed', {'message': shortenGateValue('$error')});
      rethrow;
    }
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
  final d = diffGateSnapshots(before, after, canonical: false);
  _check(
    'c.$name refused',
    error != null,
    error == null ? 'restore SUCCEEDED' : shortenGateValue('$error', 200),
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
  final filename = gatePublicBackupFilename(_request['run'] as String);
  _event('backup-intent', {'filename': filename});
  final staged = await DbExportLocation.stage(filename);
  await LocalDbService.exportBackup(staged.path);
  final stagedHash = sha256.convert(await staged.readAsBytes()).toString();
  final saved = await DbExportLocation.publish(staged);
  if (saved != null) {
    _event('backup-published', {'filename': saved.filename});
  }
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
  final inFile = await snapshotGateDb(backupDb);
  await backupDb.close();
  _check(
    'backup file == A (exact)',
    diffGateSnapshots(a, inFile, canonical: false).isEmpty,
    diffGateSnapshots(a, inFile, canonical: false).join(' | '),
  );

  await _mutate();
  final m = await _liveSnap();
  _check(
    'mutation changed data',
    diffGateSnapshots(a, m).isNotEmpty,
    diffGateSnapshots(a, m).take(4).join(' | '),
  );
  final datasetBefore = await _datasetId();

  await _restoreLikeSettings(keep.path);
  final r1 = await _liveSnap();
  final d1 = diffGateSnapshots(a, r1);
  _check('main restore == A (canonical)', d1.isEmpty, d1.join(' | '));
  _log('main exact-diff tables ${exactGateDiffTables(a, r1)}');
  _check(
    'main schema same',
    diffGateSchema(a, r1).isEmpty,
    diffGateSchema(a, r1).join(' | '),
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
    final us = await snapshotGateDb(u);
    await u.close();
    final du = diffGateSnapshots(m, us);
    _check('undo copy == M (canonical)', du.isEmpty, du.join(' | '));
  }

  // ── (a) restore twice in a row ──
  await _restoreLikeSettings(keep.path);
  final r2 = await _liveSnap();
  final d2 = diffGateSnapshots(a, r2);
  _check('a. second restore == A', d2.isEmpty, d2.join(' | '));
  final d12 = diffGateSnapshots(r1, r2, canonical: false);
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
  final undoPath = await LocalDbService.latestImportBackup();
  if (undoPath == null) throw StateError('Expected a previous DB snapshot');
  final reverted = await LocalDbService.revertToPreviousImport(
    ticket: await freshTicketForTest(
      undoPath,
      memberId: _kakao,
      purpose: ImportPurpose.revertPrevious,
    ),
  );
  final rv = await _liveSnap();
  _check(
    'a. revertToPreviousImport -> previous state (== A)',
    reverted && diffGateSnapshots(a, rv).isEmpty,
    diffGateSnapshots(a, rv).join(' | '),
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
    await fillGateDb(
      f,
      withDetailRaw: !v17,
      schemaVersion: v17 ? 17 : v264PersonalVersion,
    );
    await f.setVersion(v17 ? 17 : v264PersonalVersion);
    final fs = await snapshotGateDb(f);
    await f.close();
    final expectedPath = '$path.expected';
    await File(path).copy(expectedPath);
    final expectedDb = await openAppDatabase(
      expectedPath,
      singleInstance: false,
    );
    await applyGateLegacyExpectation(expectedDb, LocalDbService.dbVersion);
    _log(
      'd.$label fixture counts ${jsonEncode(fs.counts())} digest $v264SchemaDigest',
    );
    await _restoreLikeSettings(path);
    // 설계된 추가 행(새 개인 세대·조건부 면제 근거)만 기대에 명시한다(이슈 152).
    await addDesignedRestoreRebuildRows(
      expectedDb,
      await LocalDbService.db,
      sourceSchema: 18,
    );
    final expected = await snapshotGateDb(expectedDb);
    await expectedDb.close();
    final rs = await _liveSnap();
    final dd = diffGateSnapshots(expected, rs);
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
    final sd = diffGateSchema(fs, rs);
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
    jsonEncode({
      ..._identity,
      'A': a.digest(),
      'M': m.digest(),
      'dataset': dataset,
    }),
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
  _check(
    'trace restore == A',
    diffGateSnapshots(a, r).isEmpty,
    diffGateSnapshots(a, r).join(' | '),
  );
  await LocalDbService.closeDb();
  await _logTree('trace-end');
  expect(_failures, isEmpty);
}

Future<void> _kill(String phase) async {
  final spec = GateKillSpec.parse(phase);
  final marker = File(p.join((await _support()).path, 'sr_gate_killed'));
  if (await marker.exists()) await marker.delete();
  final (backup, _, _) = await _prepareKillState();
  await _setIdle(); // a system relaunch must not seed or claim kill success
  var seen = 0;
  DatabaseFiles.faultForTest = (point, path) {
    if (point != spec.point || !_rel(path).contains(spec.pathPart)) return;
    seen++;
    if (seen != spec.nth) return;
    final reached = {
      ..._identity,
      'point': point,
      'path': _rel(path),
      'nth': seen,
    };
    marker.writeAsStringSync(jsonEncode(reached), flush: true);
    _event('kill-reached', {'marker': reached});
    if (!Process.killPid(pid, ProcessSignal.sigkill)) {
      throw StateError('SIGKILL was rejected');
    }
    sleep(const Duration(seconds: 5));
    throw StateError('NOKILL: process survived SIGKILL');
  };
  try {
    await requireGateInterruption(() => _restoreLikeSettings(backup));
  } finally {
    DatabaseFiles.faultForTest = null;
  }
}

Future<void> _setIdle() async =>
    File(p.join((await _support()).path, _requestFile)).writeAsString(
      jsonEncode({'run': _request['run'], 'phase': 'idle'}),
      flush: true,
    );

Future<void> _verify() async {
  await _boot();
  await _setIdle();
  final support = (await _support()).path;
  final killed = File(p.join(support, 'sr_gate_killed'));
  final state =
      jsonDecode(await File(p.join(support, _stateFile)).readAsString()) as Map;
  final marker = jsonDecode(await killed.readAsString()) as Map;
  requireGateKillEvidence(
    request: _request,
    state: state,
    marker: marker,
    verifyPid: pid,
  );
  _log('verify confirmed kill ${jsonEncode(marker)}');
  await _logTree('after-kill-before-open');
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
    final isA = matchesGateState(state['A'] as Map, s);
    final isM = matchesGateState(state['M'] as Map, s);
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
      final ok = matchesGateState(state['A'] as Map, r);
      _check('verify restore again == A', ok);
    }
    await LocalDbService.closeDb();
    await _logTree('verify-end');
  }
  _log('verify failures ${_failures.length} ${_failures.join(', ')}');
  expect(_failures, isEmpty);
  await File(p.join(support, _stateFile)).writeAsString(
    jsonEncode({...state, 'verifiedRun': marker['run']}),
    flush: true,
  );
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
