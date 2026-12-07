// 중립 community.db 판정 시험이 함께 쓰는 공유 흔적 변이 모음.
// 각 변이는 중립 DB(CommunityStore.open 이 만든 상태)에 하나의 공유 흔적만 더한다.
import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/backfill_progress.dart';
import 'package:safetyreport/community/client_notice.dart';
import 'package:safetyreport/community/cloud_availability.dart';
import 'package:safetyreport/community/community_assembly.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/community_wiring.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/upload_hooks.dart';
import 'package:safetyreport/community/upload_pause.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/runner_legacy_transfer_evidence.dart';
import 'package:safetyreport/services/transfer_intake.dart';
import 'package:safetyreport/services/transfer_intake_runner.dart';

import '../community/fake_account.dart';

typedef CommunityHistoryMutation = Future<void> Function(String communityPath);

Future<void> editCommunityDb(
  String communityPath,
  Future<void> Function(Database db) body,
) async {
  final db = await databaseFactory.openDatabase(communityPath);
  try {
    await body(db);
  } finally {
    await db.close();
  }
}

Future<Map<String, String>> readCommunityMeta(String communityPath) async {
  final db = await databaseFactory.openDatabase(
    communityPath,
    options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
  );
  try {
    final rows = await db.query('meta');
    return {
      for (final row in rows) row['key']! as String: row['value']! as String,
    };
  } finally {
    await db.close();
  }
}

Future<void> _setMeta(String path, String key, String value) => editCommunityDb(
  path,
  (db) =>
      db.update('meta', {'value': value}, where: 'key = ?', whereArgs: [key]),
);

Future<void> _deleteMeta(String path, String key) => editCommunityDb(
  path,
  (db) => db.delete('meta', where: 'key = ?', whereArgs: [key]),
);

Future<void> _insertJournalRow(String path) => editCommunityDb(
  path,
  (db) => db.insert('source_journal', {
    'event_id': 'e1',
    'project_namespace': 'ns',
    'local_dataset_id': 'd1',
    'dataset_key': 'dk',
    'source_report_id': 's1',
    'source_revision': 1,
    'event_type': 'created',
    'captured_at': '2026-12-07T00:00:00.000Z',
    'capture_trigger': 'manual',
    'schema_version': 1,
    'parser_version': 'v1',
    'payload_json': '{}',
    'payload_sha256': 'a' * 64,
    'eligible': 1,
  }),
);

Future<void> _setReceipt(
  String path,
  void Function(Map<String, Object?> receipt) mutate,
) async {
  final raw = (await readCommunityMeta(path))['creation_receipt']!;
  final receipt = jsonDecode(raw) as Map<String, Object?>;
  mutate(receipt);
  await _setMeta(path, 'creation_receipt', jsonEncode(receipt));
}

final Map<String, CommunityHistoryMutation> communitySharedHistoryVariants = {
  'context row': (path) => editCommunityDb(
    path,
    (db) => db.insert('context', {'id': 1, 'state': 'inactive'}),
  ),
  'active context row': (path) => editCommunityDb(
    path,
    (db) => db.insert('context', {'id': 1, 'state': 'active'}),
  ),
  'missing context table': (path) =>
      editCommunityDb(path, (db) => db.execute('DROP TABLE context')),
  'missing schema_version': (path) => _deleteMeta(path, 'schema_version'),
  'missing local_dataset_id': (path) => _deleteMeta(path, 'local_dataset_id'),
  'source_journal row': _insertJournalRow,
  'outbox row': (path) async {
    await _insertJournalRow(path);
    await editCommunityDb(
      path,
      (db) => db.insert('outbox', {
        'event_id': 'e1',
        'state': 'pending',
        'enqueued_trigger': 'manual',
        'enqueued_at': '2026-12-07T00:00:00.000Z',
      }),
    );
  },
  'v3_source_queue row': (path) async {
    await editCommunityDb(
      path,
      (db) => db.execute('CREATE TABLE v3_source_queue (x TEXT)'),
    );
    await editCommunityDb(
      path,
      (db) => db.insert('v3_source_queue', {'x': 'row'}),
    );
  },
  'auth_authority row': (path) async {
    await editCommunityDb(
      path,
      (db) => db.execute('CREATE TABLE auth_authority (x TEXT)'),
    );
    await editCommunityDb(
      path,
      (db) => db.insert('auth_authority', {'x': 'row'}),
    );
  },
  'rebuild_jobs row': (path) => editCommunityDb(
    path,
    (db) => db.insert('rebuild_jobs', {
      'run_id': 'r1',
      'required_version': 'v',
      'local_dataset_id': 'd1',
      'source_account_namespace': 'n1',
      'state': 'pending',
      'updated_at': '2026-12-07T00:00:00.000Z',
    }),
  ),
  'shared lease': (path) => editCommunityDb(
    path,
    (db) => db.insert('leases', {
      'name': 'upload',
      'owner': 'o',
      'until': '2026-12-07T00:00:00.000Z',
    }),
  ),
  'auth_refresh lease': (path) => editCommunityDb(
    path,
    (db) => db.insert('leases', {
      'name': 'auth_refresh',
      'owner': 'o',
      'until': '2026-12-07T00:00:00.000Z',
    }),
  ),
  'non-empty dataset_history': (path) =>
      _setMeta(path, 'dataset_history', '["a"]'),
  'broken dataset_history': (path) =>
      _setMeta(path, 'dataset_history', '{not-json'),
  'advanced next_revision': (path) => _setMeta(path, 'next_revision', '2'),
  'meta.access key': (path) => editCommunityDb(
    path,
    (db) => db.insert('meta', {'key': 'revoke_pending', 'value': '1'}),
  ),
  'work_generation meta.access key': (path) => editCommunityDb(
    path,
    (db) => db.insert('meta', {'key': 'work_generation', 'value': '1'}),
  ),
  'ACTIVATED receipt': (path) =>
      _setReceipt(path, (receipt) => receipt['phase'] = 'ACTIVATED'),
  'ACTIVATING receipt': (path) =>
      _setReceipt(path, (receipt) => receipt['phase'] = 'ACTIVATING'),
  'receipt with activation': (path) =>
      _setReceipt(path, (receipt) => receipt['activation'] = 'a'),
  'v1 receipt': (path) => _setMeta(
    path,
    'creation_receipt',
    jsonEncode({
      'v': 1,
      'creator': 'c',
      'operation': 'o',
      'created_at': '2026-12-07T00:00:00.000Z',
    }),
  ),
  'db_incarnation alone': (path) async {
    await _setMeta(
      path,
      'db_incarnation',
      '0000a000-0000-4000-8000-00000000a001',
    );
    await editCommunityDb(
      path,
      (db) =>
          db.delete('meta', where: 'key = ?', whereArgs: ['creation_receipt']),
    );
  },
  'db_incarnation mismatch': (path) =>
      _setMeta(path, 'db_incarnation', '0000a000-0000-4000-8000-00000000a999'),
  'unknown meta key': (path) => editCommunityDb(
    path,
    (db) => db.insert('meta', {'key': 'unknown_key', 'value': '1'}),
  ),
  'known non-neutral meta key (ingest_status)': (path) => editCommunityDb(
    path,
    (db) => db.insert('meta', {'key': 'ingest_status', 'value': '{}'}),
  ),
  'unknown table': (path) => editCommunityDb(
    path,
    (db) => db.execute('CREATE TABLE rogue_table (x TEXT)'),
  ),
  'legacy migration staging table': (path) => editCommunityDb(
    path,
    (db) => db.execute('CREATE TABLE upload_runs_v2 (x TEXT)'),
  ),
};

/// 실제 앱 시작 조립(`CommunityAssembly.startForeground`)을 호스트에서 돌린
/// 결과. `community.db` 는 WAL 로 열린 채 남는다.
class ForegroundCommunityStart {
  ForegroundCommunityStart._({
    required this.store,
    required this.gate,
    required this.cloud,
    required this.path,
    required this.scopeRoot,
    required this.previousAuth,
  });

  final CommunityStore store;
  final CommunityGate gate;
  final CloudAvailability cloud;
  final String path;
  final String scopeRoot;
  final CommunityAuthService previousAuth;

  /// 시작이 띄운 전역 상태를 모두 되돌리고 저장소를 닫는다.
  Future<void> cleanup() async {
    await Future<void>.delayed(Duration.zero);
    CommunityAssembly.resetForTest();
    SharingScope.resetForTest();
    AuthControlSharing.unbind();
    CloudAvailability.shared = null;
    MainProcessTransferEvidence.resetForTest();
    BackfillProgress.resetForTest();
    ClientNotice.current.value = null;
    UploadPause.current.value = null;
    CommunityWiring.gate = null;
    gate.dispose();
    CommunityAuthService.instance = previousAuth;
    try {
      await CommunityStore.closeForTest(path);
    } catch (_) {}
  }
}

/// 로그인 전 실제 시작 경로를 그대로 돌린다: 전송 결정 → 저장소 열기(WAL) →
/// 서버 대기 판정 설치(`CloudAvailability.shared`) → 업로드 일시정지 읽기 →
/// 공유 조립(wire·인증 복원·진단·재확인·진행 보고) → 공유 작업 시작 →
/// `ClientNotice.load` → 게이트 조용한 확인(`refreshNow`).
///
/// 게이트는 실제 `CommunityGate` 다. `appMode` 는 처음 `unselected` 였다가
/// 공유 작업 시작 때 `standalone` 으로 바뀌어 마지막 확인까지 그 모드로 돈다.
/// 네트워크는 쓰지 않는다(`mayQuerySharingOverride` false, 미로그인 세션).
Future<ForegroundCommunityStart> startNeutralCommunityForeground({
  required String communityPath,
  required String scopeRoot,
}) async {
  SharedPreferences.setMockInitialValues({});
  FlutterSecureStorage.setMockInitialValues({});
  final previousAuth = CommunityAuthService.instance;
  final auth = StubAuthService()..setPhase(CommunityAccountPhase.disconnected);
  CommunityAuthService.instance = auth;
  MainProcessTransferEvidence.resetForTest();
  SharingScope.resetForTest();
  CommunityAssembly.resetForTest();
  CommunityWiring.gate = null;
  CloudAvailability.shared = null;
  BackfillProgress.resetForTest();
  ClientNotice.current.value = null;
  UploadPause.current.value = null;

  var mode = 'unselected';
  final gate = CommunityGate(
    config: testAuthConfig(),
    configStatus: () => 'ok',
    appMode: () => mode,
    auth: auth,
    sharingStartup: SharingStartupPhase.preparing,
    mayQuerySharingOverride: () async => false,
  );
  await CommunityAssembly.startForeground(
    gate: gate,
    runTransfer: (_) async =>
        const TransferIntakeOutcome(NotTransferred('no shared files')),
    open: () => CommunityStore.open(path: communityPath, scopeRoot: scopeRoot),
    startSharingWork: () async {
      mode = 'standalone';
      if (!await SharingScope.isSharingActive()) {
        await CommunityUploadHooks.cancelBackgroundJobsNow();
      }
    },
  );
  final cloud = CloudAvailability.shared;
  if (cloud == null) {
    gate.dispose();
    CommunityAuthService.instance = previousAuth;
    throw StateError('foreground_prepare_did_not_install_cloud_availability');
  }
  await ClientNotice.load(cloud.store);
  return ForegroundCommunityStart._(
    store: cloud.store,
    gate: gate,
    cloud: cloud,
    path: communityPath,
    scopeRoot: scopeRoot,
    previousAuth: previousAuth,
  );
}
