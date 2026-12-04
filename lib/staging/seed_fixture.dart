import 'dart:convert';
import 'dart:typed_data';
import '../community/capture/observation_rules.dart' show buildPayload;
import '../community/capture/raw_ingest.dart'
    show rawCanonicalHash, rawSnapshot, rawWithObservation;
import '../community/community_store.dart';
import '../services/community_auth_config.dart';
import '../community/gate/gate_state.dart';
import '../community/rebuild/community_rebuild.dart';
import '../community/rebuild/personal_rebuild_state.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';
import '../services/app_storage_scope.dart';
import '../services/app_prefs_keys.dart';
import '../services/local_db_service.dart';
import '../services/raw_detail.dart';
import '../services/standalone_parser.dart';

const stagingFixtureMarker = 'STAGING_SYNTHETIC_REPORTS_ONLY_V1';

/// D104 B9 / F05: a synthetic 2.6.4-style rejected row (`SPP-9999-99A9999` parking report, outbox
/// `dead_letter` / `schema_invalid`) with its original raw, plus controls that the first v3 transfer must
/// keep as they are. Staging flavor only (seedStagingFixture refuses otherwise). Local DB lineage only:
/// nothing here is ever sent, and no production or S20 data is touched.
const stagingB9Marker = 'STAGING_B9_LEGACY_REJECT_V1';
const stagingB9ReportId = '9900000011';
const stagingB9ReportNumber = 'SPP-9999-99A9999';
const stagingB9RejectedEvent = 'staging-b9-rejected-schema-invalid';
const stagingB9OtherDeadEvent = 'staging-b9-control-other-dead-letter';
const stagingB9PendingEvent = 'staging-b9-control-pending';

/// [openStore] opens the community store the app uses. The app passes [CommunityStore.open] (its creation
/// scope root comes from the platform); a host test passes the same open with its explicit scope root — the
/// root is never guessed on a host (CreationScopeRoots: rootUnavailable outside Android).
Future<void> seedStagingFixture({
  required Future<CommunityStore> Function() openStore,
}) async {
  if (!isStagingBuild) throw StateError('staging_flavor_required');
  final prefs = await SharedPreferences.getInstance();
  await prefs.setString(AppPrefsKeys.appMode, 'standalone');
  await prefs.setBool(AppPrefsKeys.standaloneDemoMode, false);
  await prefs.setString(AppPrefsKeys.standaloneUsername, 'staging-fixture');
  final db = await LocalDbService.db;
  final existing = await db.rawQuery('SELECT COUNT(*) n FROM reports');
  final marker = await db.query(
    'sync_meta',
    where: 'key=?',
    whereArgs: [stagingFixtureMarker],
  );
  if ((existing.single['n'] as num).toInt() > 0 && marker.isEmpty) {
    throw StateError('staging_fixture_marker_missing');
  }
  // A marker alone never authorizes adopting arbitrary data into staging.
  final reports = await db.query('reports', columns: ['ID']);
  final rawRows = await db.query('report_detail_raw');
  final expected = {
    for (var i = 1; i <= 10; i++) _id(i): _detail(i),
    stagingB9ReportId: _b9Detail(),
  };
  if (reports.any((r) => !expected.containsKey(r['ID'])) ||
      rawRows.any((r) => !expected.containsKey(r['ID']))) {
    throw StateError('staging_fixture_identity_mismatch');
  }
  for (final row in rawRows) {
    final raw = prepareRawDetail({
      'resultCode': '0000',
      'result': expected[row['ID']],
    });
    final bytes = decompressAndVerifyRawDetail(
      Uint8List.fromList((row['raw_zlib'] as List).cast<int>()),
      row['raw_sha256'] as String,
    );
    if (raw.sha256 != row['raw_sha256'] ||
        base64Encode(raw.canonical) != base64Encode(bytes)) {
      throw StateError('staging_fixture_raw_mismatch');
    }
  }
  if (marker.isNotEmpty &&
      marker.single['value'] == 'complete' &&
      (reports.length < 10 ||
          reports.length > 11 ||
          rawRows.length != reports.length)) {
    throw StateError('staging_fixture_incomplete');
  }
  final store = await openStore();
  final dataset = await store.localDatasetId();
  final namespace = datasetKeyForOfficialId('staging-fixture');
  // 다시 불러오기 상태는 개인 DB 에 있다(이슈 152). 개인 세대 안의 이 범위만 본다.
  final generation = await db.transaction(PersonalRebuildState.ensureGeneration);
  final scopeKey = PersonalRebuildState.scopeKey(
    communityRebuildRequiredVersion,
    generation,
    namespace,
  );
  final job = await PersonalRebuildState.readLatestJob(db, scopeKey);
  if (job != null && !RebuildStates.inactiveTerminal.contains(job['state'])) {
    throw StateError('staging_fixture_rebuild_active');
  }
  await db.insert('sync_meta', {
    'key': stagingFixtureMarker,
    'value': 'seeding',
  }, conflictAlgorithm: ConflictAlgorithm.replace);
  for (var i = 1; i <= 10; i++) {
    final id = _id(i);
    final number = 'SPP-2610-${i.toString().padLeft(7, '0')}';
    final detail = _detail(i);
    await LocalDbService.upsertReport(
      parseJsonToReport({'C_NO': id, 'STTEMNT_NO': number}, detail),
      'traffic',
      '자동차·교통위반-신호위반',
    );
    final raw = prepareRawDetail({'resultCode': '0000', 'result': detail});
    await db.insert('report_detail_raw', {
      'ID': id,
      'raw_zlib': compressRawDetail(raw.canonical),
      'raw_sha256': raw.sha256,
      'raw_size': raw.canonical.length,
      'fetched_at': '2026-10-27T00:00:00.000Z',
      'source': 'crawl',
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }
  await db.insert('sync_meta', {
    'key': stagingFixtureMarker,
    'value': 'complete',
  }, conflictAlgorithm: ConflictAlgorithm.replace);
  // Current parser output, not an invented official collection completion.
  // This also repairs the 191 fixture seeded before a fresh-install baseline.
  await _seedB9(db, store, dataset, namespace);
  await db.transaction((tx) async {
    final latest = await PersonalRebuildState.readLatestJob(tx, scopeKey);
    if (latest != null &&
        !RebuildStates.inactiveTerminal.contains(latest['state'])) {
      throw StateError('staging_fixture_rebuild_active');
    }
    if (latest != null && RebuildStates.terminalOk.contains(latest['state'])) {
      return;
    }
    final at = isoUtc(DateTime.now());
    await PersonalRebuildState.insertJob(tx, scopeKey, {
      'run_id': 'baseline-${newUuidV4()}',
      'required_version': communityRebuildRequiredVersion,
      'generation': generation,
      'source_account_namespace': namespace,
      'state': RebuildStates.completed,
      'phase': 'done',
      'confirmed_at': 'staging_fixture_current',
      'started_at': at,
      'updated_at': at,
      'completed_at': at,
      'list_complete': 1,
      'counts_json': jsonEncode({
        'baseline': 'staging_fixture_current',
        'synthetic_rows': 10,
      }),
    });
  });
}

String _id(int i) => '99000000${i.toString().padLeft(2, '0')}';
Map<String, dynamic> _detail(int i) {
  final id = _id(i);
  final number = 'SPP-2610-${i.toString().padLeft(7, '0')}';
  return <String, dynamic>{
    'C_NO': id,
    'STTEMNT_NO': number,
    'C_NOW': 10,
    'C_DATE': '2026-10-01 10:00:00',
    'C_A_TITLE': '합성 시험자료 · 신호위반',
    'C_A_CONTENTS':
        '본 신고는 안전신문고 앱의 자동차·교통위반 메뉴로 접수된 신고입니다\n* 차량번호 : 12가3456\n* 발생일자 : 2026-10-01\n* 발생시각 : 09:00\n합성 시험자료입니다.',
    'RN_ADRES': '서울특별시 강서구 마곡동 1',
    'answers': [
      {
        'C_MANAGER_TYPE_NM': '수용',
        'C_MANAGE_CONTENTS': '합성 시험자료: 과태료 40,000원을 부과하였습니다.',
        'C_MANAGE_ORG_NAME': '서울특별시 강서경찰서 교통과',
        'C_MANAGE_MAN': '합성 담당',
        'C_DATE': '2026-10-02',
      },
    ],
  };
}

Map<String, dynamic> _b9Detail() => <String, dynamic>{
  'C_NO': stagingB9ReportId,
  'STTEMNT_NO': stagingB9ReportNumber,
  'C_NOW': 10,
  'C_DATE': '2026-10-03 10:00:00',
  'C_A_TITLE': '합성 시험자료 · 불법주정차',
  'C_A_CONTENTS':
      '본 신고는 안전신문고 앱의 불법주정차신고 메뉴로 접수된 신고입니다\n* 차량번호 : 12가3456\n* 발생일자 : 2026-10-03\n* 발생시각 : 09:00\n합성 시험자료입니다.',
  'RN_ADRES': '서울특별시 강서구 마곡동 2',
  'answers': [
    {
      'C_MANAGER_TYPE_NM': '수용',
      'C_MANAGE_CONTENTS': '합성 시험자료: 과태료 40,000원을 부과하였습니다.',
      'C_MANAGE_ORG_NAME': '서울특별시 강서구청 주정차단속과',
      'C_MANAGE_MAN': '합성 담당',
      'C_DATE': '2026-10-04',
    },
  ],
};

String _projectNs() {
  try {
    return projectNamespace(CommunityAuthConfig.fromEnvironment.supabaseUrl);
  } catch (_) {
    return 'unconfigured';
  }
}

/// Seeds the B9 rows once (own marker). The original raw of the rejected report goes into the same
/// personal DB lineage as the other fixture reports; the journal/outbox rows are what 2.6.4 left behind:
/// the full raw event (with client_observation) in `dead_letter` + `schema_invalid`. Controls: another
/// `dead_letter` code on a fixture report and a normal `pending` row. They get the account binding of the
/// active community context when there is one, else they stay unbound until a later seed run binds them.
/// The observation payload is a minimal synthetic object (not a full parser payload).
Future<void> _seedB9(
  Database db,
  CommunityStore store,
  String dataset,
  String namespace,
) async {
  final done = await db.query(
    'sync_meta',
    where: 'key=?',
    whereArgs: [stagingB9Marker],
  );
  final detail = _b9Detail();
  await LocalDbService.upsertReport(
    parseJsonToReport({
      'C_NO': stagingB9ReportId,
      'STTEMNT_NO': stagingB9ReportNumber,
    }, detail),
    'parking',
    '불법주정차신고',
  );
  final raw = prepareRawDetail({'resultCode': '0000', 'result': detail});
  await db.insert('report_detail_raw', {
    'ID': stagingB9ReportId,
    'raw_zlib': compressRawDetail(raw.canonical),
    'raw_sha256': raw.sha256,
    'raw_size': raw.canonical.length,
    'fetched_at': '2026-10-27T00:00:00.000Z',
    'source': 'crawl',
  }, conflictAlgorithm: ConflictAlgorithm.replace);
  if (done.isEmpty || done.single['value'] != 'complete') {
    final rows = <(String, String, String, String?)>[
      // (event id, source report id, outbox state, last_error_code)
      (
        stagingB9RejectedEvent,
        stagingB9ReportId,
        'dead_letter',
        'schema_invalid',
      ),
      (stagingB9OtherDeadEvent, _id(2), 'dead_letter', 'event_conflict'),
      (stagingB9PendingEvent, _id(3), 'pending', null),
    ];
    var revision = 9100;
    await store.transaction((tx) async {
      for (final (eventId, sourceId, state, code) in rows) {
        final d = sourceId == stagingB9ReportId
            ? detail
            : _detail(int.parse(sourceId.substring(8)));
        final snap = rawSnapshot(
          jsonEncode({'resultCode': '0000', 'result': d}),
          '2026-10-27T00:00:00.000Z',
          'crawl',
          const <String, Object?>{},
        );
        // The 2.6.4 shape: the very client observation capture() builds with buildPayload from the adapter
        // input (15 required keys, no extras). Synthetic values only.
        final observation = buildPayload(_adapterInput(d));
        final event = rawWithObservation(snap, observation);
        await tx.insert('source_journal', {
          'event_id': eventId,
          'project_namespace': _projectNs(),
          'local_dataset_id': dataset,
          'dataset_key': namespace,
          'source_report_id': sourceId,
          'source_revision': ++revision,
          'event_type': 'completed_observation',
          'captured_at': '2026-10-27T00:00:00.000Z',
          'capture_trigger': 'staging_b9_seed',
          'schema_version': 1,
          'parser_version': 'staging-b9',
          'payload_json': jsonEncode(observation),
          'payload_sha256': rawCanonicalHash(observation),
          'eligible': 1,
          'personal_save_state': 'saved',
          'raw_event_json': jsonEncode(event),
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
        await tx.insert('outbox', {
          'event_id': eventId,
          'state': state,
          'attempt_count': state == 'dead_letter' ? 1 : 0,
          'last_error_code': code,
          'enqueued_trigger': 'staging_b9_seed',
          'enqueued_at': '2026-10-27T00:00:00.000Z',
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
      }
    });
    await db.insert('sync_meta', {
      'key': stagingB9Marker,
      'value': 'complete',
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }
  // Bind the still-untouched synthetic rows to the account context once it exists (login + consent happen
  // after the first seed run). Rows a transfer already handled (blocked_reason / acked) are left alone.
  final context = await store.activeContext();
  if (context != null) {
    // A row the v3 transfer has already handled is never re-attributed: LegacyOutbox leaves the original
    // journal/outbox untouched and records its decision in its own tables (disposition / handoff /
    // deferred scan), so those records, not the journal columns, say "handled".
    final tables = {
      for (final r in await store.db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' AND name LIKE 'legacy_outbox_%'",
      ))
        r['name'],
    };
    final handled = <String>[
      if (tables.contains('legacy_outbox_disposition'))
        'EXISTS(SELECT 1 FROM legacy_outbox_disposition d JOIN outbox o ON o.rowid=d.physical_id WHERE o.event_id=source_journal.event_id)',
      if (tables.contains('legacy_outbox_deferred_scan'))
        'EXISTS(SELECT 1 FROM legacy_outbox_deferred_scan d JOIN outbox o ON o.rowid=d.physical_id WHERE o.event_id=source_journal.event_id)',
      if (tables.contains('legacy_outbox_handoff'))
        "EXISTS(SELECT 1 FROM legacy_outbox_handoff h WHERE instr(h.value, source_journal.event_id)>0)",
    ].map((c) => ' AND NOT $c').join();
    await store.db.rawUpdate(
      'UPDATE source_journal SET contributor_fingerprint=?, connection_id=?, consent_grant_id=?, writer_epoch=?, dataset_key=? '
      'WHERE event_id IN (?,?,?) AND contributor_fingerprint IS NULL AND blocked_reason IS NULL AND ack_status IS NULL$handled',
      [
        context['contributor_fingerprint'],
        context['connection_id'],
        context['consent_grant_id'],
        context['writer_epoch'],
        context['dataset_key'] ?? namespace,
        stagingB9RejectedEvent,
        stagingB9OtherDeadEvent,
        stagingB9PendingEvent,
      ],
    );
  }
}

/// Adapter input of a synthetic fixture report, the same shape the crawler hands to capture().
Map<String, Object?> _adapterInput(Map<String, dynamic> d) {
  final answer = (d['answers'] as List).first as Map;
  final parking = '${d['C_A_CONTENTS']}'.contains('불법주정차신고');
  return {
    'processing_status': answer['C_MANAGER_TYPE_NM'],
    'penalty_amount': '과태료: 40,000원',
    'report_date': '${d['C_DATE']}'.substring(0, 10),
    'response_date': answer['C_DATE'],
    'processing_agency': answer['C_MANAGE_ORG_NAME'],
    'person_in_charge': answer['C_MANAGE_MAN'],
    'car_number': '12가3456',
    'violation_location': d['RN_ADRES'],
    'entry_value': parking ? '불법주정차신고' : '자동차·교통위반',
    'penalty_points': '',
    'geocode': {'status': 'pending'},
    'progress_status': '수용',
    'report_number': d['STTEMNT_NO'],
  };
}
