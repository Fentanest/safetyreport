// 이슈 151 후속 V4 확대 Step 2 (B2 · B1-trap 1b):
// - SharingRestartRecord v2 9키/10키 및 v1/v2 sourceReason 교차 오염 거부
// - NativeSharedHistoryRead.fromWire unbound_fresh / absent_family / outstanding 검증
// - classifyUnboundLegacyUnadoptable 사유 1·사유 2 양성 및 전수 부정 경계
// - 양성 종단 시험 (B2 분기 A/B + B1-trap 1b): 제안 → 10키 request.json → 콜드 스타트 적용 → 개인 DB 무변경 + 새 CommunityStore.open()
// - Opus N4 (a)~(e) 5종 전부 및 Neon ④ auth_authority owner_id 불일치 fail-closed
// - 제안↔적용 상태 변화 및 Classic RestartNowHealthy 무회귀
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/auth_control_adapters.dart';
import 'package:safetyreport/community/auth/bootstrap_first_bind.dart';
import 'package:safetyreport/community/auth/official_account_change_completion.dart';
import 'package:safetyreport/community/auth/same_account_resolution.dart';
import 'package:safetyreport/community/campaign/control/control_recovery_types.dart';
import 'package:safetyreport/community/campaign/control/creation_activation.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption_gateway.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption_intake.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/creation_scope_record.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/gate/gate_state.dart'
    show datasetKeyForOfficialId;
import 'package:safetyreport/community/installation_identity_port.dart';
import 'package:safetyreport/community/reconfirmation/reconfirmation_record.dart';
import 'package:safetyreport/community/sharing_restart_service.dart';
import 'package:safetyreport/community/sharing_restart_state.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/services/runner_legacy_transfer_evidence.dart';
import 'package:safetyreport/services/shared_history_upload_obligations.dart';
import 'package:safetyreport/services/sharing_restart_judge.dart';
import 'package:safetyreport/services/sharing_restart_native.dart';
import 'package:safetyreport/services/sharing_restart_request.dart';
import 'package:safetyreport/services/transfer_family.g.dart';
import 'package:safetyreport/services/transfer_intake.dart';
import 'package:safetyreport/services/transfer_intake_runner.dart';
import 'package:safetyreport/services/transfer_owner_facts.dart';
import 'package:safetyreport/services/unbound_legacy_restart_judge.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../storage/support/b2_gate_support.dart';
import '../support/control_v2_test_native.dart';

const _storageChannel = MethodChannel('com.fentanest.app_file_storage/files');
const _restartId = '0f8fad5b-d9cb-469f-a165-70867728950e';
const _captureId = '1f8fad5b-d9cb-469f-a165-70867728950e';
const _oldIncarnation = '11111111-2222-4333-8444-555555555555';
const _ownerA = '22222222-3333-4444-8555-666666666666';
const _ownerB = '99999999-3333-4444-8555-666666666666';
const _loginTagA = '33333333-4444-4555-8666-777777777777';
const _loginTagB = '44444444-5555-4666-8777-888888888888';
const _newInstallId = '55555555-6666-4777-8888-999999999999';
const _refA =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _refB =
    'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
final _testConfig = CommunityAuthConfig.validate(
  url: 'https://test.supabase.local',
  key: 'anon-test-key',
);

String _jwt({
  required String sub,
  String iss = 'https://test.supabase.local/auth/v1',
  String sessionId = 'sid-1',
}) {
  String enc(Map<String, Object?> map) =>
      base64Url.encode(utf8.encode(jsonEncode(map))).replaceAll('=', '');
  return '${enc({'alg': 'HS256', 'typ': 'JWT'})}.'
      '${enc({'iss': iss, 'sub': sub, 'session_id': sessionId})}.sig';
}

String _activeSessionJson({
  required String userId,
  String kakaoId = '123456789',
  String? loginInstance = _loginTagA,
  String iss = 'https://test.supabase.local/auth/v1',
  String refreshToken = 'refresh-token-1',
}) => jsonEncode({
  'v': 1,
  'state': 'active',
  'user_id': userId,
  'kakao_id': kakaoId,
  'display_name': '테스터',
  'has_email': false,
  'connected_at': '2026-11-01T00:00:00.000Z',
  'access_token': _jwt(sub: userId, iss: iss),
  'refresh_token': refreshToken,
  'expires_at': 1893456000,
  'login_instance': ?loginInstance,
});

String _reauthRequiredSessionJson({
  required String userId,
  String kakaoId = '123456789',
  String? loginInstance = _loginTagA,
}) => jsonEncode({
  'v': 1,
  'state': 'reauth_required',
  'user_id': userId,
  'kakao_id': kakaoId,
  'display_name': '테스터',
  'has_email': false,
  'connected_at': '2026-11-01T00:00:00.000Z',
  'access_token': '',
  'refresh_token': '',
  'expires_at': 0,
  'login_instance': ?loginInstance,
});

String _directAcceptedJson({String memberId = '123456789'}) => jsonEncode({
  'member': memberId,
  'id_token': null,
  'access_token': 'direct-access-token',
  'nonce': 'nonce-12345',
  'expires_at': 1893456000000,
});

/// Creates a community.db snapshot using the real CommunityStore schema.
Future<String> _createCommunityDb(
  Directory dir, {
  String fileName = 'community.db',
  bool includeIncarnation = true,
  bool includeAuthorityTable = false,
  List<Map<String, Object?>> authorityRows = const [],
  List<Map<String, Object?>> preparationRows = const [],
  List<Map<String, Object?>> contextRows = const [],
  bool allowMultipleContextRows = false,
  List<Map<String, Object?>> sourceJournalRows = const [],
  List<Map<String, Object?>> detailStatusRows = const [],
  List<Map<String, Object?>> reportLatestRows = const [],
  List<Map<String, Object?>> outboxRows = const [],
  Map<String, String> extraMeta = const {},
}) async {
  final dbPath = p.join(dir.path, fileName);
  Directory(p.dirname(dbPath)).createSync(recursive: true);
  final seedScope = p.join(
    dir.path,
    '.seed_scope_${DateTime.now().microsecondsSinceEpoch}',
  );
  Directory(seedScope).createSync(recursive: true);
  InstallationIdentityPort.genesisReadForTest =
      () async => const InstallationIdentityPresent(_newInstallId);
  await CommunityStore.open(
    path: dbPath,
    factory: databaseFactoryFfi,
    scopeRoot: seedScope,
    creation: const CommunityCreation(creator: 'test', operation: 'seed'),
  );
  await CommunityStore.closeForTest(dbPath);
  Directory(seedScope).deleteSync(recursive: true);

  final db = await databaseFactoryFfi.openDatabase(
    dbPath,
    options: OpenDatabaseOptions(singleInstance: false),
  );
  try {
    await db.delete(
      'meta',
      where: 'key IN (?, ?)',
      whereArgs: ['db_incarnation', 'creation_receipt'],
    );
    await db.insert(
      'meta',
      {'key': 'local_dataset_id', 'value': _oldIncarnation},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.insert(
      'meta',
      {'key': 'next_revision', 'value': '10'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    if (includeIncarnation) {
      await db.insert(
        'meta',
        {'key': 'db_incarnation', 'value': _oldIncarnation},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
    for (final entry in extraMeta.entries) {
      await db.insert(
        'meta',
        {'key': entry.key, 'value': entry.value},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
    if (includeAuthorityTable || authorityRows.isNotEmpty) {
      await db.execute(AuthCommitFence.schema);
      await db.delete('auth_authority');
      for (final row in authorityRows) {
        await db.insert('auth_authority', row);
      }
    } else {
      await db.execute('DROP TABLE IF EXISTS auth_authority');
    }
    if (preparationRows.isNotEmpty) {
      await db.execute('''CREATE TABLE IF NOT EXISTS auth_transition_preparation(
        id INTEGER PRIMARY KEY CHECK(id=1),
        producer_version INTEGER NOT NULL,
        db_incarnation TEXT NOT NULL,
        auth_generation INTEGER NOT NULL,
        operation_id TEXT NOT NULL,
        descriptor TEXT NOT NULL)''');
      await db.delete('auth_transition_preparation');
      for (final row in preparationRows) {
        await db.insert('auth_transition_preparation', row);
      }
    }
    if (allowMultipleContextRows) {
      await db.execute('DROP TABLE context');
      await db.execute('''
        CREATE TABLE context (
          id INTEGER PRIMARY KEY,
          state TEXT NOT NULL,
          contributor_fingerprint TEXT,
          connection_id TEXT,
          writer_epoch INTEGER,
          dataset_key TEXT,
          consent_grant_id TEXT,
          policy_version TEXT,
          consent_text_sha256 TEXT,
          source_app TEXT,
          source_mode TEXT,
          verified_at TEXT,
          inactive_reason TEXT
        )
      ''');
    } else {
      await db.delete('context');
    }
    for (final row in contextRows) {
      await db.insert('context', row);
    }
    for (final row in sourceJournalRows) {
      await db.insert('source_journal', row);
    }
    for (final row in detailStatusRows) {
      await db.insert('detail_status', row);
    }
    for (final row in reportLatestRows) {
      await db.insert('report_latest', row);
    }
    for (final row in outboxRows) {
      await db.insert('outbox', row);
    }
  } finally {
    await db.close();
  }
  return dbPath;
}

Map<String, Object?> _validAuthorityRow({
  String ownerId = _ownerA,
  String loginInstance = _loginTagA,
  String dbIncarnation = _oldIncarnation,
  String phase = 'stable',
  String? pendingOpId,
  int authGeneration = 1,
}) => {
  'id': 1,
  'format_version': 1,
  'db_incarnation': dbIncarnation,
  'auth_generation': authGeneration,
  'phase': phase,
  'owner_id': ownerId,
  'login_instance': loginInstance,
  'pending_op_id': pendingOpId,
};

Map<String, Object?> _neutralContextRow(String reason) => {
  'id': 1,
  'state': 'inactive',
  'inactive_reason': reason,
};

Map<String, Object?> _nonNeutralContextRow() => {
  'id': 1,
  'state': 'active',
  'contributor_fingerprint': '0123456789abcdef0123456789abcdef',
  'connection_id': '11111111-2222-4333-8444-555555555556',
  'writer_epoch': 1,
  'dataset_key': 'a' * 64,
  'consent_grant_id': 'grant-1',
  'inactive_reason': null,
};

Map<String, Object?> _settledAttributedJournalRow({
  String eventId = 'ev-settled-1',
  int revision = 1,
}) => {
  'event_id': eventId,
  'source_report_id': 'SPP-2026-0001',
  'source_revision': revision,
  'event_type': 'upsert',
  'captured_at': '2026-11-01T00:00:00.000Z',
  'capture_trigger': 'sync',
  'schema_version': 1,
  'parser_version': 'mobile-parser-1',
  'payload_json': '{}',
  'payload_sha256': '0' * 64,
  'eligible': 1,
  'personal_save_state': 'saved',
  'ack_status': 'stored',
  'acked_at': '2026-11-01T00:01:00.000Z',
  'receipt_id': '66666666-7777-4888-8999-aaaaaaaaaaaa',
  'projection_status': 'published',
  'local_dataset_id': _oldIncarnation,
  'project_namespace': '0123456789abcdef',
  'dataset_key': 'a' * 64,
  'contributor_fingerprint': '0123456789abcdef0123456789abcdef',
  'connection_id': '11111111-2222-4333-8444-555555555556',
  'consent_grant_id': 'grant-1',
  'writer_epoch': 1,
};

class _ThrowingSecureStorage extends FlutterSecureStorage {
  const _ThrowingSecureStorage();
  @override
  Future<Map<String, String>> readAll({
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => throw PlatformException(code: 'keystore_unavailable');
}

class _FakeNative implements SharingRestartNative {
  _FakeNative(this.answer);
  NativeRestartEligibility answer;

  @override
  Future<NativeRestartEligibility> eligibility() async => answer;
  @override
  Future<void> claim() async {}
  @override
  Future<void> begin({
    required String id,
    required String communityKey,
    required List<String> sharedFiles,
  }) async {}
  @override
  Future<void> sweepTemporaryCopies() async {}
}

class _FakeSharedHistoryChannel extends SharedHistoryRestartChannel {
  _FakeSharedHistoryChannel({
    required this.readBuilder,
    required this.store,
  });

  NativeSharedHistoryRead Function() readBuilder;
  final SharingRestartRequestStore store;
  int confirmCalls = 0;
  SharingRestartRecord? lastConfirmed;

  @override
  Future<T> withCapture<T>(
    Future<T> Function(NativeSharedHistoryRead) read,
  ) => read(readBuilder());

  @override
  Future<bool> confirm(
    SharedHistoryCapture capture,
    SharingRestartRecord request,
  ) async {
    confirmCalls++;
    lastConfirmed = request;
    await store.write(request);
    return true;
  }
}

SharingRestartFacts _healthyFacts({
  bool hasIncarnation = true,
  bool hasAuthority = false,
  TransferRead personalChange = TransferRead.absent,
}) => SharingRestartFacts(
  android: true,
  transferBlock: null,
  personalChange: personalChange,
  communityFile: TransferRead.present,
  dbIncarnation: hasIncarnation
      ? const RestartFactValue.present(_oldIncarnation)
      : const RestartFactValue.absent(),
  authorityDbUuid: hasAuthority
      ? const RestartFactValue.present(_oldIncarnation)
      : const RestartFactValue.absent(),
  deletionPending: TransferRead.absent,
  officialScopePending: TransferRead.absent,
  unlink: RestartUnlinkCheck.notChecked,
);

Map<String, Object?> _coldStartEvidenceWire({
  String? manifest,
  bool hasIncarnation = true,
  bool hasAuthority = false,
}) => {
  'version': 3,
  'sharedFiles': {
    for (final file in transferSharedFiles)
      file: file == 'databases/community.db'
          ? {'state': 'present', 'bytes': 4096}
          : {'state': 'absent', 'bytes': null},
  },
  'decisive': {
    'nativeControlFamily': 'absent',
    'ownerCreationRecord': 'absent',
    'attestationSequence': 'absent',
    'nativeWorkState': 'absent',
  },
  'ledger': 'neverBound',
  'creationReceipt': {'state': 'present', 'rows': []},
  'sharedDbIncarnation': hasIncarnation
      ? {'state': 'present', 'value': _oldIncarnation, 'reason': 'read'}
      : {'state': 'absent', 'value': null, 'reason': 'read'},
  'quarantine': {
    'state': manifest == null
        ? 'none'
        : manifest == 'complete'
        ? 'complete'
        : 'inProgress',
    'id': manifest == null ? null : _restartId,
    'phase': manifest == 'moving' || manifest == 'keysRecorded'
        ? manifest
        : null,
  },
  'userRestart': {
    'state': manifest == null
        ? 'none'
        : manifest == 'complete'
        ? 'complete'
        : 'inProgress',
    'id': manifest == null ? null : _restartId,
  },
  'communityRows': {
    'state': 'present',
    'authorityTable': hasAuthority,
    'authority': hasAuthority
        ? [
            {
              'id': {'t': 'int', 'v': 1},
              'format_version': {'t': 'int', 'v': 1},
              'db_incarnation': {'t': 'text', 'v': _oldIncarnation},
              'auth_generation': {'t': 'int', 'v': 1},
              'phase': {'t': 'text', 'v': 'stable'},
              'owner_id': {'t': 'text', 'v': _ownerA},
              'login_instance': {'t': 'text', 'v': _loginTagA},
              'pending_op_id': {'t': 'null', 'v': null},
            },
          ]
        : [],
    'deletionPending': [],
    'creationReceipt': [],
  },
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('unbound-legacy-v4-');
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: 'official_user_1',
    });
    FlutterSecureStorage.setMockInitialValues({});
  });

  tearDown(() async {
    InstallationIdentityPort.genesisReadForTest = null;
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('1. SharingRestartRecord 9/10-key & cross-contamination + NativeSharedHistoryRead', () {
    test('requestedUnboundLegacy produces strict 10-key v2 wire and preserves across transitions', () async {
      for (final reason in UnboundLegacySourceReason.values) {
        final req = SharingRestartRecord.requestedUnboundLegacy(
          restartId: _restartId,
          sourceRef: _refA,
          sourceReason: reason,
          requestedAtSec: 1794880000,
        );
        expect(req.isSharedHistory, isTrue);
        expect(req.isUnboundLegacy, isTrue);
        expect(req.unboundSourceReason, reason);
        expect(req.eligibility, isNull);
        expect(req.sourceReason, isNull);

        final wire = req.toWire();
        expect(wire.keys.length, 10);
        expect(wire['formatVersion'], 2);
        expect(wire['eligibility'], unboundLegacyEligibility);
        expect(wire['sourceRef'], _refA);
        expect(wire['sourceReason'], reason.wire);

        final decoded = SharingRestartRecord.fromWire(wire);
        expect(decoded.isUnboundLegacy, isTrue);
        expect(decoded.unboundSourceReason, reason);
        expect(decoded.toWire(), wire);

        final retried = decoded.failedStart();
        expect(retried.failedStarts, 1);
        expect(retried.isUnboundLegacy, isTrue);
        expect(retried.unboundSourceReason, reason);
        expect(retried.toWire().length, 10);
        expect(SharingRestartRecord.fromWire(retried.toWire()).failedStarts, 1);

        final applied = retried.applied();
        expect(applied.state, SharingRestartRequestState.applied);
        expect(applied.quarantineId, _restartId);
        expect(applied.outcome, SharingRestartOutcome.applied);
        expect(applied.isUnboundLegacy, isTrue);
        expect(applied.toWire().length, 10);
        expect(
          SharingRestartRecord.fromWire(applied.toWire()).unboundSourceReason,
          reason,
        );

        final notApplied = decoded.notApplied(
          SharedHistoryRestartRefusal.sourceChanged.wire,
        );
        expect(notApplied.state, SharingRestartRequestState.notApplied);
        expect(notApplied.isUnboundLegacy, isTrue);
        expect(notApplied.toWire().length, 10);
        expect(
          SharingRestartRecord.fromWire(notApplied.toWire()).outcome,
          SharedHistoryRestartRefusal.sourceChanged.wire,
        );
      }

      // installLegacy rejects v2 unbound legacy record.
      final store = SharingRestartRequestStore(noBackupRoot: tempDir.path);
      expect(
        () => store.installLegacy(
          SharingRestartRecord.requestedUnboundLegacy(
            restartId: _restartId,
            sourceRef: _refA,
            sourceReason:
                UnboundLegacySourceReason.permanentAuthorityInstanceLost,
            requestedAtSec: 1,
          ),
        ),
        throwsFormatException,
      );
    });

    test('v1/v2 eligibility and sourceReason cross-contamination is strictly rejected', () {
      Map<String, Object?> baseV2(String eligibility) => {
        'formatVersion': 2,
        'restartId': _restartId,
        'state': 'requested',
        'eligibility': eligibility,
        'sourceRef': _refA,
        'requestedAtSec': 1,
        'quarantineId': null,
        'outcome': null,
        'failedStarts': 0,
      };

      // v2 shared_control_history_blocked must stay strictly 9 keys (sourceReason forbidden).
      expect(
        () => SharingRestartRecord.fromWire({
          ...baseV2(SharingRestartRecord.sharedHistoryEligibility),
          'sourceReason': null,
        }),
        throwsFormatException,
      );
      expect(
        () => SharingRestartRecord.fromWire({
          ...baseV2(SharingRestartRecord.sharedHistoryEligibility),
          'sourceReason':
              UnboundLegacySourceReason.permanentAuthorityInstanceLost.wire,
        }),
        throwsFormatException,
      );

      // v2 unbound_legacy_store_blocked must be strictly 10 keys with valid v2 sourceReason.
      expect(
        () => SharingRestartRecord.fromWire(baseV2(unboundLegacyEligibility)),
        throwsFormatException,
      );
      expect(
        () => SharingRestartRecord.fromWire({
          ...baseV2(unboundLegacyEligibility),
          'sourceReason': null,
        }),
        throwsFormatException,
      );
      // v1 sourceReason in v2 unbound_legacy_store_blocked → rejected.
      for (final v1Reason in SharingRestartSourceReason.values) {
        expect(
          () => SharingRestartRecord.fromWire({
            ...baseV2(unboundLegacyEligibility),
            'sourceReason': v1Reason.wire,
          }),
          throwsFormatException,
          reason: 'v1 reason ${v1Reason.wire} must not be accepted in v2',
        );
      }

      // v2 sourceReason or eligibility in v1 → rejected.
      for (final v2Reason in UnboundLegacySourceReason.values) {
        expect(
          () => SharingRestartRecord.fromWire({
            'formatVersion': 1,
            'restartId': _restartId,
            'state': 'requested',
            'eligibility':
                SharingRestartVerdict.sourceMismatchDuringRecovery.wire,
            'sourceReason': v2Reason.wire,
            'requestedAtSec': 1,
            'quarantineId': null,
            'outcome': null,
            'failedStarts': 0,
          }),
          throwsFormatException,
          reason: 'v2 reason ${v2Reason.wire} must not be accepted in v1',
        );
      }
      expect(
        () => SharingRestartRecord.fromWire({
          'formatVersion': 1,
          'restartId': _restartId,
          'state': 'requested',
          'eligibility': unboundLegacyEligibility,
          'sourceReason': null,
          'requestedAtSec': 1,
          'quarantineId': null,
          'outcome': null,
          'failedStarts': 0,
        }),
        throwsFormatException,
      );
    });

    test('NativeSharedHistoryRead.fromWire enforces unbound_fresh / absent_family / outstanding rules', () {
      Map<String, Object?> orig(String reason) => {
        'verdict': 'not_eligible',
        'reason': reason,
        'planPhase': null,
        'planBound': null,
      };
      const validCopy =
          '/data/user/0/pkg/cache/sharing-restart-reads/$_captureId/community.db';

      // Valid unbound_fresh with healthy + non-null snapshotPath.
      final valid = NativeSharedHistoryRead.fromWire({
        'original': orig('healthy'),
        'status': 'unbound_fresh',
        'kind': 'unbound_fresh',
        'sourceRef': _refA,
        'captureId': _captureId,
        'snapshotPath': validCopy,
        'captureRetryPath': null,
      });
      expect(valid, isA<SharedHistoryCapture>());
      expect(
        (valid as SharedHistoryCapture).kind,
        SharedHistoryEvidenceKind.unboundFresh,
      );
      expect(valid.snapshotPath, validCopy);

      // unbound_fresh with null snapshotPath → unknown!
      expect(
        NativeSharedHistoryRead.fromWire({
          'original': orig('healthy'),
          'status': 'unbound_fresh',
          'kind': 'unbound_fresh',
          'sourceRef': _refA,
          'captureId': _captureId,
          'snapshotPath': null,
          'captureRetryPath': null,
        }),
        isA<SharedHistoryUnknown>(),
      );

      // unbound_fresh with non-healthy original → unknown!
      expect(
        NativeSharedHistoryRead.fromWire({
          'original': orig('control_family_lost'),
          'status': 'unbound_fresh',
          'kind': 'unbound_fresh',
          'sourceRef': _refA,
          'captureId': _captureId,
          'snapshotPath': validCopy,
          'captureRetryPath': null,
        }),
        isA<SharedHistoryUnknown>(),
      );

      // absent_family with healthy original → unknown!
      expect(
        NativeSharedHistoryRead.fromWire({
          'original': orig('healthy'),
          'status': 'absent_family',
          'kind': 'no_plan',
          'sourceRef': _refA,
          'captureId': _captureId,
          'snapshotPath': validCopy,
          'captureRetryPath': null,
        }),
        isA<SharedHistoryUnknown>(),
      );

      // outstanding allows control_family_lost, legacy_adoption_in_progress, healthy; rejects others.
      for (final r in [
        'control_family_lost',
        'legacy_adoption_in_progress',
        'healthy',
      ]) {
        expect(
          NativeSharedHistoryRead.fromWire({
            'original': orig(r),
            'status': 'outstanding',
          }),
          isA<SharedHistoryOutstanding>(),
          reason: r,
        );
      }
      expect(
        NativeSharedHistoryRead.fromWire({
          'original': orig('archive_orphan'),
          'status': 'outstanding',
        }),
        isA<SharedHistoryUnknown>(),
      );
    });
  });

  group('2. classifyUnboundLegacyUnadoptable (Reason 1/2, Opus N4(b)(c)(e), Neon ④, negative guards)', () {
    test('Reason 1: auth_authority valid 1 row with raw==null (even with DirectKakaoOwner) or mismatched login.tag', () async {
      final dbPath = await _createCommunityDb(
        tempDir,
        fileName: 'r1.db',
        authorityRows: [_validAuthorityRow()],
      );
      final prefs = await SharedPreferences.getInstance();

      // raw == null
      final v1 = await classifyUnboundLegacyUnadoptable(
        snapshotPath: dbPath,
        secure: const FlutterSecureStorage(),
        prefs: prefs,
        authConfig: _testConfig,
      );
      expect(
        v1,
        isA<UnboundLegacyPermanent>().having(
          (v) => v.reason,
          'reason',
          UnboundLegacySourceReason.permanentAuthorityInstanceLost,
        ),
      );

      // raw == null WITH DirectKakaoOwner present → still permanentAuthorityInstanceLost (§2-1 proof).
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.appMode: 'standalone',
        AppPrefsKeys.standaloneUsername: 'official_user_1',
        DirectKakaoOwner.prefsMemberIdKey: '123456789',
      });
      FlutterSecureStorage.setMockInitialValues({
        'local_owner_kakao_accepted_v1': _directAcceptedJson(),
      });
      final v1Direct = await classifyUnboundLegacyUnadoptable(
        snapshotPath: dbPath,
        secure: const FlutterSecureStorage(),
        prefs: await SharedPreferences.getInstance(),
        authConfig: _testConfig,
      );
      expect(
        v1Direct,
        isA<UnboundLegacyPermanent>().having(
          (v) => v.reason,
          'reason',
          UnboundLegacySourceReason.permanentAuthorityInstanceLost,
        ),
      );

      // Different login.tag != row['login_instance']
      FlutterSecureStorage.setMockInitialValues({
        CommunityAuthService.sessionKey: _activeSessionJson(
          userId: _ownerA,
          loginInstance: _loginTagB,
        ),
      });
      final v1MismatchTag = await classifyUnboundLegacyUnadoptable(
        snapshotPath: dbPath,
        secure: const FlutterSecureStorage(),
        prefs: await SharedPreferences.getInstance(),
        authConfig: _testConfig,
      );
      expect(
        v1MismatchTag,
        isA<UnboundLegacyPermanent>().having(
          (v) => v.reason,
          'reason',
          UnboundLegacySourceReason.permanentAuthorityInstanceLost,
        ),
      );
    });

    test('Neon ④: auth_authority login_instance match with owner_id match (notApplicable) vs mismatch (unknown fail-closed)', () async {
      final dbPath = await _createCommunityDb(
        tempDir,
        fileName: 'neon4.db',
        authorityRows: [_validAuthorityRow(ownerId: _ownerA, loginInstance: _loginTagA)],
      );
      final prefs = await SharedPreferences.getInstance();

      // Same login_instance + same owner_id → same phone active session (notApplicable)
      FlutterSecureStorage.setMockInitialValues({
        CommunityAuthService.sessionKey: _activeSessionJson(
          userId: _ownerA,
          loginInstance: _loginTagA,
        ),
      });
      final sameOwner = await classifyUnboundLegacyUnadoptable(
        snapshotPath: dbPath,
        secure: const FlutterSecureStorage(),
        prefs: prefs,
        authConfig: _testConfig,
      );
      expect(sameOwner, isA<UnboundLegacyNotApplicable>());

      // Same login_instance + DIFFERENT owner_id → unknown (fail-closed, Neon ④)
      FlutterSecureStorage.setMockInitialValues({
        CommunityAuthService.sessionKey: _activeSessionJson(
          userId: _ownerB,
          loginInstance: _loginTagA,
        ),
      });
      final differentOwner = await classifyUnboundLegacyUnadoptable(
        snapshotPath: dbPath,
        secure: const FlutterSecureStorage(),
        prefs: prefs,
        authConfig: _testConfig,
      );
      expect(
        differentOwner,
        isA<UnboundLegacyUnknown>().having(
          (v) => v.reason,
          'reason',
          'authority_owner_mismatch',
        ),
      );
    });

    test('Opus N4(b): same-phone reauth_required session returns notApplicable (never opens V4)', () async {
      final r1Db = await _createCommunityDb(
        tempDir,
        fileName: 'reauth_r1.db',
        authorityRows: [_validAuthorityRow()],
      );
      final r2Db = await _createCommunityDb(
        tempDir,
        fileName: 'reauth_r2.db',
        contextRows: [_nonNeutralContextRow()],
      );
      FlutterSecureStorage.setMockInitialValues({
        CommunityAuthService.sessionKey: _reauthRequiredSessionJson(
          userId: _ownerA,
        ),
      });
      final prefs = await SharedPreferences.getInstance();
      for (final path in [r1Db, r2Db]) {
        final verdict = await classifyUnboundLegacyUnadoptable(
          snapshotPath: path,
          secure: const FlutterSecureStorage(),
          prefs: prefs,
          authConfig: _testConfig,
        );
        expect(
          verdict,
          isA<UnboundLegacyNotApplicable>().having(
            (v) => v.reason,
            'reason',
            'reauth_required_permanent_block',
          ),
          reason: path,
        );
      }
    });

    test('Opus N4(c) + integrated scope: neutral 1-row / unattributed 0-row context is adoptable after kakao login; attributed journal with a different dataset is permanent Reason 2', () async {
      final prefs = await SharedPreferences.getInstance();
      for (final includeIncarnation in [true, false]) {
        for (final neutralReason in [
          'mode_unselected',
          'demo_mode',
          'gate:kakao_required',
        ]) {
          final dbPath = await _createCommunityDb(
            tempDir,
            fileName: 'neutral_${includeIncarnation}_${neutralReason.replaceAll(':', '_')}.db',
            includeIncarnation: includeIncarnation,
            contextRows: [_neutralContextRow(neutralReason)],
          );
          expect(
            isNeutralLegacyContextRow(_neutralContextRow(neutralReason)),
            isTrue,
          );
          final verdict = await classifyUnboundLegacyUnadoptable(
            snapshotPath: dbPath,
            secure: const FlutterSecureStorage(),
            prefs: prefs,
            authConfig: _testConfig,
          );
          expect(
            verdict,
            isA<UnboundLegacyNotApplicable>().having(
              (v) => v.reason,
              'reason',
              'adoptable_after_kakao_login',
            ),
            reason: 'inc=$includeIncarnation, reason=$neutralReason',
          );
        }
      }

      // Seed 3 + 통합 규칙: v2.7.5는 공유 화면을 열지 않은 사용자에게 context 0행 DB를
      // 남긴다. 흔적이 지금 안전신문고 dataset과 충돌하지 않으면 「카카오로 로그인」이
      // DirectKakaoOwner를 먼저 기록해 정상 채택되므로 V4를 열지 않는다
      // (readLegacyOwnerScope(requirePositive: false) 성공 → adoptable_after_kakao_login).
      final zeroContextDb = await _createCommunityDb(
        tempDir,
        fileName: 'zero_context.db',
        includeIncarnation: false,
        contextRows: const [],
        sourceJournalRows: const [],
      );
      final zeroVerdict = await classifyUnboundLegacyUnadoptable(
        snapshotPath: zeroContextDb,
        secure: const FlutterSecureStorage(),
        prefs: prefs,
        authConfig: _testConfig,
      );
      expect(
        zeroVerdict,
        isA<UnboundLegacyNotApplicable>().having(
          (v) => v.reason,
          'reason',
          'adoptable_after_kakao_login',
        ),
      );

      // 대조 케이스: context 0행이라도 귀속 source_journal(contributor_fingerprint != NULL)이 있으면
      // 사유 2 영구 거절(permanentPreAuthorityTraceUnadoptable)로 V4를 연다.
      final zeroContextAttributedDb = await _createCommunityDb(
        tempDir,
        fileName: 'zero_context_attributed_journal.db',
        includeIncarnation: false,
        contextRows: const [],
        sourceJournalRows: [_settledAttributedJournalRow()],
      );
      final zeroAttributedVerdict = await classifyUnboundLegacyUnadoptable(
        snapshotPath: zeroContextAttributedDb,
        secure: const FlutterSecureStorage(),
        prefs: prefs,
        authConfig: _testConfig,
      );
      expect(
        zeroAttributedVerdict,
        isA<UnboundLegacyPermanent>().having(
          (v) => v.reason,
          'reason',
          UnboundLegacySourceReason.permanentPreAuthorityTraceUnadoptable,
        ),
      );
    });

    test('Opus N4(e): Reason 2 with >=2 context rows returns unknown (fail-closed)', () async {
      final dbPath = await _createCommunityDb(
        tempDir,
        fileName: 'multi_context.db',
        allowMultipleContextRows: true,
        contextRows: [
          _neutralContextRow('mode_unselected'),
          {'id': 2, 'state': 'inactive', 'inactive_reason': 'demo_mode'},
        ],
      );
      final verdict = await classifyUnboundLegacyUnadoptable(
        snapshotPath: dbPath,
        secure: const FlutterSecureStorage(),
        prefs: await SharedPreferences.getInstance(),
        authConfig: _testConfig,
      );
      expect(
        verdict,
        isA<UnboundLegacyUnknown>().having(
          (v) => v.reason,
          'reason',
          'context_multiple_rows',
        ),
      );
    });

    test('Negative guards: transient states, DirectKakaoOwner in Reason 2, legacy session without tag, reconfirmation 3 keys, storage/session errors', () async {
      final r2Db = await _createCommunityDb(
        tempDir,
        fileName: 'neg_r2.db',
        contextRows: [_nonNeutralContextRow()],
      );

      // secure.readAll() throws → unknown
      expect(
        await classifyUnboundLegacyUnadoptable(
          snapshotPath: r2Db,
          secure: const _ThrowingSecureStorage(),
          prefs: await SharedPreferences.getInstance(),
          authConfig: _testConfig,
        ),
        isA<UnboundLegacyUnknown>(),
      );

      // prefs empty → unknown
      SharedPreferences.setMockInitialValues({});
      expect(
        await classifyUnboundLegacyUnadoptable(
          snapshotPath: r2Db,
          secure: const FlutterSecureStorage(),
          prefs: await SharedPreferences.getInstance(),
          authConfig: _testConfig,
        ),
        isA<UnboundLegacyUnknown>(),
      );

      // Corrupt session JSON → unknown
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.standaloneUsername: 'official_user_1',
      });
      FlutterSecureStorage.setMockInitialValues({
        CommunityAuthService.sessionKey: '{corrupt-json',
      });
      expect(
        await classifyUnboundLegacyUnadoptable(
          snapshotPath: r2Db,
          secure: const FlutterSecureStorage(),
          prefs: await SharedPreferences.getInstance(),
          authConfig: _testConfig,
        ),
        isA<UnboundLegacyUnknown>(),
      );

      // Foreign issuer session → unknown
      FlutterSecureStorage.setMockInitialValues({
        CommunityAuthService.sessionKey: _activeSessionJson(
          userId: _ownerA,
          iss: 'https://foreign.example/auth/v1',
        ),
      });
      expect(
        await classifyUnboundLegacyUnadoptable(
          snapshotPath: r2Db,
          secure: const FlutterSecureStorage(),
          prefs: await SharedPreferences.getInstance(),
          authConfig: _testConfig,
        ),
        isA<UnboundLegacyUnknown>(),
      );

      // Legacy session without tag (login.tag == null) → notApplicable
      FlutterSecureStorage.setMockInitialValues({
        CommunityAuthService.sessionKey: _activeSessionJson(
          userId: _ownerA,
          loginInstance: null,
        ),
      });
      expect(
        await classifyUnboundLegacyUnadoptable(
          snapshotPath: r2Db,
          secure: const FlutterSecureStorage(),
          prefs: await SharedPreferences.getInstance(),
          authConfig: _testConfig,
        ),
        isA<UnboundLegacyNotApplicable>(),
      );

      // dataset == null (empty standaloneUsername) → notApplicable
      FlutterSecureStorage.setMockInitialValues({});
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.appMode: 'standalone',
        AppPrefsKeys.standaloneUsername: '   ',
      });
      expect(
        await classifyUnboundLegacyUnadoptable(
          snapshotPath: r2Db,
          secure: const FlutterSecureStorage(),
          prefs: await SharedPreferences.getInstance(),
          authConfig: _testConfig,
        ),
        isA<UnboundLegacyNotApplicable>(),
      );

      // communityOwnerQuarantined == true → notApplicable
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.standaloneUsername: 'official_user_1',
        AppPrefsKeys.communityOwnerQuarantined: true,
      });
      expect(
        await classifyUnboundLegacyUnadoptable(
          snapshotPath: r2Db,
          secure: const FlutterSecureStorage(),
          prefs: await SharedPreferences.getInstance(),
          authConfig: _testConfig,
        ),
        isA<UnboundLegacyNotApplicable>(),
      );

      // DirectKakaoOwner.hasPreparedMarker → notApplicable
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.standaloneUsername: 'official_user_1',
      });
      FlutterSecureStorage.setMockInitialValues({
        'local_owner_kakao_change_v1:abc': '{}',
      });
      expect(
        await classifyUnboundLegacyUnadoptable(
          snapshotPath: r2Db,
          secure: const FlutterSecureStorage(),
          prefs: await SharedPreferences.getInstance(),
          authConfig: _testConfig,
        ),
        isA<UnboundLegacyNotApplicable>(),
      );

      // pendingLoginBlocksLegacyAdoption → notApplicable
      FlutterSecureStorage.setMockInitialValues({
        AppPrefsKeys.communityPendingLogin: 'invalid-pending-blocks-adoption',
      });
      expect(
        await classifyUnboundLegacyUnadoptable(
          snapshotPath: r2Db,
          secure: const FlutterSecureStorage(),
          prefs: await SharedPreferences.getInstance(),
          authConfig: _testConfig,
        ),
        isA<UnboundLegacyNotApplicable>(),
      );

      // 통합 규칙: DirectKakaoOwner 유무는 판정을 막지 않는다. 흔적의 dataset이
      // 지금 계정과 충돌(r2Db의 context dataset = 'a'*64)하면 로그인 후에도
      // 채택이 실제로 거절되므로 영구(V4)가 맞다.
      FlutterSecureStorage.setMockInitialValues({});
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.standaloneUsername: 'official_user_1',
        DirectKakaoOwner.prefsMemberIdKey: '123456789',
      });
      expect(
        await classifyUnboundLegacyUnadoptable(
          snapshotPath: r2Db,
          secure: const FlutterSecureStorage(),
          prefs: await SharedPreferences.getInstance(),
          authConfig: _testConfig,
        ),
        isA<UnboundLegacyPermanent>().having(
          (v) => v.reason,
          'reason',
          UnboundLegacySourceReason.permanentPreAuthorityTraceUnadoptable,
        ),
      );

      // Reconfirmation 3 meta keys → notApplicable
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.standaloneUsername: 'official_user_1',
      });
      for (final reconfKey in [
        sameAccountResolutionKey,
        officialAccountChangeCompletionKey,
        reconfirmationFenceKey,
      ]) {
        final reconfDb = await _createCommunityDb(
          tempDir,
          fileName: 'reconf_$reconfKey.db',
          authorityRows: [_validAuthorityRow()],
          extraMeta: {reconfKey: '{}'},
        );
        expect(
          await classifyUnboundLegacyUnadoptable(
            snapshotPath: reconfDb,
            secure: const FlutterSecureStorage(),
            prefs: await SharedPreferences.getInstance(),
            authConfig: _testConfig,
          ),
          isA<UnboundLegacyNotApplicable>(),
          reason: reconfKey,
        );
      }

      // Invalid auth_authority row (phase != stable / db_incarnation mismatch) → unknown
      final badAuthDb = await _createCommunityDb(
        tempDir,
        fileName: 'bad_auth.db',
        authorityRows: [_validAuthorityRow(phase: 'transitioning')],
      );
      expect(
        await classifyUnboundLegacyUnadoptable(
          snapshotPath: badAuthDb,
          secure: const FlutterSecureStorage(),
          prefs: await SharedPreferences.getInstance(),
          authConfig: _testConfig,
        ),
        isA<UnboundLegacyUnknown>(),
      );
    });
  });

  group('3. End-to-end B2 & B1-trap 1b, Opus N4(d), 1:1 mutual exclusion, proposal-to-apply transitions', () {
    for (final scenario in [
      (
        label: 'B2 Reason 1 (raw == null)',
        reason: UnboundLegacySourceReason.permanentAuthorityInstanceLost,
        includeIncarnation: true,
        hasAuthority: true,
        session: null as String?,
        nonNeutralContext: false,
        attributedJournal: false,
      ),
      (
        label: 'B2 Reason 1 (mismatched login.tag)',
        reason: UnboundLegacySourceReason.permanentAuthorityInstanceLost,
        includeIncarnation: true,
        hasAuthority: true,
        session: _activeSessionJson(userId: _ownerA, loginInstance: _loginTagB),
        nonNeutralContext: false,
        attributedJournal: false,
      ),
      (
        label: 'B2 Reason 2 (non-neutral context)',
        reason: UnboundLegacySourceReason.permanentPreAuthorityTraceUnadoptable,
        includeIncarnation: true,
        hasAuthority: false,
        session: null as String?,
        nonNeutralContext: true,
        attributedJournal: false,
      ),
      (
        label: 'B2 Reason 2 (attributed source_journal with neutral context)',
        reason: UnboundLegacySourceReason.permanentPreAuthorityTraceUnadoptable,
        includeIncarnation: true,
        hasAuthority: false,
        session: null as String?,
        nonNeutralContext: false,
        attributedJournal: true,
      ),
      (
        label: 'B1-trap 1b (no db_incarnation + auth_authority 0 rows + non-neutral context)',
        reason: UnboundLegacySourceReason.permanentPreAuthorityTraceUnadoptable,
        includeIncarnation: false,
        hasAuthority: false,
        session: null as String?,
        nonNeutralContext: true,
        attributedJournal: false,
      ),
    ]) {
      test('Positive E2E: ${scenario.label}', () async {
        final caseDir = await tempDir.createTemp('e2e-');
        final snapshotDir = Directory(
          p.join(caseDir.path, 'sharing-restart-reads', _captureId),
        )..createSync(recursive: true);
        final snapshotPath = await _createCommunityDb(
          snapshotDir,
          fileName: 'community.db',
          includeIncarnation: scenario.includeIncarnation,
          authorityRows: scenario.hasAuthority ? [_validAuthorityRow()] : const [],
          contextRows: scenario.nonNeutralContext
              ? [_nonNeutralContextRow()]
              : [_neutralContextRow('mode_unselected')],
          sourceJournalRows: scenario.attributedJournal
              ? [_settledAttributedJournalRow()]
              : const [],
        );
        // Simulate personal DB that must remain byte-identical.
        final personalFile = File(p.join(caseDir.path, 'standalone_reports.db'))
          ..writeAsBytesSync(utf8.encode('personal-report-bytes-v1'));
        final personalBefore = personalFile.readAsBytesSync();

        SharedPreferences.setMockInitialValues({
          AppPrefsKeys.appMode: 'standalone',
          AppPrefsKeys.standaloneUsername: 'official_user_1',
          AppPrefsKeys.sharingSelected: true,
        });
        FlutterSecureStorage.setMockInitialValues({
          if (scenario.session != null)
            CommunityAuthService.sessionKey: scenario.session!,
        });

        final requests = SharingRestartRequestStore(
          noBackupRoot: p.join(caseDir.path, 'no_backup'),
        );
        final history = _FakeSharedHistoryChannel(
          store: requests,
          readBuilder: () => SharedHistoryCapture(
            kind: SharedHistoryEvidenceKind.unboundFresh,
            sourceRef: _refA,
            captureId: _captureId,
            snapshotPath: snapshotPath,
          ),
        );
        final service = SharingRestartService(
          android: true,
          native: _FakeNative(
            const NativeEligibilityNotEligible(SharingRestartRefusal.healthy),
          ),
          sharedHistory: history,
          requests: requests,
          authConfig: _testConfig,
          readFacts: () async => _healthyFacts(
            hasIncarnation: scenario.includeIncarnation,
            hasAuthority: scenario.hasAuthority,
          ),
          startupDecision: () => const NotTransferred('same installation'),
          newId: () => _restartId,
          nowSec: () => 1794880000,
        );
        addTearDown(() {
          service.state.dispose();
          service.setupOffer.dispose();
          service.setupBlockedByObligations.dispose();
        });

        // 1. Classic evaluate() stays untouched (healthy → null).
        await service.evaluate();
        expect(service.state.value, isNull);

        // 2. evaluateForSharingSetup() opens V4 unbound offer and updates setupOffer.
        final offer = await service.evaluateForSharingSetup();
        expect(offer, isNotNull);
        expect(offer!.sourceRef, _refA);
        expect(offer.unboundReason, scenario.reason);
        expect(offer.isUnboundLegacy, isTrue);
        expect(service.setupOffer.value, offer);
        expect(service.setupBlockedByObligations.value, isFalse);

        // 3. confirmSharedHistory writes 10-key request.json and clears setupOffer.
        await service.confirmSharedHistory(offer, current: () => true);
        expect(service.setupOffer.value, isNull);
        expect(service.state.value, isA<CommunityRestartPendingRelaunch>());
        final written = (await requests.read() as RestartRequestPresent).record;
        expect(written.isUnboundLegacy, isTrue);
        expect(written.unboundSourceReason, scenario.reason);
        expect(written.toWire().length, 10);
        expect(written.toWire()['eligibility'], unboundLegacyEligibility);
        expect(written.toWire()['sourceReason'], scenario.reason.wire);

        // 4. Cold start via TransferIntakeRunner applies cleanly.
        String? manifest;
        final calls = <String>[];
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        addTearDown(
          () => messenger.setMockMethodCallHandler(_storageChannel, null),
        );
        messenger.setMockMethodCallHandler(_storageChannel, (call) async {
          calls.add(call.method);
          switch (call.method) {
            case 'transferEvidence':
              return _coldStartEvidenceWire(
                manifest: manifest,
                hasIncarnation: scenario.includeIncarnation,
                hasAuthority: scenario.hasAuthority,
              );
            case 'transferRestartInspectHistory':
              return {
                'original': {
                  'verdict': 'not_eligible',
                  'reason': 'healthy',
                  'planPhase': null,
                  'planBound': null,
                },
                'status': 'unbound_fresh',
                'kind': 'unbound_fresh',
                'sourceRef': _refA,
                'captureId': _captureId,
                'snapshotPath': snapshotPath,
                'captureRetryPath': null,
              };
            case 'transferRestartBeginHistory':
              manifest = 'moving';
              return 'started';
            case 'transferRestartResumeHistory':
              return manifest;
            case 'transferQuarantineRecordKeys':
              manifest = 'keysRecorded';
            case 'transferQuarantineComplete':
              manifest = 'complete';
            case 'transferRestartUpdateHistory':
              final args = call.arguments as Map;
              await requests.write(
                SharingRestartRecord.fromWire(
                  jsonDecode(args['request'] as String),
                ),
              );
          }
          return null;
        });

        final outcome = await TransferIntakeRunner(
          android: true,
          restartRequests: requests,
          authConfig: _testConfig,
          readPersonalChange: () async => TransferRead.absent,
          sharedHistoryWriterFence: <T>(Future<T> Function() body) => body(),
        ).run();
        expect(outcome.restart, isA<RestartStepApplied>());
        expect(calls, contains('transferRestartBeginHistory'));
        expect(calls, contains('transferQuarantineMove'));
        expect(calls, contains('transferQuarantineComplete'));

        final finalRecord =
            (await requests.read() as RestartRequestPresent).record;
        expect(finalRecord.state, SharingRestartRequestState.applied);
        expect(finalRecord.unboundSourceReason, scenario.reason);
        expect(finalRecord.toWire().length, 10);

        // Personal DB bytes 100% untouched.
        expect(personalFile.readAsBytesSync(), personalBefore);

        // Fresh CommunityStore opens cleanly afterwards.
        final freshDbPath = p.join(caseDir.path, 'fresh', 'community.db');
        final scopeRoot = p.join(caseDir.path, 'fresh', 'creation-scope');
        Directory(scopeRoot).createSync(recursive: true);
        InstallationIdentityPort.genesisReadForTest =
            () async => const InstallationIdentityPresent(_newInstallId);
        final freshStore = await CommunityStore.open(
          path: freshDbPath,
          factory: databaseFactoryFfi,
          scopeRoot: scopeRoot,
          creation: const CommunityCreation(
            creator: 'main',
            operation: 'startup',
          ),
        );
        addTearDown(() => CommunityStore.closeForTest(freshDbPath));
        expect(await freshStore.meta('db_incarnation'), isNotNull);
        expect(await freshStore.meta('creation_receipt'), isNotNull);
      });
    }

    test('Opus N4(d): Branch B offer -> sourceRef changes to Branch A -> confirm refused -> re-evaluate transitions cleanly without deadlock', () async {
      final snapshotPath = await _createCommunityDb(
        tempDir,
        fileName: 'branch_transition.db',
        authorityRows: [_validAuthorityRow()],
      );
      var currentRef = _refB;
      final requests = SharingRestartRequestStore(
        noBackupRoot: p.join(tempDir.path, 'nb_n4d'),
      );
      final history = _FakeSharedHistoryChannel(
        store: requests,
        readBuilder: () => SharedHistoryCapture(
          kind: SharedHistoryEvidenceKind.unboundFresh,
          sourceRef: currentRef,
          captureId: _captureId,
          snapshotPath: snapshotPath,
        ),
      );
      final service = SharingRestartService(
        android: true,
        native: _FakeNative(
          const NativeEligibilityNotEligible(SharingRestartRefusal.healthy),
        ),
        sharedHistory: history,
        requests: requests,
        authConfig: _testConfig,
        readFacts: () async => _healthyFacts(hasAuthority: true),
        startupDecision: () => const NotTransferred('same installation'),
        newId: () => _restartId,
        nowSec: () => 10,
      );
      addTearDown(() {
        service.state.dispose();
        service.setupOffer.dispose();
        service.setupBlockedByObligations.dispose();
      });

      // Step 1: Branch B (before CampaignControl.get()) produces offerB.
      final offerB = await service.evaluateForSharingSetup();
      expect(offerB?.sourceRef, _refB);

      // Step 2: CampaignControl.get() runs in same process -> sourceRef changes to _refA.
      currentRef = _refA;

      // Step 3: User taps confirm with stale offerB -> rejected, 0 writes, state remains null.
      await service.confirmSharedHistory(offerB!, current: () => true);
      expect(history.confirmCalls, 0);
      expect(service.state.value, isNull);
      expect(await requests.read(), isA<RestartRequestAbsent>());

      // Step 4: Re-evaluation picks up Branch A offerA and confirms cleanly.
      final offerA = await service.evaluateForSharingSetup();
      expect(offerA?.sourceRef, _refA);
      expect(
        offerA?.unboundReason,
        UnboundLegacySourceReason.permanentAuthorityInstanceLost,
      );
      await service.confirmSharedHistory(offerA!, current: () => true);
      expect(history.confirmCalls, 1);
      expect(service.state.value, isA<CommunityRestartPendingRelaunch>());
      final rec = (await requests.read() as RestartRequestPresent).record;
      expect(rec.sourceRef, _refA);
    });

    test('_readSetupOffer 1:1 mutual exclusion & Classic RestartNowHealthy unchanged', () async {
      final snapshotPath = await _createCommunityDb(
        tempDir,
        fileName: 'mutex.db',
        authorityRows: [_validAuthorityRow()],
      );
      final requests = SharingRestartRequestStore(
        noBackupRoot: p.join(tempDir.path, 'nb_mutex'),
      );

      // healthy + absent_family (noPlan / plannedNone) → refused!
      for (final kind in [
        SharedHistoryEvidenceKind.noPlan,
        SharedHistoryEvidenceKind.plannedNone,
      ]) {
        final s = SharingRestartService(
          android: true,
          native: _FakeNative(
            const NativeEligibilityNotEligible(SharingRestartRefusal.healthy),
          ),
          sharedHistory: _FakeSharedHistoryChannel(
            store: requests,
            readBuilder: () => SharedHistoryCapture(
              kind: kind,
              sourceRef: _refA,
              captureId: _captureId,
              snapshotPath: snapshotPath,
            ),
          ),
          requests: requests,
          authConfig: _testConfig,
          readFacts: () async => _healthyFacts(hasAuthority: true),
          startupDecision: () => const NotTransferred('same'),
        );
        expect(await s.evaluateForSharingSetup(), isNull, reason: 'healthy+$kind');
      }

      // controlFamilyLost / legacyAdoptionInProgress + unboundFresh → refused!
      for (final refusal in [
        SharingRestartRefusal.controlFamilyLost,
        SharingRestartRefusal.legacyAdoptionInProgress,
      ]) {
        final s = SharingRestartService(
          android: true,
          native: _FakeNative(NativeEligibilityNotEligible(refusal)),
          sharedHistory: _FakeSharedHistoryChannel(
            store: requests,
            readBuilder: () => SharedHistoryCapture(
              kind: SharedHistoryEvidenceKind.unboundFresh,
              sourceRef: _refA,
              captureId: _captureId,
              snapshotPath: snapshotPath,
            ),
          ),
          requests: requests,
          authConfig: _testConfig,
          readFacts: () async => _healthyFacts(hasAuthority: true),
          startupDecision: () => const NotTransferred('same'),
        );
        expect(
          await s.evaluateForSharingSetup(),
          isNull,
          reason: '$refusal+unboundFresh',
        );
      }

      // Classic judgeRestartOffer / judgeRestartApply RestartNowHealthy unchanged.
      expect(
        judgeRestartOffer(
          const NativeEligibilityNotEligible(SharingRestartRefusal.healthy),
          _healthyFacts(hasAuthority: true),
        ),
        isA<RestartNotOffered>().having(
          (r) => r.reason,
          'reason',
          SharingRestartRefusal.healthy,
        ),
      );
      expect(
        judgeRestartApply(
          requestedVerdict: SharingRestartVerdict.controlRowUnreadable,
          requestedSourceReason: null,
          native: const NativeEligibilityNotEligible(
            SharingRestartRefusal.healthy,
          ),
          facts: _healthyFacts(hasAuthority: true),
        ),
        isA<RestartNowHealthy>(),
      );
    });

    test('Proposal-to-apply cold-start state changes: nowHealthy, sourceReasonChanged, outstanding (0 bytes moved), personalChange', () async {
      final caseDir = await tempDir.createTemp('transitions-');
      final snapshotDir = Directory(
        p.join(caseDir.path, 'sharing-restart-reads', _captureId),
      )..createSync(recursive: true);
      final snapshotPath = await _createCommunityDb(
        snapshotDir,
        fileName: 'community.db',
        authorityRows: [_validAuthorityRow()],
      );
      final requests = SharingRestartRequestStore(
        noBackupRoot: p.join(caseDir.path, 'no_backup'),
      );
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      addTearDown(
        () => messenger.setMockMethodCallHandler(_storageChannel, null),
      );

      Future<(TransferIntakeOutcome, List<String>, SharingRestartRecord)> runCase({
        required Map<String, Object?> inspectReply,
        TransferRead personalChange = TransferRead.absent,
        SharedUploadObligations? uploadOverride,
        Map<String, String> secureValues = const {},
      }) async {
        FlutterSecureStorage.setMockInitialValues(secureValues);
        await requests.write(
          SharingRestartRecord.requestedUnboundLegacy(
            restartId: _restartId,
            sourceRef: _refA,
            sourceReason:
                UnboundLegacySourceReason.permanentAuthorityInstanceLost,
            requestedAtSec: 1,
          ),
        );
        final calls = <String>[];
        messenger.setMockMethodCallHandler(_storageChannel, (call) async {
          calls.add(call.method);
          switch (call.method) {
            case 'transferEvidence':
              return _coldStartEvidenceWire(hasAuthority: true);
            case 'transferRestartInspectHistory':
              return inspectReply;
            case 'transferRestartUpdateHistory':
              final args = call.arguments as Map;
              await requests.write(
                SharingRestartRecord.fromWire(
                  jsonDecode(args['request'] as String),
                ),
              );
          }
          return null;
        });
        final outcome = await TransferIntakeRunner(
          android: true,
          restartRequests: requests,
          authConfig: _testConfig,
          readPersonalChange: () async => personalChange,
          readSharedUpload: uploadOverride == null
              ? null
              : (_) async => uploadOverride,
          sharedHistoryWriterFence: <T>(Future<T> Function() body) => body(),
        ).run();
        final rec = (await requests.read() as RestartRequestPresent).record;
        return (outcome, calls, rec);
      }

      // (a) Became bound / healthy between offer and cold start → nowHealthy, 0 moves.
      final (oHealthy, cHealthy, rHealthy) = await runCase(
        inspectReply: {
          'original': {
            'verdict': 'not_eligible',
            'reason': 'healthy',
            'planPhase': null,
            'planBound': null,
          },
          'status': 'not_applicable',
        },
      );
      expect(
        oHealthy.restart,
        isA<RestartStepNotApplied>().having((s) => s.reason, 'reason', isNull),
      );
      expect(rHealthy.outcome, SharingRestartOutcome.nowHealthy);
      expect(cHealthy, isNot(contains('transferRestartBeginHistory')));
      expect(cHealthy, isNot(contains('transferQuarantineMove')));

      // (b) Session changed to same-phone active session → sourceReasonChanged, 0 moves.
      final (oChanged, cChanged, rChanged) = await runCase(
        inspectReply: {
          'original': {
            'verdict': 'not_eligible',
            'reason': 'healthy',
            'planPhase': null,
            'planBound': null,
          },
          'status': 'unbound_fresh',
          'kind': 'unbound_fresh',
          'sourceRef': _refA,
          'captureId': _captureId,
          'snapshotPath': snapshotPath,
          'captureRetryPath': null,
        },
        secureValues: {
          CommunityAuthService.sessionKey: _activeSessionJson(
            userId: _ownerA,
            loginInstance: _loginTagA,
          ),
        },
      );
      expect(
        oChanged.restart,
        isA<RestartStepNotApplied>().having(
          (s) => s.reason,
          'reason',
          SharingRestartRefusal.sourceReasonChanged,
        ),
      );
      expect(rChanged.outcome, SharedHistoryRestartRefusal.sourceChanged.wire);
      expect(cChanged, isNot(contains('transferRestartBeginHistory')));

      // (c) Outstanding upload appeared → shared_upload_outstanding, 0 moves.
      final (oOut, cOut, rOut) = await runCase(
        inspectReply: {
          'original': {
            'verdict': 'not_eligible',
            'reason': 'healthy',
            'planPhase': null,
            'planBound': null,
          },
          'status': 'unbound_fresh',
          'kind': 'unbound_fresh',
          'sourceRef': _refA,
          'captureId': _captureId,
          'snapshotPath': snapshotPath,
          'captureRetryPath': null,
        },
        uploadOverride: SharedUploadObligations.outstanding,
      );
      expect(
        oOut.restart,
        isA<RestartStepNotApplied>().having(
          (s) => s.reason,
          'reason',
          SharingRestartRefusal.sourceReasonChanged,
        ),
      );
      expect(rOut.outcome, SharedHistoryRestartRefusal.outstanding.wire);
      expect(cOut, isNot(contains('transferRestartBeginHistory')));

      // (d) personalChange != absent → personalAccountChange, 0 moves.
      final (oPersonal, cPersonal, rPersonal) = await runCase(
        inspectReply: const {},
        personalChange: TransferRead.present,
      );
      expect(
        oPersonal.restart,
        isA<RestartStepNotApplied>().having(
          (s) => s.reason,
          'reason',
          SharingRestartRefusal.personalAccountChange,
        ),
      );
      expect(rPersonal.outcome, SharingRestartRefusal.personalAccountChange.wire);
      expect(cPersonal, isNot(contains('transferRestartBeginHistory')));
    });

    test('R1 (D6): cold-start rejects with sourceReasonChanged when snapshot shifts between Reason 1 and Reason 2 under identical sourceRef (0 beginHistory, 0 bytes moved)', () async {
      final caseDir = await tempDir.createTemp('d6-reason-shift-');
      final reason1Dir = Directory(
        p.join(caseDir.path, 'r1', 'sharing-restart-reads', _captureId),
      )..createSync(recursive: true);
      final reason2Dir = Directory(
        p.join(caseDir.path, 'r2', 'sharing-restart-reads', _captureId),
      )..createSync(recursive: true);
      final reason1Snapshot = await _createCommunityDb(
        reason1Dir,
        fileName: 'community.db',
        includeAuthorityTable: true,
        authorityRows: [_validAuthorityRow()],
        contextRows: [_neutralContextRow('mode_unselected')],
      );
      final reason2Snapshot = await _createCommunityDb(
        reason2Dir,
        fileName: 'community.db',
        includeAuthorityTable: false,
        contextRows: [_nonNeutralContextRow()],
      );
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      addTearDown(
        () => messenger.setMockMethodCallHandler(_storageChannel, null),
      );

      for (final shift in [
        (
          label: 'Reason 1 request -> Reason 2 snapshot under same sourceRef',
          requestedReason:
              UnboundLegacySourceReason.permanentAuthorityInstanceLost,
          snapshotPath: reason2Snapshot,
          snapshotHasAuthority: false,
        ),
        (
          label: 'Reason 2 request -> Reason 1 snapshot under same sourceRef',
          requestedReason:
              UnboundLegacySourceReason.permanentPreAuthorityTraceUnadoptable,
          snapshotPath: reason1Snapshot,
          snapshotHasAuthority: true,
        ),
      ]) {
        final requests = SharingRestartRequestStore(
          noBackupRoot: p.join(
            caseDir.path,
            'no_backup_${shift.requestedReason.wire}',
          ),
        );
        await requests.write(
          SharingRestartRecord.requestedUnboundLegacy(
            restartId: _restartId,
            sourceRef: _refA,
            sourceReason: shift.requestedReason,
            requestedAtSec: 1794880000,
          ),
        );
        FlutterSecureStorage.setMockInitialValues({});
        SharedPreferences.setMockInitialValues({
          AppPrefsKeys.appMode: 'standalone',
          AppPrefsKeys.standaloneUsername: 'official_user_1',
        });

        final snapshotBefore = File(shift.snapshotPath).readAsBytesSync();
        String? manifest;
        var beginCalls = 0;
        var moveCalls = 0;
        final calls = <String>[];
        messenger.setMockMethodCallHandler(_storageChannel, (call) async {
          calls.add(call.method);
          switch (call.method) {
            case 'transferEvidence':
              return _coldStartEvidenceWire(
                manifest: manifest,
                hasAuthority: shift.snapshotHasAuthority,
              );
            case 'transferRestartInspectHistory':
              return {
                'original': {
                  'verdict': 'not_eligible',
                  'reason': 'healthy',
                  'planPhase': null,
                  'planBound': null,
                },
                'status': 'unbound_fresh',
                'kind': 'unbound_fresh',
                'sourceRef': _refA,
                'captureId': _captureId,
                'snapshotPath': shift.snapshotPath,
                'captureRetryPath': null,
              };
            case 'transferRestartBeginHistory':
              beginCalls++;
              manifest = 'moving';
              return 'started';
            case 'transferQuarantineMove':
              moveCalls++;
            case 'transferQuarantineRecordKeys':
              manifest = 'keysRecorded';
            case 'transferQuarantineComplete':
              manifest = 'complete';
            case 'transferRestartUpdateHistory':
              final args = call.arguments as Map;
              await requests.write(
                SharingRestartRecord.fromWire(
                  jsonDecode(args['request'] as String),
                ),
              );
          }
          return null;
        });

        final outcome = await TransferIntakeRunner(
          android: true,
          restartRequests: requests,
          authConfig: _testConfig,
          readPersonalChange: () async => TransferRead.absent,
          readSharedUpload: (_) async => SharedUploadObligations.idle,
          sharedHistoryWriterFence: <T>(Future<T> Function() body) => body(),
        ).run();

        expect(
          outcome.restart,
          isA<RestartStepNotApplied>().having(
            (s) => s.reason,
            'reason',
            SharingRestartRefusal.sourceReasonChanged,
          ),
          reason: shift.label,
        );
        expect(beginCalls, 0, reason: shift.label);
        expect(moveCalls, 0, reason: shift.label);
        expect(
          calls,
          isNot(contains('transferRestartBeginHistory')),
          reason: shift.label,
        );
        expect(
          calls,
          isNot(contains('transferQuarantineMove')),
          reason: shift.label,
        );
        expect(
          File(shift.snapshotPath).readAsBytesSync(),
          snapshotBefore,
          reason: '${shift.label}: 0 bytes moved',
        );
        final updated =
            (await requests.read() as RestartRequestPresent).record;
        expect(
          updated.state,
          SharingRestartRequestState.notApplied,
          reason: shift.label,
        );
        expect(
          updated.outcome,
          SharedHistoryRestartRefusal.sourceChanged.wire,
          reason: shift.label,
        );
        expect(
          updated.unboundSourceReason,
          shift.requestedReason,
          reason: shift.label,
        );
      }
    });

    test('setupBlockedByObligations reflects C4 outstanding vs unreadable/reauth_required', () async {
      final dbOut = await _createCommunityDb(
        tempDir,
        fileName: 'c4_out.db',
        authorityRows: [_validAuthorityRow()],
        sourceJournalRows: [
          {
            'event_id': 'ev-unsettled-1',
            'source_report_id': 'SPP-2026-0009',
            'source_revision': 1,
            'event_type': 'upsert',
            'captured_at': '2026-11-01T00:00:00.000Z',
            'capture_trigger': 'sync',
            'schema_version': 1,
            'parser_version': 'mobile-parser-1',
            'payload_json': '{}',
            'payload_sha256': '0' * 64,
            'eligible': 1,
            'personal_save_state': 'saved',
            'local_dataset_id': _oldIncarnation,
            'project_namespace': '0123456789abcdef',
          },
        ],
        outboxRows: [
          {
            'event_id': 'ev-unsettled-1',
            'state': 'pending',
            'enqueued_trigger': 'sync',
            'enqueued_at': '2026-11-01T00:00:00.000Z',
          },
        ],
      );
      final requests = SharingRestartRequestStore(
        noBackupRoot: p.join(tempDir.path, 'nb_c4'),
      );
      final service = SharingRestartService(
        android: true,
        native: _FakeNative(
          const NativeEligibilityNotEligible(SharingRestartRefusal.healthy),
        ),
        sharedHistory: _FakeSharedHistoryChannel(
          store: requests,
          readBuilder: () => SharedHistoryCapture(
            kind: SharedHistoryEvidenceKind.unboundFresh,
            sourceRef: _refA,
            captureId: _captureId,
            snapshotPath: dbOut,
          ),
        ),
        requests: requests,
        authConfig: _testConfig,
        readFacts: () async => _healthyFacts(hasAuthority: true),
        startupDecision: () => const NotTransferred('same'),
      );
      addTearDown(() {
        service.state.dispose();
        service.setupOffer.dispose();
        service.setupBlockedByObligations.dispose();
      });

      // C4 outbox pending → offer is null, setupBlockedByObligations is true!
      expect(await service.evaluateForSharingSetup(), isNull);
      expect(service.setupOffer.value, isNull);
      expect(service.setupBlockedByObligations.value, isTrue);

      // Now switch to reauth_required session → notApplicable BEFORE C4 check,
      // so setupBlockedByObligations is FALSE (shows controlUnverifiableText).
      FlutterSecureStorage.setMockInitialValues({
        CommunityAuthService.sessionKey: _reauthRequiredSessionJson(
          userId: _ownerA,
        ),
      });
      expect(await service.evaluateForSharingSetup(), isNull);
      expect(service.setupOffer.value, isNull);
      expect(service.setupBlockedByObligations.value, isFalse);
    });
  });

  group('4. Opus N4(a): N1 login transition proof test', () {
    for (final seedCase in [
      (
        name: 'B2 seed (raw == null, auth_authority 1 row)',
        hasAuthority: true,
      ),
      (
        name: 'B2 seed (raw == null, auth_authority 0 rows + non-neutral context)',
        hasAuthority: false,
      ),
      (
        name: 'Same-phone raw == null seed (auth_authority 1 row, same kakaoId)',
        hasAuthority: true,
      ),
    ]) {
      test('confirmCandidate -> _changeSession -> ensureInstalled -> adoptUnrecordedStore refuses with legacy_trace_present, producer.apply 0, DB & session unchanged: ${seedCase.name}', () async {
        final caseDir = await tempDir.createTemp('n4a-');
        final dbPath = await _createCommunityDb(
          caseDir,
          fileName: 'community.db',
          includeAuthorityTable: seedCase.hasAuthority,
          authorityRows: seedCase.hasAuthority
              ? [_validAuthorityRow(ownerId: _ownerA, loginInstance: _loginTagA)]
              : const [],
          contextRows: [_nonNeutralContextRow()],
        );
        final scopeRoot = p.join(caseDir.path, 'no_backup', 'creation-scope');
        Directory(scopeRoot).createSync(recursive: true);

        // Snapshot initial DB rows before login attempt.
        Future<(List<Map<String, Object?>>, List<Map<String, Object?>>)>
        readDbState() async {
          final db = await databaseFactoryFfi.openDatabase(
            dbPath,
            options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
          );
          try {
            final auth = seedCase.hasAuthority
                ? await db.rawQuery('SELECT * FROM auth_authority')
                : const <Map<String, Object?>>[];
            final ctx = await db.rawQuery('SELECT * FROM context');
            return (auth, ctx);
          } finally {
            await db.close();
          }
        }

        final (authBefore, ctxBefore) = await readDbState();

        // Real secure storage starts with raw == null (D256 reset / logged out).
        FlutterSecureStorage.setMockInitialValues({});
        SharedPreferences.setMockInitialValues({
          AppPrefsKeys.appMode: 'standalone',
          AppPrefsKeys.standaloneUsername: 'official_user_1',
        });

        final oldBootstrap = AuthCommitFenceBindings.productBootstrap;
        final oldTransitions = AuthCommitFenceBindings.sessionTransitions;
        final oldInstance = CommunityAuthService.instance;
        addTearDown(() {
          AuthCommitFenceBindings.productBootstrap = oldBootstrap;
          AuthCommitFenceBindings.sessionTransitions = oldTransitions;
          CommunityAuthService.instance = oldInstance;
          MainProcessTransferEvidence.resetForTest();
        });

        AuthCommitFenceBindings.sessionTransitions = null;
        final transferEvidence = TransferEvidence.fromWire(
          _coldStartEvidenceWire(hasAuthority: seedCase.hasAuthority),
          expectedSharedFiles: transferSharedFiles,
          sharedPrefsKeys: TransferRead.absent,
        )!;
        MainProcessTransferEvidence.record(
          TransferIntakeOutcome(
            const NotTransferred('same installation'),
            evidence: transferEvidence,
          ),
        );

        final testNative = ControlV2TestNative()..boundDbUuid = null;
        final nativeStatus = (await testNative.invoke('status', {
          'protocol': 2,
        }))!.cast<String, Object?>();

        // Create a valid personal DB so OwnerLegacyIntakeReader reads it cleanly
        // (and rejects with exact `legacy_trace_present`, not `legacy_read_unreadable`).
        final personalDbPath = p.join(caseDir.path, 'standalone_reports.db');
        final personalDb = await databaseFactoryFfi.openDatabase(
          personalDbPath,
          options: OpenDatabaseOptions(singleInstance: false),
        );
        await personalDb.execute(
          'CREATE TABLE sync_meta (key TEXT PRIMARY KEY, value TEXT)',
        );
        await personalDb.insert('sync_meta', {
          'key': 'local_owner_kakao_member_id',
          'value': '123456789',
        });
        await personalDb.close();

        var producerApplyCalls = 0;
        // Real productBootstrap path: never-bound (boundDbUuid == null) runs adoptUnrecordedStore
        // using real OwnerLegacyIntakeReader + judgeLegacyAdoption before returning AuthProductResources.
        AuthCommitFenceBindings.productBootstrap = () async {
          try {
            await adoptUnrecordedStore(
              nativeStatus: nativeStatus,
              logicalStore: dbPath,
              identity: const _AbsentIdentityReader(),
              native: const _AbsentNativeLegacyIntake(),
              owner: OwnerLegacyIntakeReader(
                personalDbPath: personalDbPath,
                authConfig: _testConfig,
                androidOwnerForTest: () async => false,
                documentsDir: caseDir.path,
                accountRecoveryRoot: Directory(
                  p.join(caseDir.path, 'account-recovery'),
                ),
              ),
              transfer: const MainProcessTransferEvidence(),
              recorder: const _UnusedRecorder(),
            );
            throw StateError('unexpected adoption success');
          } on CreationActivationRefused catch (error) {
            // Exact translation in auth_control_adapters.dart:1290-1292.
            throw AuthControlInstallationWait(error.reason, error);
          }
        };

        final fakeHttp = MockClient((req) async {
          if (req.url.path.endsWith('/token')) {
            return http.Response(
              jsonEncode({
                'access_token': _jwt(sub: _ownerA),
                'refresh_token': 'new-refresh-token',
                'token_type': 'bearer',
                'expires_in': 3600,
                'expires_at': DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600,
                'user': {'id': _ownerA},
              }),
              200,
            );
          }
          if (req.url.path.endsWith('/user')) {
            return http.Response.bytes(
              utf8.encode(
                jsonEncode({
                  'id': _ownerA,
                  'email': 'tester@example.test',
                  'user_metadata': {'nickname': '테스터'},
                  'identities': [
                    {
                      'provider': 'kakao',
                      'id': '123456789',
                      'identity_data': {
                        'provider_id': '123456789',
                        'sub': '123456789',
                      },
                    },
                  ],
                }),
              ),
              200,
            );
          }
          return http.Response('', 204);
        });

        final auth = CommunityAuthService(
          config: _testConfig,
          client: fakeHttp,
          storage: const FlutterSecureStorage(),
          launcher: (_) async => true,
        );
        CommunityAuthService.instance = auth;
        addTearDown(auth.state.dispose);

        expect(await auth.startLogin(), CommunityStartOutcome.launched);
        expect(
          await auth.handleCallbackLink(
            '${CommunityAuthConfig.redirectUri}?code=pkce-code',
          ),
          CommunityLinkOutcome.confirmRequired,
        );

        // Actual _confirmCandidateOnce -> _changeSession -> AuthProductLifecycle.ensureInstalled()
        // -> adoptUnrecordedStore() MUST throw AuthControlInstallationWait('legacy_trace_present').
        await expectLater(
          auth.confirmCandidate(),
          throwsA(
            isA<AuthControlInstallationWait>().having(
              (e) => e.code,
              'code',
              'legacy_trace_present',
            ),
          ),
        );

        // producer.apply() never ran; sessionTransitions never installed.
        expect(producerApplyCalls, 0);
        expect(AuthCommitFenceBindings.sessionTransitions, isNull);

        // sessionKey was NEVER written (still null).
        expect(
          await const FlutterSecureStorage().read(
            key: CommunityAuthService.sessionKey,
          ),
          isNull,
        );

        // auth_authority and context rows in community.db are 100% unchanged!
        final (authAfter, ctxAfter) = await readDbState();
        expect(authAfter, authBefore);
        expect(ctxAfter, ctxBefore);
      });
    }
  });

  group('5. S20 FE V4 fixes: P0-1 settled receipt, Seed 3 boundary, P0-2 writer fence', () {
    test('P0-1: B2 Seed 1 with v2.7.5 settled auth_transition_preparation receipt opens V4 offer', () async {
      const opId = '77777777-8888-4999-8aaa-bbbbbbbbbbbb';
      final desc = AuthTransitionTarget.login(_ownerA, _loginTagA).descriptor;
      final dbPath = await _createCommunityDb(
        tempDir,
        fileName: 'seed1_settled_prep.db',
        authorityRows: [
          {
            ..._validAuthorityRow(),
            'last_completed_op_id': opId,
            'last_completed_descriptor': desc,
            'last_completed_generation': 1,
            'last_completed_phase': 'stable',
          },
        ],
        preparationRows: [
          {
            'id': 1,
            'producer_version': 1,
            'db_incarnation': _oldIncarnation,
            'auth_generation': 1,
            'operation_id': opId,
            'descriptor': desc,
          },
        ],
      );
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.appMode: 'standalone',
        AppPrefsKeys.standaloneUsername: 'official_user_1',
      });
      FlutterSecureStorage.setMockInitialValues({});

      final requests = SharingRestartRequestStore(
        noBackupRoot: p.join(tempDir.path, 'nb_seed1'),
      );
      final service = SharingRestartService(
        android: true,
        native: _FakeNative(
          const NativeEligibilityNotEligible(SharingRestartRefusal.healthy),
        ),
        sharedHistory: _FakeSharedHistoryChannel(
          store: requests,
          readBuilder: () => SharedHistoryCapture(
            kind: SharedHistoryEvidenceKind.unboundFresh,
            sourceRef: _refA,
            captureId: _captureId,
            snapshotPath: dbPath,
          ),
        ),
        requests: requests,
        authConfig: _testConfig,
        readFacts: () async => _healthyFacts(hasAuthority: true),
        startupDecision: () => const NotTransferred('same installation'),
      );
      addTearDown(() {
        service.state.dispose();
        service.setupOffer.dispose();
        service.setupBlockedByObligations.dispose();
      });

      final offer = await service.evaluateForSharingSetup();
      expect(offer, isNotNull);
      expect(
        offer!.unboundReason,
        UnboundLegacySourceReason.permanentAuthorityInstanceLost,
      );
      expect(service.setupOffer.value, offer);
      expect(service.setupBlockedByObligations.value, isFalse);
    });

    test('Seed 3 pinned: 0-row context + 0-row source_journal + no auth_authority stays closed (evaluateForSharingSetup == null) on both transferred (unboundFresh) and same phone', () async {
      // Seed 3 요구 판단 정정:
      // (a) v2.7.5:lib/community/community_store.dart:23은 공유 화면을 열지 않은 사용자에게
      //     context 0행 DB를 남긴다(같은 폰·옮긴 폰 모두 owner_creation_record 없음).
      // (b) sharing_setup_screen.dart:708,713 → legacy_adoption_intake.dart:215-228 →
      //     legacy_owner_scope.dart:196,240-303 → legacy_adoption.dart:292-296에서
      //     「카카오로 로그인」만으로 정상 D370 채택(LegacyAdoptionAccepted)되므로
      //     옮겨 온 폰(unboundFresh)에서도 V4 배너로 로그인 버튼을 막지 않는다.
      final dbPath = await _createCommunityDb(
        tempDir,
        fileName: 'seed3_zero_context.db',
        includeIncarnation: true,
        includeAuthorityTable: false,
        contextRows: const [],
        sourceJournalRows: const [],
      );
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.appMode: 'standalone',
        AppPrefsKeys.standaloneUsername: 'official_user_1',
      });
      FlutterSecureStorage.setMockInitialValues({});

      // (1) Transferred: ownerCreationRecord absent -> native returns healthy + unbound_fresh -> V4 stays closed!
      final requestsTransferred = SharingRestartRequestStore(
        noBackupRoot: p.join(tempDir.path, 'nb_seed3_transferred'),
      );
      final transferredService = SharingRestartService(
        android: true,
        native: _FakeNative(
          const NativeEligibilityNotEligible(SharingRestartRefusal.healthy),
        ),
        sharedHistory: _FakeSharedHistoryChannel(
          store: requestsTransferred,
          readBuilder: () => SharedHistoryCapture(
            kind: SharedHistoryEvidenceKind.unboundFresh,
            sourceRef: _refA,
            captureId: _captureId,
            snapshotPath: dbPath,
          ),
        ),
        requests: requestsTransferred,
        authConfig: _testConfig,
        readFacts: () async => _healthyFacts(hasAuthority: false),
        startupDecision: () => const NotTransferred('same installation'),
      );
      addTearDown(() {
        transferredService.state.dispose();
        transferredService.setupOffer.dispose();
        transferredService.setupBlockedByObligations.dispose();
      });
      final offer = await transferredService.evaluateForSharingSetup();
      expect(offer, isNull);
      expect(transferredService.setupOffer.value, isNull);
      expect(transferredService.setupBlockedByObligations.value, isFalse);

      // (2a) Same phone: ownerCreationRecord present -> native returns not_applicable -> V4 stays closed!
      final requestsSameOwner = SharingRestartRequestStore(
        noBackupRoot: p.join(tempDir.path, 'nb_seed3_same_owner'),
      );
      final samePhoneOwnerService = SharingRestartService(
        android: true,
        native: _FakeNative(
          const NativeEligibilityNotEligible(SharingRestartRefusal.healthy),
        ),
        sharedHistory: _FakeSharedHistoryChannel(
          store: requestsSameOwner,
          readBuilder: () => const SharedHistoryNotApplicable(
            NativeEligibilityNotEligible(SharingRestartRefusal.healthy),
          ),
        ),
        requests: requestsSameOwner,
        authConfig: _testConfig,
        readFacts: () async => _healthyFacts(hasAuthority: false),
        startupDecision: () => const NotTransferred('same installation'),
      );
      addTearDown(() {
        samePhoneOwnerService.state.dispose();
        samePhoneOwnerService.setupOffer.dispose();
        samePhoneOwnerService.setupBlockedByObligations.dispose();
      });
      expect(await samePhoneOwnerService.evaluateForSharingSetup(), isNull);
      expect(samePhoneOwnerService.setupOffer.value, isNull);

      // (2b) Same phone: existing control/native history (eligible or controlFamilyLost/legacyAdoptionInProgress)
      // must NOT open an unboundFresh V4 offer!
      for (final nativeEligibility in <NativeRestartEligibility>[
        const NativeEligibilityTarget(
          SharingRestartVerdict.controlRowUnreadable,
        ),
        const NativeEligibilityNotEligible(
          SharingRestartRefusal.controlFamilyLost,
        ),
        const NativeEligibilityNotEligible(
          SharingRestartRefusal.legacyAdoptionInProgress,
        ),
      ]) {
        final req = SharingRestartRequestStore(
          noBackupRoot: p.join(
            tempDir.path,
            'nb_seed3_hist_${nativeEligibility.hashCode}',
          ),
        );
        final svc = SharingRestartService(
          android: true,
          native: _FakeNative(nativeEligibility),
          sharedHistory: _FakeSharedHistoryChannel(
            store: req,
            readBuilder: () => SharedHistoryCapture(
              kind: SharedHistoryEvidenceKind.unboundFresh,
              sourceRef: _refA,
              captureId: _captureId,
              snapshotPath: dbPath,
            ),
          ),
          requests: req,
          authConfig: _testConfig,
          readFacts: () async => _healthyFacts(hasAuthority: false),
          startupDecision: () => const NotTransferred('same installation'),
        );
        addTearDown(() {
          svc.state.dispose();
          svc.setupOffer.dispose();
          svc.setupBlockedByObligations.dispose();
        });
        expect(
          await svc.evaluateForSharingSetup(),
          isNull,
          reason: 'existing control/native history $nativeEligibility must not open unbound V4',
        );
      }
    });

    test('P0-2: _withSharedHistoryWriterFence closes open LocalDbService._db, waits for pending_open without deadlock, and fails closed with RuntimeDiagnostics on real busy', () async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final caseDir = await tempDir.createTemp('p02-fence-');
      final noBackupDir = Directory(p.join(caseDir.path, 'no_backup'))
        ..createSync(recursive: true);
      final prevDbPath = await databaseFactory.getDatabasesPath();
      final ledger = NativeLedger()..attached.add('foreground');
      var exchangeCalls = 0;
      var lockHeld = false;
      var latchHeld = false;
      var latchAcquireCalls = 0;
      var latchReleaseCalls = 0;
      var forceDrainBusy = false;

      final prevDiagEnabled = RuntimeDiagnostics.enabled;
      final prevDiagSink = RuntimeDiagnostics.sink;
      final diagLines = <String>[];
      RuntimeDiagnostics.enabled = true;
      RuntimeDiagnostics.sink = diagLines.add;

      DatabaseStorage.debugNativeBridge = true;
      CreationScopeRoots.debugReset();
      await databaseFactory.setDatabasesPath(caseDir.path);
      final personalPath = await LocalDbService.getDbPath();

      addTearDown(() async {
        LocalDbService.beforeOpenForTest = null;
        await LocalDbService.closeDb();
        CreationScopeRoots.debugReset();
        messenger.setMockMethodCallHandler(AuthSessionWriterLatch.channel, null);
        messenger.setMockMethodCallHandler(DatabaseStorage.channel, null);
        DatabaseStorage.debugNativeBridge = false;
        databaseFactory = databaseFactoryFfi;
        await databaseFactory.setDatabasesPath(prevDbPath);
        RuntimeDiagnostics.enabled = prevDiagEnabled;
        RuntimeDiagnostics.sink = prevDiagSink;
      });

      messenger.setMockMethodCallHandler(AuthSessionWriterLatch.channel, (
        call,
      ) async {
        switch (call.method) {
          case 'authLockSessionAcquire':
            if (latchHeld) return false;
            latchHeld = true;
            latchAcquireCalls++;
            return true;
          case 'authLockSessionRelease':
            latchHeld = false;
            latchReleaseCalls++;
            return null;
          default:
            throw StateError('unexpected latch call: ${call.method}');
        }
      });

      messenger.setMockMethodCallHandler(DatabaseStorage.channel, (call) async {
        final args = (call.arguments as Map?) ?? const {};
        final token = args['token'] as String?;
        switch (call.method) {
          case 'dbNoBackupRoot':
            return noBackupDir.path;
          case 'dbResolve':
            return {'path': args['path'], 'family': args['path']};
          case 'dbConnect':
            return ledger.add('foreground', personalPath, 'connection');
          case 'dbCheck':
            if (!ledger.leases.containsKey(token)) throw StateError('dbCheck');
            return null;
          case 'dbWrite':
            return ledger.add(
              'foreground',
              personalPath,
              'write',
              parent: token,
            );
          case 'dbTag':
            return null;
          case 'dbRelease':
            ledger.release(token!);
            return null;
          case 'dbDrain':
            if (forceDrainBusy) {
              throw PlatformException(
                code: 'DATABASE_BUSY',
                details: const {
                  'method': 'dbDrain',
                  'range': 1,
                  'exchange_other': 1,
                },
              );
            }
            return ledger.add('foreground', personalPath, 'drain');
          case 'dbExchange':
            exchangeCalls++;
            if (ledger.leases.values.any((lease) => lease.kind == 'connection')) {
              throw PlatformException(
                code: 'DATABASE_BUSY',
                details: const {
                  'method': 'dbExchange',
                  'range': 1,
                  'connection_self': 1,
                },
              );
            }
            return ledger.add(
              'foreground',
              personalPath,
              'exchange',
              parent: token,
            );
          case 'holdExclusiveLock':
            lockHeld = true;
            return 'hold-1';
          case 'releaseExclusiveLock':
            lockHeld = false;
            return null;
          default:
            throw StateError('unexpected channel call: ${call.method}');
        }
      });

      databaseFactory = DatabaseStorage.decorateFactory(
        databaseFactoryFfi,
        (coordinated) => coordinated,
      );
      await databaseFactory.setDatabasesPath(caseDir.path);

      // (a) LocalDbService._db is already open (live 'connection' lease in ledger).
      // Bare DatabaseStorage.withExchange would throw DATABASE_BUSY here!
      await LocalDbService.db;
      expect(
        ledger.leases.values.any((lease) => lease.kind == 'connection'),
        isTrue,
      );

      var ranWithClosedDbAndLock = false;
      final exchangeBeforeA = exchangeCalls;
      final resultA = await TransferIntakeRunner.withSharedHistoryWriterFenceForTest(
        () async {
          expect(
            ledger.leases.values.any((lease) => lease.kind == 'connection'),
            isFalse,
          );
          expect(latchHeld, isTrue);
          expect(lockHeld, isTrue);
          ranWithClosedDbAndLock = true;
          return 'ok-open';
        },
      );
      expect(resultA, 'ok-open');
      expect(ranWithClosedDbAndLock, isTrue);
      expect(latchHeld, isFalse);
      expect(lockHeld, isFalse);
      expect(exchangeCalls - exchangeBeforeA, 1);

      // (b) In-flight LocalDbService open (pending_open): waits on waitForPendingOpen()
      // outside AuthSessionWriterLatch without deadlock, then closes DB and runs body.
      await LocalDbService.closeDb();
      final openEntered = Completer<void>();
      final openGate = Completer<void>();
      LocalDbService.beforeOpenForTest = () async {
        if (!openEntered.isCompleted) openEntered.complete();
        await openGate.future;
      };
      final pendingOpen = LocalDbService.db;
      await openEntered.future;
      expect(LocalDbService.openingInProgress, isTrue);

      var fenceDone = false;
      final fenceFuture = TransferIntakeRunner.withSharedHistoryWriterFenceForTest(
        () async => 'ok-after-open',
      ).then((v) {
        fenceDone = true;
        return v;
      });
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(fenceDone, isFalse);
      expect(latchHeld, isFalse);

      openGate.complete();
      await pendingOpen;
      expect(await fenceFuture, 'ok-after-open');
      expect(latchHeld, isFalse);
      LocalDbService.beforeOpenForTest = null;

      // (c) Real non-pending_open DatabaseStorageBusy (N3 contract):
      // (1) rethrows DatabaseStorageBusy fail-closed,
      // (2) body executes 0 times,
      // (3) emits RuntimeDiagnostics.localDb('shared_history_writer_fence', ...)
      //     record (step normalized to 'other' by _localDbSteps whitelist),
      // (4) enters AuthSessionWriterLatch exactly once (no fence-level retry loop,
      //     independent of internal _drainAndroid reclaim retries).
      forceDrainBusy = true;
      diagLines.clear();
      var bodyCallsC = 0;
      final latchAcquireBeforeC = latchAcquireCalls;
      final latchReleaseBeforeC = latchReleaseCalls;
      await expectLater(
        TransferIntakeRunner.withSharedHistoryWriterFenceForTest(() async {
          bodyCallsC++;
          return 'unreachable';
        }),
        throwsA(isA<DatabaseStorageBusy>()),
      );
      expect(bodyCallsC, 0);
      expect(latchAcquireCalls - latchAcquireBeforeC, 1);
      expect(latchReleaseCalls - latchReleaseBeforeC, 1);
      expect(latchHeld, isFalse);
      final fenceDiagLines = diagLines
          .where(
            (line) =>
                line.contains('"event":"localDb"') &&
                line.contains('"stage":"error"') &&
                line.contains('"step":"other"') &&
                line.contains('"error":"busy"') &&
                line.contains('"method":"dbDrain"') &&
                line.contains('"exchange_other":1'),
          )
          .toList();
      expect(
        fenceDiagLines,
        hasLength(1),
        reason: 'expected 1 RuntimeDiagnostics.localDb record from shared_history_writer_fence with busy detail; got $diagLines',
      );
    });

    test('P0-2 (N1): open racing after pre-check rejects with pending_open, waits outside latch once, and succeeds on retry', () async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final caseDir = await tempDir.createTemp('p02-n1-retry-');
      final noBackupDir = Directory(p.join(caseDir.path, 'no_backup'))
        ..createSync(recursive: true);
      final prevDbPath = await databaseFactory.getDatabasesPath();
      final ledger = NativeLedger()..attached.add('foreground');
      var exchangeCalls = 0;
      var fenceExchangeCalls = 0;
      var lockHeld = false;
      var latchHeld = false;
      var latchAcquireCalls = 0;
      var latchReleaseCalls = 0;
      Future<Database>? pendingOpen;
      final openEntered = Completer<void>();
      final openGate = Completer<void>();
      final firstReleaseDone = Completer<void>();

      final prevDiagEnabled = RuntimeDiagnostics.enabled;
      final prevDiagSink = RuntimeDiagnostics.sink;
      final diagLines = <String>[];
      RuntimeDiagnostics.enabled = true;
      RuntimeDiagnostics.sink = diagLines.add;

      DatabaseStorage.debugNativeBridge = true;
      CreationScopeRoots.debugReset();
      await databaseFactory.setDatabasesPath(caseDir.path);
      final personalPath = await LocalDbService.getDbPath();

      addTearDown(() async {
        LocalDbService.beforeOpenForTest = null;
        if (!openGate.isCompleted) openGate.complete();
        if (pendingOpen != null) {
          try {
            await pendingOpen;
          } catch (_) {}
        }
        await LocalDbService.closeDb();
        CreationScopeRoots.debugReset();
        messenger.setMockMethodCallHandler(AuthSessionWriterLatch.channel, null);
        messenger.setMockMethodCallHandler(DatabaseStorage.channel, null);
        DatabaseStorage.debugNativeBridge = false;
        databaseFactory = databaseFactoryFfi;
        await databaseFactory.setDatabasesPath(prevDbPath);
        RuntimeDiagnostics.enabled = prevDiagEnabled;
        RuntimeDiagnostics.sink = prevDiagSink;
      });

      LocalDbService.beforeOpenForTest = () async {
        if (!openEntered.isCompleted) openEntered.complete();
        await openGate.future;
      };

      messenger.setMockMethodCallHandler(AuthSessionWriterLatch.channel, (
        call,
      ) async {
        switch (call.method) {
          case 'authLockSessionAcquire':
            if (latchHeld) return false;
            latchHeld = true;
            latchAcquireCalls++;
            if (latchAcquireCalls == 1) {
              // Start LocalDbService.db AFTER the pre-check at line 550 passed
              // and AFTER entering the latch, forcing withStorageExchange to
              // throw DatabaseStorageBusy({'reason': 'pending_open'}).
              pendingOpen = LocalDbService.db;
              await openEntered.future;
            }
            return true;
          case 'authLockSessionRelease':
            latchHeld = false;
            latchReleaseCalls++;
            if (latchReleaseCalls == 1 && !firstReleaseDone.isCompleted) {
              firstReleaseDone.complete();
            }
            return null;
          default:
            throw StateError('unexpected latch call: ${call.method}');
        }
      });

      messenger.setMockMethodCallHandler(DatabaseStorage.channel, (call) async {
        final args = (call.arguments as Map?) ?? const {};
        final token = args['token'] as String?;
        switch (call.method) {
          case 'dbNoBackupRoot':
            return noBackupDir.path;
          case 'dbResolve':
            return {'path': args['path'], 'family': args['path']};
          case 'dbConnect':
            return ledger.add('foreground', personalPath, 'connection');
          case 'dbCheck':
            if (!ledger.leases.containsKey(token)) throw StateError('dbCheck');
            return null;
          case 'dbWrite':
            return ledger.add(
              'foreground',
              personalPath,
              'write',
              parent: token,
            );
          case 'dbTag':
            return null;
          case 'dbRelease':
            ledger.release(token!);
            return null;
          case 'dbDrain':
            return ledger.add('foreground', personalPath, 'drain');
          case 'dbExchange':
            exchangeCalls++;
            if (latchHeld) fenceExchangeCalls++;
            if (ledger.leases.values.any((lease) => lease.kind == 'connection')) {
              throw PlatformException(
                code: 'DATABASE_BUSY',
                details: const {
                  'method': 'dbExchange',
                  'range': 1,
                  'connection_self': 1,
                },
              );
            }
            return ledger.add(
              'foreground',
              personalPath,
              'exchange',
              parent: token,
            );
          case 'holdExclusiveLock':
            lockHeld = true;
            return 'hold-n1';
          case 'releaseExclusiveLock':
            lockHeld = false;
            return null;
          default:
            throw StateError('unexpected channel call: ${call.method}');
        }
      });

      databaseFactory = DatabaseStorage.decorateFactory(
        databaseFactoryFfi,
        (coordinated) => coordinated,
      );
      await databaseFactory.setDatabasesPath(caseDir.path);
      await LocalDbService.closeDb();
      expect(LocalDbService.openingInProgress, isFalse);

      var bodyCalls = 0;
      var fenceDone = false;
      final fenceFuture = TransferIntakeRunner.withSharedHistoryWriterFenceForTest(
        () async {
          bodyCalls++;
          expect(
            ledger.leases.values.any((lease) => lease.kind == 'connection'),
            isFalse,
          );
          expect(latchHeld, isTrue);
          expect(lockHeld, isTrue);
          return 'ok-after-pending-open-retry';
        },
      ).then((v) {
        fenceDone = true;
        return v;
      });

      // Wait until the first attempt fails with pending_open and releases the
      // session latch before waiting in waitForPendingOpen().
      await firstReleaseDone.future;
      await Future<void>.microtask(() {});
      expect(latchAcquireCalls, 1);
      expect(latchReleaseCalls, 1);
      expect(latchHeld, isFalse);
      expect(fenceDone, isFalse);
      expect(bodyCalls, 0);
      expect(exchangeCalls, 0);
      expect(LocalDbService.openingInProgress, isTrue);

      // Release the racing open; the single retry acquires the latch, closes
      // the newly opened DB handle, and executes body once.
      openGate.complete();
      await pendingOpen;
      expect(await fenceFuture, 'ok-after-pending-open-retry');
      expect(bodyCalls, 1);
      expect(latchAcquireCalls, 2);
      expect(latchReleaseCalls, 2);
      expect(latchHeld, isFalse);
      expect(lockHeld, isFalse);
      expect(fenceExchangeCalls, 1);
      expect(diagLines, isEmpty);
    });
  });

  group('6. R3 + Seed 3: v2.7.5 unshared capture-shaped DB & 0-row context E2E adoption proof', () {
    const memberId = '123456789';
    const captureReportId = 'SPP-2026-V275-1';
    const captureEventId = 'ev-v275-unattributed-1';
    final capturePayloadSha = '0' * 64;

    Map<String, Object?> v275NeutralContextRow() => {
      'id': 1,
      'state': 'inactive',
      'contributor_fingerprint': null,
      'dataset_key': null,
      'connection_id': null,
      'writer_epoch': null,
      'consent_grant_id': null,
      'inactive_reason': 'mode_unselected',
    };

    Map<String, Object?> v275UnattributedJournalRow() => {
      'event_id': captureEventId,
      'project_namespace': projectNamespace(_testConfig.supabaseUrl),
      'local_dataset_id': _oldIncarnation,
      'dataset_key': null,
      'source_report_id': captureReportId,
      'source_revision': 1,
      'event_type': 'completed_observation',
      'captured_at': '2026-10-01T00:00:00.000Z',
      'capture_trigger': 'sync',
      'rebuild_run_id': null,
      'schema_version': 1,
      'parser_version': 'mobile-parser-1',
      'payload_json': '{}',
      'payload_sha256': capturePayloadSha,
      'eligible': 1,
      'contributor_fingerprint': null,
      'connection_id': null,
      'writer_epoch': null,
      'consent_grant_id': null,
      'personal_save_state': 'saved',
      'blocked_reason': 'no_active_context',
    };

    Map<String, Object?> v275DetailStatusRow() => {
      'local_dataset_id': _oldIncarnation,
      'source_report_id': captureReportId,
      'c_now_label': '처리완료',
      'observed_at': '2026-10-01T00:00:00.000Z',
    };

    Map<String, Object?> v275ReportLatestRow() => {
      'local_dataset_id': _oldIncarnation,
      'source_report_id': captureReportId,
      'event_id': captureEventId,
      'payload_sha256': capturePayloadSha,
      'eligible': 1,
      'source_generation': 0,
    };

    Future<String> createPersonalDb(
      Directory dir, {
      String? ownerMemberId,
    }) async {
      final personalDbPath = p.join(dir.path, 'safetyreport.db');
      final db = await databaseFactoryFfi.openDatabase(
        personalDbPath,
        options: OpenDatabaseOptions(singleInstance: false),
      );
      try {
        await db.execute(
          'CREATE TABLE sync_meta (key TEXT PRIMARY KEY, value TEXT)',
        );
        if (ownerMemberId != null) {
          await db.insert('sync_meta', {
            'key': LocalDbService.kakaoMemberMetaKey,
            'value': ownerMemberId,
          });
        }
      } finally {
        await db.close();
      }
      return personalDbPath;
    }

    Future<void> setPersonalOwner(String personalDbPath, String member) async {
      final db = await databaseFactoryFfi.openDatabase(
        personalDbPath,
        options: OpenDatabaseOptions(singleInstance: false),
      );
      try {
        await db.insert(
          'sync_meta',
          {'key': LocalDbService.kakaoMemberMetaKey, 'value': member},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      } finally {
        await db.close();
      }
    }

    Future<String> createV275ShapeDb(
      Directory dir, {
      required String fileName,
      required bool withNeutralContextRow,
      required bool withUnattributedCaptureRows,
    }) => _createCommunityDb(
      dir,
      fileName: fileName,
      includeIncarnation: false,
      includeAuthorityTable: false,
      contextRows: withNeutralContextRow ? [v275NeutralContextRow()] : const [],
      sourceJournalRows: withUnattributedCaptureRows
          ? [v275UnattributedJournalRow()]
          : const [],
      detailStatusRows: withUnattributedCaptureRows
          ? [v275DetailStatusRow()]
          : const [],
      reportLatestRows: withUnattributedCaptureRows
          ? [v275ReportLatestRow()]
          : const [],
      outboxRows: const [],
      extraMeta: {
        'local_dataset_id': _oldIncarnation,
        'next_revision': withUnattributedCaptureRows ? '2' : '1',
      },
    );

    SharingRestartService createSetupService({
      required Directory caseDir,
      required String name,
      required String dbPath,
    }) {
      final requests = SharingRestartRequestStore(
        noBackupRoot: p.join(caseDir.path, 'nb_$name'),
      );
      final service = SharingRestartService(
        android: true,
        native: _FakeNative(
          const NativeEligibilityNotEligible(SharingRestartRefusal.healthy),
        ),
        sharedHistory: _FakeSharedHistoryChannel(
          store: requests,
          readBuilder: () => SharedHistoryCapture(
            kind: SharedHistoryEvidenceKind.unboundFresh,
            sourceRef: _refA,
            captureId: _captureId,
            snapshotPath: dbPath,
          ),
        ),
        requests: requests,
        authConfig: _testConfig,
        readFacts: () async => _healthyFacts(
          hasIncarnation: false,
          hasAuthority: false,
        ),
        startupDecision: () => const NotTransferred('same installation'),
      );
      addTearDown(() {
        service.state.dispose();
        service.setupOffer.dispose();
        service.setupBlockedByObligations.dispose();
      });
      return service;
    }

    const cleanTransfer = LegacyTransferEvidence(
      judgment: LegacyTransferJudgment.notTransferred,
      quarantine: NoQuarantineManifest(),
    );

    final shapes = [
      (
        label: 'neutral 1-row context + unattributed v2.7.5 capture tables',
        withNeutralContextRow: true,
        withUnattributedCaptureRows: true,
      ),
      (
        label: '0-row context + unattributed v2.7.5 capture tables',
        withNeutralContextRow: false,
        withUnattributedCaptureRows: true,
      ),
      (
        label: '0-row context + empty capture tables',
        withNeutralContextRow: false,
        withUnattributedCaptureRows: false,
      ),
    ];

    for (final shape in shapes) {
      test('① Cold start before login + ② Same-phone _confirmLocalOwner -> LegacyAdoptionAccepted: ${shape.label}', () async {
        final caseDir = await tempDir.createTemp('r3-same-');
        final docsDir = Directory(p.join(caseDir.path, 'docs'))
          ..createSync(recursive: true);
        final recoveryRoot = Directory(p.join(caseDir.path, 'account-recovery'))
          ..createSync(recursive: true);
        final dbPath = await createV275ShapeDb(
          caseDir,
          fileName: 'community.db',
          withNeutralContextRow: shape.withNeutralContextRow,
          withUnattributedCaptureRows: shape.withUnattributedCaptureRows,
        );
        final personalDbPath = await createPersonalDb(caseDir);
        final native = await const _AbsentNativeLegacyIntake().read();
        final reader = OwnerLegacyIntakeReader(
          personalDbPath: personalDbPath,
          documentsDir: docsDir.path,
          accountRecoveryRoot: recoveryRoot,
          authConfig: _testConfig,
        );

        // ① Cold start before login: personal.member == null, no DirectKakaoOwner, no session.
        SharedPreferences.setMockInitialValues({
          AppPrefsKeys.appMode: 'standalone',
          AppPrefsKeys.standaloneUsername: 'official_user_1',
        });
        FlutterSecureStorage.setMockInitialValues({});

        final coldOwner = await reader.read(dbPath);
        expect(coldOwner.sameAndroidOwner, isFalse);
        expect(coldOwner.ownerEvidence, isNull);
        final coldJudgment = judgeLegacyAdoption(
          legacyRow: NativeLegacyRow.v275NeverBound,
          native: native,
          owner: coldOwner,
          transfer: cleanTransfer,
        );
        expect(coldJudgment, isA<LegacyAdoptionRejected>());
        expect(
          legacyAdoptionRefusalReason(coldJudgment),
          'legacy_trace_present',
        );

        final coldVerdict = await classifyUnboundLegacyUnadoptable(
          snapshotPath: dbPath,
          secure: const FlutterSecureStorage(),
          prefs: await SharedPreferences.getInstance(),
          authConfig: _testConfig,
        );
        expect(
          coldVerdict,
          isA<UnboundLegacyNotApplicable>().having(
            (v) => v.reason,
            'reason',
            'adoptable_after_kakao_login',
          ),
        );
        final coldService = createSetupService(
          caseDir: caseDir,
          name: 'cold',
          dbPath: dbPath,
        );
        expect(await coldService.evaluateForSharingSetup(), isNull);
        expect(coldService.setupOffer.value, isNull);
        expect(coldService.setupBlockedByObligations.value, isFalse);

        // ② Immediately after same-phone _confirmLocalOwner:
        // adoptOwnerIfEmpty(memberId) + DirectKakaoOwner.accept() (session still absent).
        await setPersonalOwner(personalDbPath, memberId);
        SharedPreferences.setMockInitialValues({
          AppPrefsKeys.appMode: 'standalone',
          AppPrefsKeys.standaloneUsername: 'official_user_1',
          DirectKakaoOwner.prefsMemberIdKey: memberId,
        });
        FlutterSecureStorage.setMockInitialValues({
          'local_owner_kakao_accepted_v1': _directAcceptedJson(
            memberId: memberId,
          ),
        });

        final adoptedOwner = await reader.read(dbPath);
        expect(adoptedOwner.sameAndroidOwner, isTrue);
        expect(adoptedOwner.ownerEvidence, isNotNull);
        expect(adoptedOwner.ownerEvidence!.usesSession, isFalse);
        final adoptedJudgment = judgeLegacyAdoption(
          legacyRow: NativeLegacyRow.v275NeverBound,
          native: native,
          owner: adoptedOwner,
          transfer: cleanTransfer,
        );
        expect(adoptedJudgment, isA<LegacyAdoptionAccepted>());
      });

      test('③ Transferred phone (existing personal.member == M, D256 cleared secure storage) -> same-Kakao reauth -> LegacyAdoptionAccepted: ${shape.label}', () async {
        final caseDir = await tempDir.createTemp('r3-xfer-');
        final docsDir = Directory(p.join(caseDir.path, 'docs'))
          ..createSync(recursive: true);
        final recoveryRoot = Directory(p.join(caseDir.path, 'account-recovery'))
          ..createSync(recursive: true);
        final dbPath = await createV275ShapeDb(
          caseDir,
          fileName: 'community.db',
          withNeutralContextRow: shape.withNeutralContextRow,
          withUnattributedCaptureRows: shape.withUnattributedCaptureRows,
        );
        final personalDbPath = await createPersonalDb(
          caseDir,
          ownerMemberId: memberId,
        );
        final native = await const _AbsentNativeLegacyIntake().read();
        final reader = OwnerLegacyIntakeReader(
          personalDbPath: personalDbPath,
          documentsDir: docsDir.path,
          accountRecoveryRoot: recoveryRoot,
          authConfig: _testConfig,
        );

        // Before reauth: personal.member == M exists in safetyreport.db,
        // but D256 cleared secure storage session and DirectKakaoOwner marker.
        SharedPreferences.setMockInitialValues({
          AppPrefsKeys.appMode: 'standalone',
          AppPrefsKeys.standaloneUsername: 'official_user_1',
        });
        FlutterSecureStorage.setMockInitialValues({});

        final beforeOwner = await reader.read(dbPath);
        expect(beforeOwner.sameAndroidOwner, isFalse);
        expect(beforeOwner.ownerEvidence, isNull);
        final beforeJudgment = judgeLegacyAdoption(
          legacyRow: NativeLegacyRow.v275NeverBound,
          native: native,
          owner: beforeOwner,
          transfer: cleanTransfer,
        );
        expect(beforeJudgment, isA<LegacyAdoptionRejected>());
        expect(
          legacyAdoptionRefusalReason(beforeJudgment),
          'legacy_trace_present',
        );

        final beforeVerdict = await classifyUnboundLegacyUnadoptable(
          snapshotPath: dbPath,
          secure: const FlutterSecureStorage(),
          prefs: await SharedPreferences.getInstance(),
          authConfig: _testConfig,
        );
        expect(
          beforeVerdict,
          isA<UnboundLegacyNotApplicable>().having(
            (v) => v.reason,
            'reason',
            'adoptable_after_kakao_login',
          ),
        );
        final beforeService = createSetupService(
          caseDir: caseDir,
          name: 'xfer_before',
          dbPath: dbPath,
        );
        expect(await beforeService.evaluateForSharingSetup(), isNull);
        expect(beforeService.setupOffer.value, isNull);

        // After _confirmLocalOwner reauth with the same Kakao M: DirectKakaoOwner recorded.
        SharedPreferences.setMockInitialValues({
          AppPrefsKeys.appMode: 'standalone',
          AppPrefsKeys.standaloneUsername: 'official_user_1',
          DirectKakaoOwner.prefsMemberIdKey: memberId,
        });
        FlutterSecureStorage.setMockInitialValues({
          'local_owner_kakao_accepted_v1': _directAcceptedJson(
            memberId: memberId,
          ),
        });

        final afterOwner = await reader.read(dbPath);
        expect(afterOwner.sameAndroidOwner, isTrue);
        expect(afterOwner.ownerEvidence, isNotNull);
        expect(afterOwner.ownerEvidence!.usesSession, isFalse);
        final afterJudgment = judgeLegacyAdoption(
          legacyRow: NativeLegacyRow.v275NeverBound,
          native: native,
          owner: afterOwner,
          transfer: cleanTransfer,
        );
        expect(afterJudgment, isA<LegacyAdoptionAccepted>());
      });
    }

    test('④ Negative contrast: 0-row context + attributed source_journal whose dataset_key is a DIFFERENT dataset (a*64) still opens V4 as permanentPreAuthorityTraceUnadoptable', () async {
      final caseDir = await tempDir.createTemp('r3-neg-');
      final dbPath = await _createCommunityDb(
        caseDir,
        fileName: 'zero_context_attributed.db',
        includeIncarnation: false,
        includeAuthorityTable: false,
        contextRows: const [],
        sourceJournalRows: [_settledAttributedJournalRow()],
        detailStatusRows: [v275DetailStatusRow()],
        reportLatestRows: [v275ReportLatestRow()],
        outboxRows: const [],
        extraMeta: {
          'local_dataset_id': _oldIncarnation,
          'next_revision': '2',
        },
      );
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.appMode: 'standalone',
        AppPrefsKeys.standaloneUsername: 'official_user_1',
      });
      FlutterSecureStorage.setMockInitialValues({});

      final verdict = await classifyUnboundLegacyUnadoptable(
        snapshotPath: dbPath,
        secure: const FlutterSecureStorage(),
        prefs: await SharedPreferences.getInstance(),
        authConfig: _testConfig,
      );
      expect(
        verdict,
        isA<UnboundLegacyPermanent>().having(
          (v) => v.reason,
          'reason',
          UnboundLegacySourceReason.permanentPreAuthorityTraceUnadoptable,
        ),
      );

      final service = createSetupService(
        caseDir: caseDir,
        name: 'neg_attributed',
        dbPath: dbPath,
      );
      final offer = await service.evaluateForSharingSetup();
      expect(offer, isNotNull);
      expect(
        offer!.unboundReason,
        UnboundLegacySourceReason.permanentPreAuthorityTraceUnadoptable,
      );
      expect(service.setupOffer.value, offer);
      expect(service.setupBlockedByObligations.value, isFalse);
    });
  });

  group(
    '7. Integrated Reason 2 owner scope (21 inactive_reasons, Opus probe matrix) & P0-3 snapshot fence',
    () {
      const currentOfficialId = 'official_user_1';
      const currentMember = '123456789';
      const fpA = '0123456789abcdef0123456789abcdef';
      const fpB = 'fedcba9876543210fedcba9876543210';
      final currentDataset = datasetKeyForOfficialId(currentOfficialId);

      Map<String, Object?> scopedContext({
        String state = 'active',
        String? reason,
        String? fingerprint = fpA,
        String? dataset,
        String connection = '11111111-2222-4333-8444-555555555556',
        int writerEpoch = 1,
        String grant = 'grant-1',
      }) => {
        'id': 1,
        'state': state,
        'contributor_fingerprint': fingerprint,
        'connection_id': connection,
        'writer_epoch': writerEpoch,
        'dataset_key': dataset,
        'consent_grant_id': grant,
        'inactive_reason': reason,
      };

      Map<String, Object?> attributedJournal({
        required String dataset,
        String fingerprint = fpA,
        String project = '0123456789abcdef',
      }) => {
        ..._settledAttributedJournalRow(),
        'dataset_key': dataset,
        'contributor_fingerprint': fingerprint,
        'project_namespace': project,
      };

      Future<String> createPersonalDb(
        Directory dir, {
        String? ownerMemberId,
      }) async {
        final personalDbPath = p.join(dir.path, 'safetyreport.db');
        final db = await databaseFactoryFfi.openDatabase(
          personalDbPath,
          options: OpenDatabaseOptions(singleInstance: false),
        );
        try {
          await db.execute(
            'CREATE TABLE sync_meta (key TEXT PRIMARY KEY, value TEXT)',
          );
          if (ownerMemberId != null) {
            await db.insert('sync_meta', {
              'key': LocalDbService.kakaoMemberMetaKey,
              'value': ownerMemberId,
            });
          }
        } finally {
          await db.close();
        }
        return personalDbPath;
      }

      Future<LegacyAdoptionJudgment> judgeAfterDirectKakao({
        required Directory caseDir,
        required String dbPath,
      }) async {
        final personalDbPath = await createPersonalDb(
          caseDir,
          ownerMemberId: currentMember,
        );
        SharedPreferences.setMockInitialValues({
          AppPrefsKeys.appMode: 'standalone',
          AppPrefsKeys.standaloneUsername: currentOfficialId,
          DirectKakaoOwner.prefsMemberIdKey: currentMember,
        });
        FlutterSecureStorage.setMockInitialValues({
          'local_owner_kakao_accepted_v1': _directAcceptedJson(
            memberId: currentMember,
          ),
        });
        final docsDir = Directory(p.join(caseDir.path, 'docs'))
          ..createSync(recursive: true);
        final recoveryRoot = Directory(p.join(caseDir.path, 'recovery'))
          ..createSync(recursive: true);
        final reader = OwnerLegacyIntakeReader(
          personalDbPath: personalDbPath,
          documentsDir: docsDir.path,
          accountRecoveryRoot: recoveryRoot,
          authConfig: _testConfig,
        );
        final native = await const _AbsentNativeLegacyIntake().read();
        final owner = await reader.read(dbPath);
        return judgeLegacyAdoption(
          legacyRow: NativeLegacyRow.v275NeverBound,
          native: native,
          owner: owner,
          transfer: const LegacyTransferEvidence(
            judgment: LegacyTransferJudgment.notTransferred,
            quarantine: NoQuarantineManifest(),
          ),
        );
      }

      Future<(Directory, String)> buildScopeDb({
        required String name,
        Map<String, Object?>? context,
        Map<String, Object?>? journal,
      }) async {
        final caseDir = await tempDir.createTemp(name);
        final dbPath = await _createCommunityDb(
          caseDir,
          fileName: 'community.db',
          includeIncarnation: false,
          includeAuthorityTable: false,
          contextRows: [?context],
          sourceJournalRows: [?journal],
          extraMeta: {'local_dataset_id': _oldIncarnation, 'next_revision': '1'},
        );
        return (caseDir, dbPath);
      }

      test(
        '21 v2.7.5 inactive_reasons: classify -> NotApplicable(adoptable_after_kakao_login) and DirectKakao adoption -> LegacyAdoptionAccepted',
        () async {
          const reasons = [
            'mode_unselected',
            'demo_mode',
            'client_mode',
            'gate:kakao_required',
            'gate:config_invalid',
            'gate:needs_foreground',
            'gate:consent_required',
            'gate:verification_required',
            'gate:suspended',
            'server_consent_required',
            'consent_revoked',
            'cloud_unavailable',
            'official_account_change',
            'official_account_mismatch',
            'official_account_change_required',
            'update_required',
            'client_account_mismatch',
            'writer:reconnect_failed',
            'activation_failed',
            'database_exchange',
            'database_exchange_recovery',
          ];
          for (final reason in reasons) {
            final (caseDir, dbPath) = await buildScopeDb(
              name: 'r21-${reason.replaceAll(':', '_')}-',
              context: scopedContext(
                state: 'inactive',
                reason: reason,
                dataset: currentDataset,
              ),
            );
            SharedPreferences.setMockInitialValues({
              AppPrefsKeys.appMode: 'standalone',
              AppPrefsKeys.standaloneUsername: currentOfficialId,
            });
            FlutterSecureStorage.setMockInitialValues({});

            final verdict = await classifyUnboundLegacyUnadoptable(
              snapshotPath: dbPath,
              secure: const FlutterSecureStorage(),
              prefs: await SharedPreferences.getInstance(),
              authConfig: _testConfig,
            );
            expect(
              verdict,
              isA<UnboundLegacyNotApplicable>().having(
                (v) => v.reason,
                'reason',
                'adoptable_after_kakao_login',
              ),
              reason: reason,
            );

            final judgment = await judgeAfterDirectKakao(
              caseDir: caseDir,
              dbPath: dbPath,
            );
            expect(judgment, isA<LegacyAdoptionAccepted>(), reason: reason);
          }
        },
      );

      test(
        'Opus probe matrix ①~④: matching-dataset traces are NotApplicable and DirectKakao adoption is Accepted',
        () async {
          final shapes = <({
            String label,
            Map<String, Object?>? context,
            Map<String, Object?>? journal,
          })>[
            (
              label: '① active context + attributed journal (current dataset)',
              context: scopedContext(state: 'active', dataset: currentDataset),
              journal: attributedJournal(dataset: currentDataset),
            ),
            (
              label: '② 0-row context + attributed journal (current dataset)',
              context: null,
              journal: attributedJournal(dataset: currentDataset),
            ),
            (
              label: '③ active context only (current dataset)',
              context: scopedContext(state: 'active', dataset: currentDataset),
              journal: null,
            ),
            (
              label: '④ inactive context with fingerprint only (current dataset)',
              context: scopedContext(
                state: 'inactive',
                reason: 'gate:config_invalid',
                fingerprint: fpA,
                dataset: currentDataset,
              ),
              journal: null,
            ),
          ];
          for (final shape in shapes) {
            final (caseDir, dbPath) = await buildScopeDb(
              name: 'matrix-ok-',
              context: shape.context,
              journal: shape.journal,
            );
            SharedPreferences.setMockInitialValues({
              AppPrefsKeys.appMode: 'standalone',
              AppPrefsKeys.standaloneUsername: currentOfficialId,
            });
            FlutterSecureStorage.setMockInitialValues({});

            final verdict = await classifyUnboundLegacyUnadoptable(
              snapshotPath: dbPath,
              secure: const FlutterSecureStorage(),
              prefs: await SharedPreferences.getInstance(),
              authConfig: _testConfig,
            );
            expect(
              verdict,
              isA<UnboundLegacyNotApplicable>().having(
                (v) => v.reason,
                'reason',
                'adoptable_after_kakao_login',
              ),
              reason: shape.label,
            );

            final judgment = await judgeAfterDirectKakao(
              caseDir: caseDir,
              dbPath: dbPath,
            );
            expect(
              judgment,
              isA<LegacyAdoptionAccepted>(),
              reason: shape.label,
            );
          }
        },
      );

      test(
        'Opus probe matrix ⑤: differing dataset or conflicting fingerprints is Permanent and stays Rejected after DirectKakao',
        () async {
          final shapes = <({
            String label,
            Map<String, Object?>? context,
            Map<String, Object?> journal,
          })>[
            (
              label: 'active context + journal with different dataset a*64',
              context: scopedContext(state: 'active', dataset: currentDataset),
              journal: attributedJournal(dataset: 'a' * 64),
            ),
            (
              label: '0-row context + journal with different dataset a*64',
              context: null,
              journal: attributedJournal(dataset: 'a' * 64),
            ),
            (
              label: 'two distinct valid fingerprints conflict',
              context: scopedContext(
                state: 'active',
                dataset: currentDataset,
                fingerprint: fpA,
              ),
              journal: attributedJournal(
                dataset: currentDataset,
                fingerprint: fpB,
              ),
            ),
          ];
          for (final shape in shapes) {
            final (caseDir, dbPath) = await buildScopeDb(
              name: 'matrix-conflict-',
              context: shape.context,
              journal: shape.journal,
            );
            SharedPreferences.setMockInitialValues({
              AppPrefsKeys.appMode: 'standalone',
              AppPrefsKeys.standaloneUsername: currentOfficialId,
            });
            FlutterSecureStorage.setMockInitialValues({});

            final verdict = await classifyUnboundLegacyUnadoptable(
              snapshotPath: dbPath,
              secure: const FlutterSecureStorage(),
              prefs: await SharedPreferences.getInstance(),
              authConfig: _testConfig,
            );
            expect(
              verdict,
              isA<UnboundLegacyPermanent>().having(
                (v) => v.reason,
                'reason',
                UnboundLegacySourceReason.permanentPreAuthorityTraceUnadoptable,
              ),
              reason: shape.label,
            );

            final judgment = await judgeAfterDirectKakao(
              caseDir: caseDir,
              dbPath: dbPath,
            );
            expect(
              judgment,
              isA<LegacyAdoptionRejected>(),
              reason: shape.label,
            );
          }
        },
      );

      test(
        'Opus probe matrix ⑥: malformed fingerprint/dataset is Unknown(legacy_scope_malformed) and adoption stays Rejected',
        () async {
          final shapes = <({String label, Map<String, Object?> context})>[
            (
              label: 'malformed fingerprint bad-fp',
              context: scopedContext(
                state: 'active',
                dataset: currentDataset,
                fingerprint: 'bad-fp',
              ),
            ),
            (
              label: 'malformed dataset not-sha256',
              context: scopedContext(
                state: 'active',
                dataset: 'not-sha256',
              ),
            ),
          ];
          for (final shape in shapes) {
            final (caseDir, dbPath) = await buildScopeDb(
              name: 'matrix-malformed-',
              context: shape.context,
            );
            SharedPreferences.setMockInitialValues({
              AppPrefsKeys.appMode: 'standalone',
              AppPrefsKeys.standaloneUsername: currentOfficialId,
            });
            FlutterSecureStorage.setMockInitialValues({});

            final verdict = await classifyUnboundLegacyUnadoptable(
              snapshotPath: dbPath,
              secure: const FlutterSecureStorage(),
              prefs: await SharedPreferences.getInstance(),
              authConfig: _testConfig,
            );
            expect(
              verdict,
              isA<UnboundLegacyUnknown>().having(
                (v) => v.reason,
                'reason',
                'legacy_scope_malformed',
              ),
              reason: shape.label,
            );

            final judgment = await judgeAfterDirectKakao(
              caseDir: caseDir,
              dbPath: dbPath,
            );
            expect(
              judgment,
              isA<LegacyAdoptionRejected>(),
              reason: shape.label,
            );
          }
        },
      );

      test(
        'Opus probe matrix ⑦: login.member differs from personalMember is Permanent',
        () async {
          final (_, dbPath) = await buildScopeDb(
            name: 'matrix-member-mismatch-',
            context: null,
          );
          SharedPreferences.setMockInitialValues({
            AppPrefsKeys.appMode: 'standalone',
            AppPrefsKeys.standaloneUsername: currentOfficialId,
          });
          FlutterSecureStorage.setMockInitialValues({
            CommunityAuthService.sessionKey: _activeSessionJson(
              userId: _ownerA,
              kakaoId: '111111111',
            ),
          });

          final verdict = await classifyUnboundLegacyUnadoptable(
            snapshotPath: dbPath,
            secure: const FlutterSecureStorage(),
            prefs: await SharedPreferences.getInstance(),
            authConfig: _testConfig,
            personalMember: '222222222',
          );
          expect(
            verdict,
            isA<UnboundLegacyPermanent>().having(
              (v) => v.reason,
              'reason',
              UnboundLegacySourceReason.permanentPreAuthorityTraceUnadoptable,
            ),
          );
        },
      );

      test(
        'Opus probe matrix ⑧: Reason 1 authority row + raw==null is Permanent and stays Rejected after DirectKakao',
        () async {
          final caseDir = await tempDir.createTemp('matrix-r1-');
          final dbPath = await _createCommunityDb(
            caseDir,
            fileName: 'community.db',
            authorityRows: [_validAuthorityRow()],
          );
          SharedPreferences.setMockInitialValues({
            AppPrefsKeys.appMode: 'standalone',
            AppPrefsKeys.standaloneUsername: currentOfficialId,
          });
          FlutterSecureStorage.setMockInitialValues({});

          final verdict = await classifyUnboundLegacyUnadoptable(
            snapshotPath: dbPath,
            secure: const FlutterSecureStorage(),
            prefs: await SharedPreferences.getInstance(),
            authConfig: _testConfig,
          );
          expect(
            verdict,
            isA<UnboundLegacyPermanent>().having(
              (v) => v.reason,
              'reason',
              UnboundLegacySourceReason.permanentAuthorityInstanceLost,
            ),
          );

          final judgment = await judgeAfterDirectKakao(
            caseDir: caseDir,
            dbPath: dbPath,
          );
          expect(judgment, isA<LegacyAdoptionRejected>());
        },
      );

      test(
        'P0-3: OWNER read-only snapshot is classified and cold-start applied under a closed community fence (no TransferQuarantinePending)',
        () async {
          final messenger = TestDefaultBinaryMessengerBinding
              .instance
              .defaultBinaryMessenger;
          // Snapshots are built BEFORE the Android debug bridge is enabled so
          // CommunityStore.open (which consults the same fence) still seeds them.
          final reason1Dir = Directory(
            p.join(
              tempDir.path,
              'fence-reason1',
              'sharing-restart-reads',
              _captureId,
            ),
          )..createSync(recursive: true);
          final reason2Dir = Directory(
            p.join(
              tempDir.path,
              'fence-reason2',
              'sharing-restart-reads',
              _captureId,
            ),
          )..createSync(recursive: true);
          final reason1Path = await _createCommunityDb(
            reason1Dir,
            fileName: 'community.db',
            authorityRows: [_validAuthorityRow()],
          );
          final reason2Path = await _createCommunityDb(
            reason2Dir,
            fileName: 'community.db',
            includeIncarnation: false,
            includeAuthorityTable: false,
            contextRows: [_nonNeutralContextRow()],
          );
          expect(p.basename(reason1Path), 'community.db');
          expect(p.basename(reason2Path), 'community.db');

          final requests = SharingRestartRequestStore(
            noBackupRoot: p.join(tempDir.path, 'nb_fence'),
          );

          DatabaseStorage.debugNativeBridge = true;
          addTearDown(() => DatabaseStorage.debugNativeBridge = false);
          addTearDown(
            () => messenger.setMockMethodCallHandler(_storageChannel, null),
          );

          var manifest = 'moving';
          Future<Object?> mock(MethodCall call) async {
            switch (call.method) {
              case TransferChannel.communityOpenAllowed:
                // The transferred-in shared family is not quarantined: every
                // Dart-side open of `community.db` must be refused.
                return false;
              case 'transferEvidence':
                return _coldStartEvidenceWire(hasAuthority: true);
              case 'transferRestartInspectHistory':
                return {
                  'original': {
                    'verdict': 'not_eligible',
                    'reason': 'healthy',
                    'planPhase': null,
                    'planBound': null,
                  },
                  'status': 'unbound_fresh',
                  'kind': 'unbound_fresh',
                  'sourceRef': _refA,
                  'captureId': _captureId,
                  'snapshotPath': reason1Path,
                  'captureRetryPath': null,
                };
              case 'transferRestartBeginHistory':
                manifest = 'moving';
                return 'started';
              case 'transferRestartResumeHistory':
                return manifest;
              case 'transferQuarantineRecordKeys':
                manifest = 'keysRecorded';
                return null;
              case 'transferQuarantineComplete':
                manifest = 'complete';
                return null;
              case 'transferRestartUpdateHistory':
                final args = call.arguments as Map;
                await requests.write(
                  SharingRestartRecord.fromWire(
                    jsonDecode(args['request'] as String),
                  ),
                );
                return null;
              default:
                return null;
            }
          }
          messenger.setMockMethodCallHandler(_storageChannel, mock);

          SharedPreferences.setMockInitialValues({
            AppPrefsKeys.appMode: 'standalone',
            AppPrefsKeys.standaloneUsername: currentOfficialId,
          });
          FlutterSecureStorage.setMockInitialValues({});

          // 사유 1 and 사유 2 both classify normally; reverting to
          // openAppDatabase would surface TransferQuarantinePending as
          // UnboundLegacyUnknown('snapshot_read_failed') instead.
          final reason1 = await classifyUnboundLegacyUnadoptable(
            snapshotPath: reason1Path,
            secure: const FlutterSecureStorage(),
            prefs: await SharedPreferences.getInstance(),
            authConfig: _testConfig,
          );
          expect(
            reason1,
            isA<UnboundLegacyPermanent>().having(
              (v) => v.reason,
              'reason',
              UnboundLegacySourceReason.permanentAuthorityInstanceLost,
            ),
          );
          final reason2 = await classifyUnboundLegacyUnadoptable(
            snapshotPath: reason2Path,
            secure: const FlutterSecureStorage(),
            prefs: await SharedPreferences.getInstance(),
            authConfig: _testConfig,
          );
          expect(
            reason2,
            isA<UnboundLegacyPermanent>().having(
              (v) => v.reason,
              'reason',
              UnboundLegacySourceReason.permanentPreAuthorityTraceUnadoptable,
            ),
          );

          await requests.write(
            SharingRestartRecord.requestedUnboundLegacy(
              restartId: _restartId,
              sourceRef: _refA,
              sourceReason:
                  UnboundLegacySourceReason.permanentAuthorityInstanceLost,
              requestedAtSec: 1,
            ),
          );
          final outcome = await TransferIntakeRunner(
            android: true,
            restartRequests: requests,
            authConfig: _testConfig,
            readPersonalChange: () async => TransferRead.absent,
            readSharedUpload: (_) async => SharedUploadObligations.idle,
            sharedHistoryWriterFence: <T>(Future<T> Function() body) => body(),
            installationIdentity: () async => const InstallationIdentityAbsent(),
            creationRecord: () async => const CreationRecordAbsent(),
          ).run();
          expect(outcome.restart, isA<RestartStepApplied>());
          final applied =
              (await requests.read() as RestartRequestPresent).record;
          expect(applied.state, SharingRestartRequestState.applied);
          expect(
            applied.unboundSourceReason,
            UnboundLegacySourceReason.permanentAuthorityInstanceLost,
          );
        },
      );
    },
  );

  group('6. v2.7.5 v3 shared end-to-end SharingRestartService.evaluateForSharingSetup (P0-4)', () {
    final dataset = 'a' * 64;
    const prepOpId = '77777777-8888-4999-8aaa-bbbbbbbbbbbb';
    const time = '2026-12-02T00:00:00.000Z';

    String fingerprint(String owner) => sha256
        .convert(utf8.encode('sr-community-account|v1|$owner'))
        .toString()
        .substring(0, 32);

    Future<String> seedRealV275Db({
      required String passPhase,
      bool consentPending = false,
      Map<String, String> extraMeta = const {},
    }) async {
      final caseDir = await tempDir.createTemp('p04-e2e-');
      final snapshotDir = Directory(
        p.join(caseDir.path, 'sharing-restart-reads', _captureId),
      )..createSync(recursive: true);

      const local = _oldIncarnation;
      const connection = 'conn-p04';
      const grant = 'grant-p04';
      const epoch = 1;
      final fp = fingerprint(_ownerA);
      final base = sha256
          .convert(
            utf8.encode(
              [_ownerA, fp, dataset, local, connection, epoch, grant].join(
                '␟',
              ),
            ),
          )
          .toString()
          .substring(0, 32);
      final passId = '$base#1';
      final job = 'consent_catchup:$fp:$grant:$dataset';
      final jobpSuffix = sha256
          .convert(utf8.encode(job))
          .toString()
          .substring(0, 32);
      final descriptor = AuthTransitionTarget.login(
        _ownerA,
        _loginTagA,
      ).descriptor;

      final meta = <String, String>{
        'last_status_work_at': '2026-12-10T23:01:52.296466Z',
        'raw_backfill_pace': jsonEncode({
          'day': '2026-12-10',
          'fg': 3,
          'bg': 1,
        }),
        'raw_backfill_progress_call': jsonEncode({
          'day': '2026-12-10',
          'at': 17,
          'key': jsonEncode([
            'uploading',
            null,
            null,
            'ok',
            true,
            false,
            false,
          ]),
        }),
        'upload_pause': jsonEncode({
          'paused': true,
          'resume_at': null,
          'wake_at': null,
          'message': '점검 중',
          'source': 'status',
          'saved_at': 123,
        }),
        'cloud_availability:0123456789abcdef': time,
        'cloud_availability:0123456789abcdef:failures': '2',
        'v3_activation:$_ownerA/$dataset': jsonEncode({
          'since': time,
          'contributor_fingerprint': fp,
        }),
        'ccpass:$passId': jsonEncode({
          'v': 3,
          'ver': 1,
          'binding': {
            'owner_id': _ownerA,
            'fp': fp,
            'dataset': dataset,
            'local': local,
            'connection': connection,
            'epoch': epoch,
            'grant': grant,
          },
          'job': job,
          'phase': passPhase,
          'cursor': '',
          'count': 0,
          'rebind_done': false,
          'created_at': time,
        }),
        'ccpassk:$base': '1',
        'ccjobp:$jobpSuffix': jsonEncode([passId]),
        'ccrate:${'c' * 64}': jsonEncode({
          'rolls': [0, 1],
        }),
        'ccm:$passId:SPP-2026-0001:${'d' * 64}': _restartId,
        ...extraMeta,
      };
      if (consentPending) meta['consent_record_pending_v1'] = 'a' * 32;

      return _createCommunityDb(
        snapshotDir,
        fileName: 'community.db',
        authorityRows: [
          {
            ..._validAuthorityRow(),
            'last_completed_op_id': prepOpId,
            'last_completed_descriptor': descriptor,
            'last_completed_generation': 1,
            'last_completed_phase': 'stable',
          },
        ],
        preparationRows: [
          {
            'id': 1,
            'producer_version': 1,
            'db_incarnation': _oldIncarnation,
            'auth_generation': 1,
            'operation_id': prepOpId,
            'descriptor': descriptor,
          },
        ],
        extraMeta: meta,
      );
    }

    Future<SharingRestartService> serviceWith(String snapshotPath) async {
      final requests = SharingRestartRequestStore(
        noBackupRoot: p.join(
          tempDir.path,
          'nb-p04-${DateTime.now().microsecondsSinceEpoch}',
        ),
      );
      final service = SharingRestartService(
        android: true,
        native: _FakeNative(
          const NativeEligibilityNotEligible(SharingRestartRefusal.healthy),
        ),
        sharedHistory: _FakeSharedHistoryChannel(
          store: requests,
          readBuilder: () => SharedHistoryCapture(
            kind: SharedHistoryEvidenceKind.unboundFresh,
            sourceRef: _refA,
            captureId: _captureId,
            snapshotPath: snapshotPath,
          ),
        ),
        requests: requests,
        authConfig: _testConfig,
        readFacts: () async => _healthyFacts(hasAuthority: true),
        startupDecision: () => const NotTransferred('same installation'),
      );
      addTearDown(() {
        service.state.dispose();
        service.setupOffer.dispose();
        service.setupBlockedByObligations.dispose();
      });
      return service;
    }

    test('all obligations complete opens V4 offer and unblocks setup', () async {
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.appMode: 'standalone',
        AppPrefsKeys.standaloneUsername: 'official_user_1',
      });
      FlutterSecureStorage.setMockInitialValues({});
      final service = await serviceWith(await seedRealV275Db(passPhase: 'done'));

      final offer = await service.evaluateForSharingSetup();
      expect(offer, isA<SharingSetupRestartOffer>());
      expect(
        offer!.unboundReason,
        UnboundLegacySourceReason.permanentAuthorityInstanceLost,
      );
      expect(offer.isUnboundLegacy, isTrue);
      expect(service.setupOffer.value, offer);
      expect(service.setupBlockedByObligations.value, isFalse);
    });

    test('unfinished ccpass keeps C4 blocked', () async {
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.appMode: 'standalone',
        AppPrefsKeys.standaloneUsername: 'official_user_1',
      });
      FlutterSecureStorage.setMockInitialValues({});
      final service = await serviceWith(
        await seedRealV275Db(passPhase: 'rebinding'),
      );

      expect(await service.evaluateForSharingSetup(), isNull);
      expect(service.setupOffer.value, isNull);
      expect(service.setupBlockedByObligations.value, isTrue);
    });

    test('pending consent record keeps C4 blocked', () async {
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.appMode: 'standalone',
        AppPrefsKeys.standaloneUsername: 'official_user_1',
      });
      FlutterSecureStorage.setMockInitialValues({});
      final service = await serviceWith(
        await seedRealV275Db(passPhase: 'done', consentPending: true),
      );

      expect(await service.evaluateForSharingSetup(), isNull);
      expect(service.setupOffer.value, isNull);
      expect(service.setupBlockedByObligations.value, isTrue);
    });

    test('damaged v3_activation fails closed without C4 block', () async {
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.appMode: 'standalone',
        AppPrefsKeys.standaloneUsername: 'official_user_1',
      });
      FlutterSecureStorage.setMockInitialValues({});
      final service = await serviceWith(
        await seedRealV275Db(
          passPhase: 'done',
          extraMeta: {'v3_activation:$_ownerA/$dataset': jsonEncode({'since': 'broken'})},
        ),
      );

      expect(await service.evaluateForSharingSetup(), isNull);
      expect(service.setupOffer.value, isNull);
      expect(service.setupBlockedByObligations.value, isFalse);
    });

    test('damaged last_status_work_at fails closed without C4 block', () async {
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.appMode: 'standalone',
        AppPrefsKeys.standaloneUsername: 'official_user_1',
      });
      FlutterSecureStorage.setMockInitialValues({});
      final service = await serviceWith(
        await seedRealV275Db(
          passPhase: 'done',
          extraMeta: {'last_status_work_at': 'not-a-time'},
        ),
      );

      expect(await service.evaluateForSharingSetup(), isNull);
      expect(service.setupOffer.value, isNull);
      expect(service.setupBlockedByObligations.value, isFalse);
    });
  });

  group('8. Opus 2nd review A-1/A-2: revoke_pending C4 block & operational personal-member read', () {
    const currentOfficialId = 'official_user_1';
    const sessionMember = '999999999';
    const personalOwnerMember = '123456789';
    final currentDataset = datasetKeyForOfficialId(currentOfficialId);
    final sessionFingerprint = sha256
        .convert(utf8.encode('sr-community-account|v1|$_ownerA'))
        .toString()
        .substring(0, 32);

    Map<String, Object?> attributedJournalRow() => {
      ..._settledAttributedJournalRow(),
      'dataset_key': currentDataset,
      'contributor_fingerprint': sessionFingerprint,
      'project_namespace': projectNamespace(_testConfig.supabaseUrl),
    };

    Future<String> createPersonalDb(
      Directory dir, {
      required String member,
    }) async {
      final personalDbPath = p.join(dir.path, 'safetyreport.db');
      final db = await databaseFactoryFfi.openDatabase(
        personalDbPath,
        options: OpenDatabaseOptions(singleInstance: false),
      );
      try {
        await db.execute(
          'CREATE TABLE sync_meta (key TEXT PRIMARY KEY, value TEXT)',
        );
        await db.insert('sync_meta', {
          'key': LocalDbService.kakaoMemberMetaKey,
          'value': member,
        });
      } finally {
        await db.close();
      }
      return personalDbPath;
    }

    SharingRestartService serviceFor({
      required Directory caseDir,
      required String name,
      required String dbPath,
      required String personalDbPath,
      Future<SharedUploadObligations> Function(String?)? readSharedUpload,
    }) {
      final requests = SharingRestartRequestStore(
        noBackupRoot: p.join(caseDir.path, 'nb_$name'),
      );
      final service = SharingRestartService(
        android: true,
        native: _FakeNative(
          const NativeEligibilityNotEligible(SharingRestartRefusal.healthy),
        ),
        sharedHistory: _FakeSharedHistoryChannel(
          store: requests,
          readBuilder: () => SharedHistoryCapture(
            kind: SharedHistoryEvidenceKind.unboundFresh,
            sourceRef: _refA,
            captureId: _captureId,
            snapshotPath: dbPath,
          ),
        ),
        requests: requests,
        authConfig: _testConfig,
        readFacts: () async => _healthyFacts(
          hasIncarnation: false,
          hasAuthority: false,
        ),
        startupDecision: () => const NotTransferred('same installation'),
        readSharedUpload: readSharedUpload,
        readPersonalMember: () => readPersonalKakaoMemberForRestart(
          personalDbPath: personalDbPath,
        ),
      );
      addTearDown(() {
        service.state.dispose();
        service.setupOffer.dispose();
        service.setupBlockedByObligations.dispose();
      });
      return service;
    }

    test(
      'A-1: revoke_pending is Permanent and the real obligation read blocks setup with C4 (setupBlockedByObligations true)',
      () async {
        final caseDir = await tempDir.createTemp('a1-revoke-');
        final dbPath = await _createCommunityDb(
          caseDir,
          fileName: 'community.db',
          includeIncarnation: false,
          includeAuthorityTable: false,
          extraMeta: {
            'revoke_pending': jsonEncode({
              'grant_id': null,
              'account': sessionFingerprint,
              'attempts': 0,
              'next_attempt_at': 0,
            }),
          },
        );
        final personalDbPath = await createPersonalDb(
          caseDir,
          member: personalOwnerMember,
        );
        SharedPreferences.setMockInitialValues({
          AppPrefsKeys.appMode: 'standalone',
          AppPrefsKeys.standaloneUsername: currentOfficialId,
        });
        FlutterSecureStorage.setMockInitialValues({});

        final verdict = await classifyUnboundLegacyUnadoptable(
          snapshotPath: dbPath,
          secure: const FlutterSecureStorage(),
          prefs: await SharedPreferences.getInstance(),
          authConfig: _testConfig,
        );
        expect(
          verdict,
          isA<UnboundLegacyPermanent>().having(
            (v) => v.reason,
            'reason',
            UnboundLegacySourceReason.permanentPreAuthorityTraceUnadoptable,
          ),
        );

        // 실제 readSharedHistoryRestartEvidence 를 쓴다(스텁 금지). revoke_pending
        // 이 outstanding 이므로 V4 offer 는 열리지 않고 C4 안내 차단 경로에 닿는다.
        final service = serviceFor(
          caseDir: caseDir,
          name: 'a1',
          dbPath: dbPath,
          personalDbPath: personalDbPath,
        );
        final offer = await service.evaluateForSharingSetup();
        expect(offer, isNull);
        expect(service.setupOffer.value, isNull);
        expect(service.setupBlockedByObligations.value, isTrue);
      },
    );

    test(
      'A-2: tagged session member != personal DB owner -> operational Permanent offer & cold-start RestartStepApplied',
      () async {
        final caseDir = await tempDir.createTemp('a2-mismatch-');
        final snapshotDir = Directory(
          p.join(caseDir.path, 'sharing-restart-reads', _captureId),
        )..createSync(recursive: true);
        final dbPath = await _createCommunityDb(
          snapshotDir,
          fileName: 'community.db',
          includeIncarnation: false,
          includeAuthorityTable: false,
          sourceJournalRows: [attributedJournalRow()],
        );
        final personalDbPath = await createPersonalDb(
          caseDir,
          member: personalOwnerMember,
        );
        SharedPreferences.setMockInitialValues({
          AppPrefsKeys.appMode: 'standalone',
          AppPrefsKeys.standaloneUsername: currentOfficialId,
        });
        FlutterSecureStorage.setMockInitialValues({
          CommunityAuthService.sessionKey: _activeSessionJson(
            userId: _ownerA,
            kakaoId: sessionMember,
          ),
        });

        final service = serviceFor(
          caseDir: caseDir,
          name: 'a2',
          dbPath: dbPath,
          personalDbPath: personalDbPath,
          readSharedUpload: (_) async => SharedUploadObligations.idle,
        );
        final offer = await service.evaluateForSharingSetup();
        expect(offer, isA<SharingSetupRestartOffer>());
        expect(
          offer!.unboundReason,
          UnboundLegacySourceReason.permanentPreAuthorityTraceUnadoptable,
        );

        // 콜드 스타트도 같은 readPersonalKakaoMemberForRestart 경로로 재판정한다.
        final requests = SharingRestartRequestStore(
          noBackupRoot: p.join(caseDir.path, 'nb_a2_cold'),
        );
        await requests.write(
          SharingRestartRecord.requestedUnboundLegacy(
            restartId: _restartId,
            sourceRef: _refA,
            sourceReason:
                UnboundLegacySourceReason.permanentPreAuthorityTraceUnadoptable,
            requestedAtSec: 1,
          ),
        );
        final messenger = TestDefaultBinaryMessengerBinding
            .instance
            .defaultBinaryMessenger;
        String? manifest;
        Future<Object?> mock(MethodCall call) async {
          switch (call.method) {
            case TransferChannel.communityOpenAllowed:
              return false;
            case 'transferEvidence':
              return _coldStartEvidenceWire(
                manifest: manifest,
                hasAuthority: false,
              );
            case 'transferRestartInspectHistory':
              return {
                'original': {
                  'verdict': 'not_eligible',
                  'reason': 'healthy',
                  'planPhase': null,
                  'planBound': null,
                },
                'status': 'unbound_fresh',
                'kind': 'unbound_fresh',
                'sourceRef': _refA,
                'captureId': _captureId,
                'snapshotPath': dbPath,
                'captureRetryPath': null,
              };
            case 'transferRestartBeginHistory':
              manifest = 'moving';
              return 'started';
            case 'transferRestartResumeHistory':
              return manifest;
            case 'transferQuarantineRecordKeys':
              manifest = 'keysRecorded';
              return null;
            case 'transferQuarantineComplete':
              manifest = 'complete';
              return null;
            case 'transferRestartUpdateHistory':
              final args = call.arguments as Map;
              await requests.write(
                SharingRestartRecord.fromWire(
                  jsonDecode(args['request'] as String),
                ),
              );
              return null;
            default:
              return null;
          }
        }

        DatabaseStorage.debugNativeBridge = true;
        addTearDown(() => DatabaseStorage.debugNativeBridge = false);
        addTearDown(
          () => messenger.setMockMethodCallHandler(_storageChannel, null),
        );
        messenger.setMockMethodCallHandler(_storageChannel, mock);

        final outcome = await TransferIntakeRunner(
          android: true,
          restartRequests: requests,
          authConfig: _testConfig,
          readPersonalChange: () async => TransferRead.absent,
          readSharedUpload: (_) async => SharedUploadObligations.idle,
          readPersonalMember: () => readPersonalKakaoMemberForRestart(
            personalDbPath: personalDbPath,
          ),
          sharedHistoryWriterFence: <T>(Future<T> Function() body) => body(),
          installationIdentity: () async => const InstallationIdentityAbsent(),
          creationRecord: () async => const CreationRecordAbsent(),
        ).run();
        expect(outcome.restart, isA<RestartStepApplied>());
        final applied =
            (await requests.read() as RestartRequestPresent).record;
        expect(applied.state, SharingRestartRequestState.applied);
      },
    );

    test(
      'A-2 contrast: matching personal DB owner stays adoptable (setup null) and malformed owner fails closed',
      () async {
        final caseDir = await tempDir.createTemp('a2-match-');
        final dbPath = await _createCommunityDb(
          caseDir,
          fileName: 'community.db',
          includeIncarnation: false,
          includeAuthorityTable: false,
          sourceJournalRows: [attributedJournalRow()],
        );
        final personalDbPath = await createPersonalDb(
          caseDir,
          member: sessionMember,
        );
        SharedPreferences.setMockInitialValues({
          AppPrefsKeys.appMode: 'standalone',
          AppPrefsKeys.standaloneUsername: currentOfficialId,
        });
        FlutterSecureStorage.setMockInitialValues({
          CommunityAuthService.sessionKey: _activeSessionJson(
            userId: _ownerA,
            kakaoId: sessionMember,
          ),
        });

        final verdict = await classifyUnboundLegacyUnadoptable(
          snapshotPath: dbPath,
          secure: const FlutterSecureStorage(),
          prefs: await SharedPreferences.getInstance(),
          authConfig: _testConfig,
          readPersonalMember: () => readPersonalKakaoMemberForRestart(
            personalDbPath: personalDbPath,
          ),
        );
        expect(
          verdict,
          isA<UnboundLegacyNotApplicable>().having(
            (v) => v.reason,
            'reason',
            'adoptable_after_kakao_login',
          ),
        );
        final service = serviceFor(
          caseDir: caseDir,
          name: 'a2_match',
          dbPath: dbPath,
          personalDbPath: personalDbPath,
          readSharedUpload: (_) async => SharedUploadObligations.idle,
        );
        expect(await service.evaluateForSharingSetup(), isNull);
        expect(service.setupOffer.value, isNull);
        expect(service.setupBlockedByObligations.value, isFalse);

        // 손상된 개인 DB 주인 값은 형식 이상이므로 fail-closed(Unknown)다.
        final malformedDir = await tempDir.createTemp('a2-malformed-');
        final malformedDbPath = await createPersonalDb(
          malformedDir,
          member: 'not-a-member',
        );
        final malformed = await classifyUnboundLegacyUnadoptable(
          snapshotPath: dbPath,
          secure: const FlutterSecureStorage(),
          prefs: await SharedPreferences.getInstance(),
          authConfig: _testConfig,
          readPersonalMember: () => readPersonalKakaoMemberForRestart(
            personalDbPath: malformedDbPath,
          ),
        );
        expect(malformed, isA<UnboundLegacyUnknown>());
      },
    );
  });
}

final class _AbsentIdentityReader implements CreationIdentityReader {
  const _AbsentIdentityReader();

  @override
  Future<CreationIdentityRead> readCurrent() async =>
      const CreationIdentityAbsent();
}

final class _AbsentNativeLegacyIntake implements NativeLegacyIntakeSource {
  const _AbsentNativeLegacyIntake();

  @override
  Future<NativeRecoveryIntake> read() async => NativeRecoveryIntake.fromWire({
    'version': 1,
    'reads': {
      'nativeValidControlRow': 'absent',
      'creatorReceipt': 'absent',
      'activationTrace': 'absent',
      'currentGenerationTrace': 'absent',
    },
  });
}

final class _UnusedRecorder implements LegacyAdoptionRecorder {
  const _UnusedRecorder();

  @override
  Future<String> recordAdoption({
    required String logicalStore,
    required LegacyAdoptionAccepted accepted,
    required NativeLegacyRow legacyRow,
    required NativeRecoveryIntake native,
    required OwnerLegacyIntake owner,
    required LegacyTransferEvidence transfer,
  }) async => throw StateError('recordAdoption must not run on refusal');
}
