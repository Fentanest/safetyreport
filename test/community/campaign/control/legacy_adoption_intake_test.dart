// D228/D244/D246 OWNER intake reader (D) fail-first.
// 실제 저장소에서 OwnerLegacyIntake 10키를 엄격 판독: present/absent/
// unreadable/malformed. 읽기 실패를 absent로 낮추지 않는다.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/status_verification.dart';
import 'package:safetyreport/community/upload/upload_background.dart';
import 'package:safetyreport/community/campaign/control/control_recovery_types.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption_intake.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption_store.dart';
import 'package:safetyreport/community/campaign/control/creation_activation.dart';
import 'package:safetyreport/community/creation_scope_record.dart';
import 'package:safetyreport/community/installation_identity_port.dart';
import 'package:safetyreport/community/campaign/control/legacy_owner_scope.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/community/reconfirmation/reconfirmation_record.dart';
import 'package:safetyreport/services/control_bootstrap_inspection.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/gate_state.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../sharing_fixture.dart';
import '../../upload_background_test.dart' show Tokens;
import '../../../support/auth_protocol_adapter.dart';

const _kept = '66666666-6666-4666-8666-666666666666';

RecoveryIntakeReadStatus _read(Map<String, RecoveryIntakeReadStatus> m, String k) => m[k]!;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late String personalPath;
  late Directory docsDir;
  late Directory recoveryRoot;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = await Directory.systemTemp.createTemp('sr_legacy_intake_');
    await databaseFactory.setDatabasesPath(dir.path);
    docsDir = await Directory('${dir.path}/docs').create();
    recoveryRoot = await Directory('${dir.path}/recovery').create();
  });

  tearDownAll(() async => dir.delete(recursive: true));

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    await LocalDbService.closeDb().catchError((_) {});
    personalPath = await LocalDbService.getDbPath();
    final f = File(personalPath);
    if (await f.exists()) await f.delete();
    final db = await databaseFactory.openDatabase(personalPath);
    await db.execute(
      'CREATE TABLE sync_meta (key TEXT PRIMARY KEY, value TEXT)',
    );
    await db.close();
  });

  tearDown(() async {
    await LocalDbService.closeDb().catchError((_) {});
  });

  /// v2.7.5 모양 community.db: base표 전부 + 중립 meta + D250 중립 행.
  Future<String> seedClean({String? incarnation}) async {
    final path =
        '${dir.path}/community-${DateTime.now().microsecondsSinceEpoch}.db';
    final db = await databaseFactory.openDatabase(path);
    await db.execute('CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)');
    await db.execute(
      'CREATE TABLE context (id INTEGER PRIMARY KEY CHECK (id = 1), state TEXT NOT NULL, contributor_fingerprint TEXT, connection_id TEXT, writer_epoch INTEGER, dataset_key TEXT, consent_grant_id TEXT, policy_version TEXT, consent_text_sha256 TEXT, source_app TEXT, source_mode TEXT, verified_at TEXT, inactive_reason TEXT)',
    );
    for (final t in [
      'source_journal (event_id TEXT PRIMARY KEY, local_dataset_id TEXT, project_namespace TEXT, dataset_key TEXT, contributor_fingerprint TEXT, connection_id TEXT, consent_grant_id TEXT, blocked_reason TEXT)',
      'outbox (event_id TEXT PRIMARY KEY)',
      'report_latest (a TEXT)',
      'report_latest_staging (a TEXT)',
      'detail_status (a TEXT)',
      'upload_runs (run_id TEXT PRIMARY KEY)',
      'schedule_runs (a TEXT)',
      'leases (name TEXT PRIMARY KEY, owner TEXT NOT NULL, until TEXT NOT NULL)',
      'rebuild_jobs (run_id TEXT PRIMARY KEY)',
      'rebuild_items (run_id TEXT NOT NULL)',
      'upload_control (scope TEXT PRIMARY KEY)',
    ]) {
      await db.execute('CREATE TABLE IF NOT EXISTS $t');
    }
    await db.insert('meta', {'key': 'schema_version', 'value': '5'});
    await db.insert('meta', {
      'key': 'local_dataset_id',
      'value': 'local-test-dataset',
    });
    await db.insert('meta', {'key': 'next_revision', 'value': '1'});
    await db.insert('meta', {'key': 'dataset_history', 'value': '[]'});
    if (incarnation != null) {
      await db.insert('meta', {'key': 'db_incarnation', 'value': incarnation});
    }
    await db.insert('context', {'id': 1, 'state': 'inactive', 'inactive_reason': 'mode_unselected'});
    await db.close();
    SharedPreferences.setMockInitialValues({
      'community_gate_cache_v1': jsonEncode({
        'state': 'mode_unselected',
        'owner': null,
        'last_success_at': null,
        'verified_at': 0,
      }),
    });
    return path;
  }

  Future<OwnerLegacyIntake> read(String communityPath) =>
      OwnerLegacyIntakeReader(
        personalDbPath: personalPath,
        documentsDir: docsDir.path,
        accountRecoveryRoot: recoveryRoot,
      ).read(communityPath);

  test('bad pending fence is refused and retained D422 keeps its own path', () async {
    final path = await seedClean();
    final auth = CommunityAuthService(config: CommunityAuthConfig.validate(
      url: 'https://fixture.example', key: 'publishable',
    ));
    final reader = OwnerLegacyIntakeReader(personalDbPath: personalPath);
    Future<PendingAccountChangeIntake?> pending() => reader.readPendingAccountChange(
      shared: path, personalPath: personalPath, username: 'fixture', auth: auth,
    );
    Future<void> write(String key, String value) async {
      final db = await databaseFactory.openDatabase(path);
      try {
        await db.insert('meta', {'key': key, 'value': value},
          conflictAlgorithm: ConflictAlgorithm.replace);
      } finally {
        await db.close();
      }
    }
    expect(await pending(), isNull);
    for (final malformed in ['{', '{"v":1,"remote_disposition":"pending"}']) {
      await write(reconfirmationFenceKey, malformed);
      await expectLater(pending(), throwsA(isA<PendingAccountChangeRejected>().having(
        (e) => e.failure, 'failure', PendingAccountChangeFailure.invalid,
      )));
    }
    await write(reconfirmationKey, '{');
    expect(await pending(), isNull);
  });

  group('Android original owner evidence', () {
    const member = '12345';
    const owner = '550e8400-e29b-41d4-a716-446655440000';
    const local = '8f0cb022-70e1-43c5-8425-121609431017';
    const older = '607b9308-af31-4747-9644-4f3e7b1217a5';
    const issuer = 'https://fixture.example';
    final config = CommunityAuthConfig.validate(
      url: issuer,
      key: 'publishable',
    );
    final dataset = datasetKeyForOfficialId('fixture_user');

    String session({
      String audience = owner,
      String issuerValue = issuer,
      String kakao = member,
      String tag = 'fixture',
    }) => jsonEncode({
      'v': 1,
      'state': 'active',
      'user_id': owner,
      'kakao_id': kakao,
      'connected_at': '2026-01-01T00:00:00Z',
      'expires_at': 50,
      'refresh_token': tag,
      'access_token':
          'fixture.${base64UrlEncode(utf8.encode(jsonEncode({'iss': '$issuerValue/auth/v1', 'sub': audience})))}.fixture',
    });

    Future<String> original() async {
      final path = await seedClean();
      final community = await databaseFactory.openDatabase(path);
      await community.update('meta', {
        'value': local,
      }, where: "key='local_dataset_id'");
      await community.close();
      final personal = await databaseFactory.openDatabase(personalPath);
      await personal.insert('sync_meta', {
        'key': LocalDbService.kakaoMemberMetaKey,
        'value': member,
      });
      await personal.close();
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(AppPrefsKeys.standaloneUsername, 'fixture_user');
      return path;
    }

    Future<void> journal(
      String path, {
      String datasetId = local,
      String? fingerprint,
    }) async {
      final db = await databaseFactory.openDatabase(path);
      await db.insert('source_journal', {
        'event_id': '$datasetId-${fingerprint ?? 'ok'}',
        'local_dataset_id': datasetId,
        'project_namespace': projectNamespace(issuer),
        'dataset_key': dataset,
        'contributor_fingerprint': fingerprint ?? normalContributor(owner),
      });
      await db.close();
    }

    Future<OwnerLegacyIntake> android(String path) => OwnerLegacyIntakeReader(
      personalDbPath: personalPath,
      documentsDir: docsDir.path,
      accountRecoveryRoot: recoveryRoot,
      authConfig: config,
    ).read(path);

    Future<void> unattributedJournal(
      String path, {
      String? datasetKey,
      String? fingerprint,
      String? connection,
      String? grant,
    }) async {
      final db = await databaseFactory.openDatabase(path);
      try {
        await db.insert('source_journal', {
          'event_id': newUuidV4(),
          'local_dataset_id': local,
          'project_namespace': projectNamespace(issuer),
          'dataset_key': datasetKey,
          'contributor_fingerprint': fingerprint,
          'connection_id': connection,
          'consent_grant_id': grant,
          'blocked_reason': 'no_active_context',
        });
      } finally {
        await db.close();
      }
    }

    Future<LegacyOwnerScope> scope(String path) async {
      final db = await databaseFactory.openDatabase(path);
      try {
        return await readLegacyOwnerScope(
          db,
          login: LegacyOwnerLogin.read(session(), config)!,
          dataset: dataset,
          requirePositive: true,
          bindLegacyLogin: false,
        );
      } finally {
        await db.close();
      }
    }

    Matcher refusesScope(String reason) =>
        throwsA(isA<FormatException>().having((e) => e.message, 'reason', reason));

    Future<String> with197ProducerRows() async {
      final path = await original();
      final db = await databaseFactory.openDatabase(path);
      try {
        await db.insert('meta', {
          'key': 'raw_backfill_unstick',
          'value': '2026-10-22.1',
        });
        await db.insert('leases', {
          'name': 'raw_backfill',
          'owner': 'raw-backfill:0f8fad5b-d9cb-469f-a165-70867728950e',
          'until': '2026-10-22T04:00:00.000Z',
        });
      } finally {
        await db.close();
      }
      return path;
    }

    final native = NativeRecoveryIntake.fromWire({
      'version': 1,
      'reads': {
        'nativeValidControlRow': 'absent',
        'creatorReceipt': 'absent',
        'activationTrace': 'absent',
        'currentGenerationTrace': 'absent',
      },
    });
    const transfer = LegacyTransferEvidence(
      judgment: LegacyTransferJudgment.notTransferred,
      quarantine: NoQuarantineManifest(),
    );
    LegacyAdoptionJudgment judge(OwnerLegacyIntake intake) =>
        judgeLegacyAdoption(
          legacyRow: NativeLegacyRow.v275NeverBound,
          native: native,
          owner: intake,
          transfer: transfer,
        );

    Matcher malformed(String key) => isA<LegacyAdoptionRejected>()
        .having((v) => v.source, 'read', key)
        .having((v) => v.status, 'status', RecoveryIntakeReadStatus.malformed);

    Future<void> markSameOwner() async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(DirectKakaoOwner.prefsMemberIdKey, member);
    }

    test(
      '197 rows participate in verified owner adoption, its stored reads and recheck',
      () async {
        final path = await with197ProducerRows();
        final previousSink = RuntimeDiagnostics.sink;
        final lines = <String>[];
        RuntimeDiagnostics.sink = lines.add;
        addTearDown(() => RuntimeDiagnostics.sink = previousSink);
        final unverified = await android(path);
        expect(unverified.sameAndroidOwner, isFalse);
        expect(unverified.adoptionReads, unverified.reads);
        expect(judge(unverified), malformed('recoveryHistory'));
        Map diagnostics(String line) =>
            jsonDecode(line.substring(RuntimeDiagnostics.tag.length + 1)) as Map;
        final unverifiedReason = lines.map(diagnostics).singleWhere(
          (entry) => entry['code'] == 'legacy_recovery_history_malformed' &&
              entry['phase'] == 'ownerUnverified',
        );
        expect(unverifiedReason['phase'], 'ownerUnverified');
        expect(lines.join(), isNot(contains('raw-backfill:')));

        await markSameOwner();
        lines.clear();
        final verified = await android(path);
        expect(lines.map(diagnostics).where(
          (entry) => entry['code'] == 'legacy_recovery_history_malformed',
        ), isEmpty);
        expect(verified.sameAndroidOwner, isTrue);
        expect(
          verified.reads['recoveryHistory'],
          RecoveryIntakeReadStatus.malformed,
        );
        expect(
          verified.adoptionReads['sharedJournal'],
          RecoveryIntakeReadStatus.present,
        );
        expect(
          verified.adoptionReads['recoveryHistory'],
          RecoveryIntakeReadStatus.present,
        );
        final accepted = judge(verified) as LegacyAdoptionAccepted;
        const install = InstallationIdentityRead.present(
          '7451b6c1-b5bf-436a-a9da-950d68cc3024',
        );
        final scope = await dir.createTemp('producer-scope-');
        installAuthProtocolAdapter();
        addTearDown(clearAuthProtocolAdapter);
        final recorder = FileLegacyAdoptionRecorder(
          scopeRoot: scope.path,
          installPort: () async => install,
          ensureInstallPort: () async => install,
        );
        final dbUuid = await recorder.recordAdoption(
          logicalStore: path,
          accepted: accepted,
          legacyRow: NativeLegacyRow.v275NeverBound,
          native: native,
          owner: verified,
          transfer: transfer,
        );
        await verified.ownerEvidence!.verify();
        final record = await CreationScopeRecord.fileFor(
          await CreationScopeRecord.canonicalize(path),
          scopeRoot: scope.path,
        );
        final slot = CreationScopeRecord.decode(await record.readAsString())!;
        expect(slot['phase'], 'PUBLISHED');
        expect(slot['dbUuid'], dbUuid);
        final intake = jsonDecode(slot['intakeEvidence'] as String) as Map;
        expect(intake['readSet'], accepted.readSet);
        expect(
          (intake['owner'] as Map)['reads'],
          verified.adoptionReads.map(
            (key, status) => MapEntry(key, status.name),
          ),
        );
      },
    );

    final writerVectors = jsonDecode(
      File('test/fixtures/legacy_writer_intake_vectors.json')
          .readAsStringSync(),
    ) as Map<String, dynamic>;
    final writerMeta = (writerVectors['meta'] as Map).cast<String, dynamic>();
    final activationKey = writerMeta.keys.singleWhere(
      (key) => key.startsWith('v3_activation:'),
    );
    final receiptKey = writerMeta.keys.singleWhere(
      (key) => key.startsWith('official_account_change_receipt:'),
    );

    Future<void> writeMeta(String path, Map<String, dynamic> rows) async {
      final db = await databaseFactory.openDatabase(path);
      try {
        for (final entry in rows.entries) {
          await db.insert('meta', {
            'key': entry.key,
            'value': entry.value is String
                ? entry.value
                : jsonEncode(entry.value),
          }, conflictAlgorithm: ConflictAlgorithm.replace);
        }
      } finally {
        await db.close();
      }
    }

    Future<OwnerBootstrapInspection> inspectWriters(String path) =>
        inspectControlBootstrapSources(
          communityPath: path,
          scopeRoot: recoveryRoot.path,
        );

    test('pending multi-scope account change retains the ordinary intake refusal', () async {
      final path = await original();
      await markSameOwner();
      final legacy = (jsonDecode(
        File('test/fixtures/legacy_adoption_197_239_producers.json').readAsStringSync(),
      ) as Map)['239']['meta'] as Map;
      await writeMeta(path, {
        for (final key in [
          'raw_backfill_pace',
          'raw_backfill_progress_call',
          'raw_backfill_unstick',
          'sharing_capture_origin_v1',
        ])
          key: legacy[key],
        'official_account_change_shared_scope_v1': {
          'v': 1,
          'remote_disposition': 'pending',
          'remote_scopes': [
            {'owner': newUuidV4(), 'context': {}, 'history': [], 'namespace': 'fixture-1'},
            {'owner': newUuidV4(), 'context': {}, 'history': [], 'namespace': 'fixture-2'},
          ],
        },
      });
      final result = await android(path);
      expect(result.sameAndroidOwner, isFalse);
      expect(result.adoptionReads['personalAccountChangePending'], RecoveryIntakeReadStatus.present);
      expect(result.producerInventory.unclassified, RecoveryIntakeReadStatus.absent);
      expect(judge(result), malformed('recoveryHistory'));
    });

    test('writer history is positive in ordinary intake and eligible for the same owner', () async {
      final path = await original();
      await markSameOwner();
      await writeMeta(path, writerMeta);
      final db = await databaseFactory.openDatabase(path);
      await db.insert('leases', (writerVectors['lease'] as Map).cast());
      await db.close();
      FlutterSecureStorage.setMockInitialValues({
        for (final e in (writerVectors['secure'] as Map).entries)
          e.key as String: e.value is String
              ? e.value as String
              : jsonEncode(e.value),
      });

      final ordinary = await read(path);
      final same = await android(path);
      expect(same.sameAndroidOwner, isTrue);
      expect(judge(same), isA<LegacyAdoptionAccepted>());
      for (final key in [
        'sharedJournal',
        'sharedReceipt',
        'sharedAccessEvidence',
        'recoveryHistory',
      ]) {
        expect(
          ordinary.reads[key],
          RecoveryIntakeReadStatus.present,
          reason: key,
        );
        expect(
          same.adoptionReads[key],
          RecoveryIntakeReadStatus.present,
          reason: key,
        );
      }
      final bootstrap = await inspectWriters(path);
      expect(bootstrap.metaAccess.state, BootstrapItemState.present);
      expect(bootstrap.inventoryUnclassified.state, BootstrapItemState.absent);
      expect(
        bootstrap.producerInventory.writers,
        same.producerInventory.writers,
      );
    });

    for (final failure in ['token', 'network', 'http-503']) {
      test('pre-adoption status writer leaves D370 and bootstrap readable after $failure', () async {
        final path = await original();
        await markSameOwner();
        await writeMeta(path, {...writerMeta, 'db_incarnation': newUuidV4()});
        final db = await databaseFactory.openDatabase(path);
        await db.insert('leases', (writerVectors['lease'] as Map).cast());
        await db.update('context', {
          'state': 'active',
          'inactive_reason': null,
          'contributor_fingerprint': normalContributor(owner),
          'dataset_key': dataset,
          'connection_id': newUuidV4(),
          'consent_grant_id': newUuidV4(),
          'writer_epoch': 1,
          'verified_at': isoUtc(DateTime.utc(2026, 11, 26)),
        });
        await db.close();
        FlutterSecureStorage.setMockInitialValues({
          for (final e in (writerVectors['secure'] as Map).entries)
            e.key as String: e.value is String
                ? e.value as String
                : jsonEncode(e.value),
        });
        expect(judge(await android(path)), isA<LegacyAdoptionAccepted>());
        expect((await inspectWriters(path)).inventoryUnclassified.state,
            BootstrapItemState.absent);

        final opened = await databaseFactory.openDatabase(path);
        final store = CommunityStore.attached(opened);
        final before = await store.context();
        var requests = 0;
        String? marker;
        try {
          final result = await refreshGateHeadless(
            store,
            sharing: AllowedSharing(),
            config: config,
            tokens: Tokens(failure == 'token'
                ? const CommunityTokenResult(CommunityTokenStatus.temporarilyUnavailable)
                : const CommunityTokenResult(CommunityTokenStatus.ok, 'synthetic')),
            client: CommunityAccountClient(
              supabaseUrl: config.supabaseUrl,
              publishableKey: config.publishableKey,
              client: MockClient((_) async {
                requests++;
                if (failure == 'network') throw const SocketException('offline');
                return http.Response('{"error":{"code":"busy","retryable":true}}', 503);
              }),
            ),
          );
          expect(result, HeadlessGate.transient);
          expect(requests, failure == 'token' ? 0 : 1);
          expect(await store.context(), before);
          marker = await store.meta(statusVerificationKey);
        } finally {
          await opened.close();
        }

        final adoption = judge(await android(path));
        final bootstrap = await inspectWriters(path);
        expect(
          (marker, adoption is LegacyAdoptionAccepted, bootstrap.inventoryUnclassified.state),
          (null, true, BootstrapItemState.absent),
        );
      });
    }

    test(
      'status run alone is neutral and fingerprint-less activation is positive',
      () async {
        final path = await original();
        await markSameOwner();
        final stamp = writerMeta['last_status_work_at'];
        await writeMeta(path, {'last_status_work_at': stamp});
        final clean = await android(path);
        expect(
          clean.adoptionReads['recoveryHistory'],
          RecoveryIntakeReadStatus.absent,
        );
        expect(
          (await inspectWriters(path)).metaAccess.state,
          BootstrapItemState.absent,
        );

        await writeMeta(path, {
          activationKey: {'since': stamp},
        });
        final active = await android(path);
        expect(active.reads['sharedJournal'], RecoveryIntakeReadStatus.present);
        expect(
          active.adoptionReads['sharedJournal'],
          RecoveryIntakeReadStatus.present,
        );
        expect(
          (await inspectWriters(path)).metaAccess.state,
          BootstrapItemState.present,
        );
        expect(judge(active), isA<LegacyAdoptionAccepted>());
      },
    );

    test('damaged writer rows remain malformed in all three readers', () async {
      final validActivation = (writerMeta[activationKey] as Map)
          .cast<String, dynamic>();
      final receipt = (writerMeta[receiptKey] as Map).cast<String, dynamic>();
      final effects = receipt['effects'] as List;
      final pointer = writerMeta.keys.singleWhere(
        (k) => k.startsWith('ccpassk:'),
      );
      final oldPass = writerMeta.keys.singleWhere(
        (k) => k.startsWith('ccpass:'),
      );
      final rate = writerMeta.keys.singleWhere((k) => k.startsWith('ccrate:'));
      final variants = <(String, dynamic, String)>[
        ('last_status_work_at', '2026-02-30T04:00:00Z', 'recoveryHistory'),
        ('last_status_work_at', '', 'recoveryHistory'),
        (
          activationKey.replaceFirst(owner, 'no-uuid'),
          validActivation,
          'sharedJournal',
        ),
        (
          activationKey,
          {...validActivation, 'contributor_fingerprint': 'c' * 32},
          'sharedJournal',
        ),
        (
          activationKey,
          {...validActivation, 'since': '2026-10-22T04:00:00Z'},
          'sharedJournal',
        ),
        (receiptKey, {...receipt, 'v': 1.0}, 'sharedReceipt'),
        (
          receiptKey,
          {...receipt, 'effects': effects.reversed.toList()},
          'sharedReceipt',
        ),
        (
          receiptKey,
          {
            ...receipt,
            'effects': [
              {...effects.first as Map, 'effect': 'unsupported'},
            ],
          },
          'sharedReceipt',
        ),
        (receiptKey, {...receipt, 'operation_id': local}, 'sharedReceipt'),
        (
          receiptKey,
          {
            ...receipt,
            'effects': [
              effects.first,
              {...effects.last as Map, 'before_dataset': older},
            ],
          },
          'sharedReceipt',
        ),
        (
          'kakao_unlink_asked',
          {'scope': 'b' * 16, 'at': 2.0},
          'sharedAccessEvidence',
        ),
        ('kakao_unlink_retry_at', '2.0', 'sharedAccessEvidence'),
        (pointer, '2', 'sharedJournal'),
        (oldPass, {...writerMeta[oldPass] as Map, 'ver': 3.0}, 'sharedJournal'),
        (
          rate,
          {
            'rolls': [1.5],
          },
          'sharedJournal',
        ),
      ];
      for (final (key, value, readKey) in variants) {
        final path = await original();
        await markSameOwner();
        await writeMeta(path, {...writerMeta, key: value});
        final result = await android(path);
        expect(
          result.reads[readKey],
          RecoveryIntakeReadStatus.malformed,
          reason: key,
        );
        expect(judge(result), malformed(readKey), reason: key);
        final boot = await inspectWriters(path);
        expect(
          boot.metaAccess.state,
          BootstrapItemState.malformed,
          reason: key,
        );
        // Reuse the fixture's personal file for the next case.
        final personal = await databaseFactory.openDatabase(personalPath);
        await personal.delete('sync_meta');
        await personal.close();
      }
    });

    test(
      'same-owner admission rechecks writer rows inside the SQL transaction',
      () async {
        final path = await original();
        await markSameOwner();
        await writeMeta(path, {receiptKey: writerMeta[receiptKey]});
        final observed = await android(path);
        expect(judge(observed), isA<LegacyAdoptionAccepted>());
        final db = await databaseFactory.openDatabase(path);
        try {
          await db.transaction((tx) async {
            await tx.update(
              'meta',
              {'value': '{}'},
              where: 'key=?',
              whereArgs: [receiptKey],
            );
            await expectLater(
              observed.ownerEvidence!.checkSql(tx),
              throwsA(
                isA<FormatException>().having(
                  (e) => e.message,
                  'reason',
                  'legacy_writer_evidence_changed',
                ),
              ),
            );
          });
        } finally {
          await db.close();
        }
      },
    );

    test(
      'unknown writer suffix remains a refusal for the verified owner',
      () async {
        final path = await original();
        await markSameOwner();
        await writeMeta(path, {
          'last_status_work_atx': writerMeta['last_status_work_at'],
        });
        final result = await android(path);
        expect(result.sameAndroidOwner, isTrue);
        expect(judge(result), malformed('recoveryHistory'));
        expect(
          (await inspectWriters(path)).inventoryUnclassified.state,
          BootstrapItemState.malformed,
        );
      },
    );

    test(
      'recognized unfinished authentication and capture records hold adoption',
      () async {
        final path = await original();
        await markSameOwner();
        await writeMeta(path, {'community_auth_generation': '2'});
        final pending = (writerVectors['pending'] as Map)
            .cast<String, dynamic>();
        for (final entry in pending.entries) {
          await writeMeta(path, {entry.key: entry.value});
          final result = await android(path);
          expect(result.sameAndroidOwner, isTrue);
          expect(
            result.adoptionReads['personalAccountChangePending'],
            RecoveryIntakeReadStatus.present,
          );
          expect(
            judge(result),
            isA<LegacyAdoptionRejected>().having(
              (r) => r.status,
              'status',
              RecoveryIntakeReadStatus.present,
            ),
          );
          expect(
            (await inspectWriters(path)).metaAccess.state,
            BootstrapItemState.present,
          );
          final db = await databaseFactory.openDatabase(path);
          await db.delete('meta', where: 'key=?', whereArgs: [entry.key]);
          await db.close();
        }
        await writeMeta(path, {
          'community_auth_transition_pending': {
            ...pending['community_auth_transition_pending'] as Map,
            'generation': '3',
          },
        });
        expect(
          judge(await android(path)),
          malformed('personalAccountChangePending'),
        );
      },
    );

    test('legacy queue distinguishes empty, terminal, pending, and missing scoped ACK', () async {
      final path = await original();
      await markSameOwner();
      final db = await databaseFactory.openDatabase(path);
      await db.execute(writerVectors['challengeDdl'] as String);
      await db.execute(
        'CREATE TABLE v3_client_state(scope TEXT NOT NULL, '
        'key TEXT NOT NULL, value TEXT NOT NULL, PRIMARY KEY(scope,key))',
      );
      const queue = 'v3_challenge_queue';
      const queueScope = 'e';
      final scopeKey = queueScope * 64;
      await db.close();
      expect(
        (await android(path)).adoptionReads['recoveryHistory'],
        RecoveryIntakeReadStatus.absent,
      );
      expect(
        (await inspectWriters(path)).producerInventory.writers.recovery,
        RecoveryIntakeReadStatus.absent,
      );

      final writerDb = await databaseFactory.openDatabase(path);
      final challenge = writerVectors['challenge'] as Map;
      final ack = writerVectors['ack'] as Map;
      final request = ack['request_id'];
      await writerDb.insert('v3_client_state', {
        'scope': scopeKey,
        'key': 'ack:$request',
        'value': jsonEncode(ack),
      });
      await writerDb.insert(queue, {
        'scope': scopeKey,
        'challenge_id': challenge['id'],
        'upload_request_id': request,
        'challenge': jsonEncode(challenge),
        'ack': jsonEncode(ack),
        'state': 'abandoned',
        'next_due_ms': 1792641600000,
        'expires_ms': DateTime.parse(challenge['expires_at'] as String)
            .millisecondsSinceEpoch,
        'created_ms': 1792641600000,
        'updated_ms': 1792641600000,
      });
      await writerDb.close();
      final finished = await android(path);
      expect(
        finished.reads['recoveryHistory'],
        RecoveryIntakeReadStatus.present,
      );
      expect(judge(finished), isA<LegacyAdoptionAccepted>());
      expect(
        (await inspectWriters(path)).metaAccess.state,
        BootstrapItemState.present,
      );

      final reopen = await databaseFactory.openDatabase(path);
      await reopen.update(queue, {'state': 'receivedPending'});
      await reopen.close();
      final pending = await android(path);
      expect(
        pending.adoptionReads['personalAccountChangePending'],
        RecoveryIntakeReadStatus.present,
      );
      expect(judge(pending), isA<LegacyAdoptionRejected>());

      final corrupt = await databaseFactory.openDatabase(path);
      await corrupt.update('v3_client_state', {'scope': 'f' * 64});
      await corrupt.close();
      expect(judge(await android(path)), malformed('recoveryHistory'));
      expect(
        (await inspectWriters(path)).metaAccess.state,
        BootstrapItemState.malformed,
      );
    });

    test('empty legacy queue requires the writer schema and base tables stay mandatory', () async {
      final path = await original();
      await markSameOwner();
      final db = await databaseFactory.openDatabase(path);
      await db.execute(
        'CREATE TABLE v3_challenge_queue (scope TEXT PRIMARY KEY)',
      );
      await db.close();
      expect(judge(await android(path)), malformed('recoveryHistory'));
      expect(
        (await inspectWriters(path)).metaAccess.state,
        BootstrapItemState.malformed,
      );

      final broken = await databaseFactory.openDatabase(path);
      await broken.execute('DROP TABLE v3_challenge_queue');
      await broken.execute('DROP TABLE outbox');
      await broken.close();
      expect(judge(await android(path)), malformed('sharedJournal'));

      final noMeta = await databaseFactory.openDatabase(path);
      await noMeta.execute('DROP TABLE meta');
      await noMeta.close();
      expect(
        (await android(path)).reads['recoveryHistory'],
        RecoveryIntakeReadStatus.unreadable,
      );
      expect(
        (await inspectWriters(path)).inventoryUnclassified.state,
        BootstrapItemState.unreadable,
      );
    });

    test(
      'malformed unlink and registration slots remain access failures',
      () async {
        final path = await original();
        await markSameOwner();
        final values = (writerVectors['secure'] as Map).cast<String, dynamic>();
        final probe = values['community_kakao_unlink_probe_v1'] as Map;
        for (final storage in <Map<String, String>>[
          {
            'community_kakao_unlink_probe_v1': jsonEncode({
              ...probe,
              'stage': 'confirmed',
            }),
          },
          {'community_writer_registration_block_v1': 'f' * 63},
        ]) {
          FlutterSecureStorage.setMockInitialValues(storage);
          expect(judge(await android(path)), malformed('sharedAccessEvidence'));
          expect(
            (await inspectWriters(path)).metaAccess.state,
            BootstrapItemState.malformed,
          );
        }
      },
    );

    Future<void> rejectEvidence({
      required String key,
      required Future<void> Function(Database) alter,
    }) async {
      final path = await with197ProducerRows();
      await markSameOwner();
      final verified = await android(path);
      expect(judge(verified), isA<LegacyAdoptionAccepted>());
      final db = await databaseFactory.openDatabase(path);
      try {
        await alter(db);
      } finally {
        await db.close();
      }
      final observed = await android(path);
      expect(observed.sameAndroidOwner, isTrue);
      expect(judge(observed), malformed(key));
      await expectLater(
        verified.ownerEvidence!.verify(),
        throwsA(isA<CreationActivationRefused>()),
      );
    }

    test(
      'D370 refuses a damaged capture origin',
      () => rejectEvidence(
        key: 'sharedAccessEvidence',
        alter: (db) => db.insert('meta', {
          'key': 'sharing_capture_origin_v1',
          'value':
              '{"revocation_revision":-1,"revoked_at":"2026-10-25T01:00:00Z"}',
        }),
      ),
    );

    test(
      'D370 refuses an unsupported 197 producer value',
      () => rejectEvidence(
        key: 'sharedJournal',
        alter: (db) => db.update('meta', {
          'value': 'unsupported',
        }, where: "key='raw_backfill_unstick'"),
      ),
    );

    test(
      'D370 refuses an unknown table beside 197 rows',
      () => rejectEvidence(
        key: 'recoveryHistory',
        alter: (db) => db.execute('CREATE TABLE mystery_history (id INTEGER)'),
      ),
    );

    test(
      'D370 refuses unknown secure residue beside 197 rows',
      () => rejectEvidence(
        key: 'recoveryHistory',
        alter: (_) async {
          FlutterSecureStorage.setMockInitialValues({
            'community_mystery_key': 'residue',
          });
        },
      ),
    );

    test(
      'D370 refuses an ordinary malformed meta row beside 197 rows',
      () => rejectEvidence(
        key: 'sharedJournal',
        alter: (db) => db.insert('meta', {'key': 'raw_backfill', 'value': ''}),
      ),
    );

    test(
      'unattributed journal rows coexist with an attributed current row',
      () async {
        final path = await original();
        await journal(path);
        await unattributedJournal(path, datasetKey: dataset);
        await unattributedJournal(path);
        FlutterSecureStorage.setMockInitialValues({
          AppPrefsKeys.communitySession: session(),
        });

        expect((await scope(path)).positive, isTrue);
        expect((await android(path)).sameAndroidOwner, isTrue);
      },
    );

    test('unattributed journal rows alone do not prove the owner', () async {
      final path = await original();
      await unattributedJournal(path, datasetKey: dataset);
      await unattributedJournal(path);

      await expectLater(scope(path), refusesScope('legacy_scope_no_current_match'));
    });

    test('an unattributed row with another dataset contradicts current scope', () async {
      final path = await original();
      await journal(path);
      await unattributedJournal(
        path,
        datasetKey: datasetKeyForOfficialId('fixture_other'),
      );

      await expectLater(scope(path), refusesScope('legacy_scope_conflict'));
    });

    test('partially attributed rows still fail scope classification', () async {
      final path = await original();
      await journal(path);
      for (final row in [
        {'datasetKey': dataset, 'connection': 'connection'},
        {'datasetKey': dataset, 'grant': 'grant'},
        {'fingerprint': normalContributor(owner)},
      ]) {
        await unattributedJournal(
          path,
          datasetKey: row['datasetKey'],
          fingerprint: row['fingerprint'],
          connection: row['connection'],
          grant: row['grant'],
        );
        await expectLater(scope(path), refusesScope('legacy_scope_unclassified'));
        final db = await databaseFactory.openDatabase(path);
        await db.delete('source_journal', where: "blocked_reason='no_active_context'");
        await db.close();
      }
    });

    for (final direct in [false, true]) {
      test('only live or malformed pending logins block ${direct ? 'direct' : 'fallback'} intake', () async {
        final path = await original();
        await journal(path);
        if (direct) {
          final prefs = await SharedPreferences.getInstance();
          await prefs.setString(DirectKakaoOwner.prefsMemberIdKey, member);
        }
        final now = DateTime.now();
        final live = <String, Object?>{
          'v': 1,
          'attempt_id': 'fixture-attempt',
          'verifier': 'a' * 43,
          'started_at': now.millisecondsSinceEpoch,
        };
        final expired = {
          ...live,
          'started_at': now.subtract(const Duration(minutes: 11)).millisecondsSinceEpoch,
        };
        for (final (pending, accepts) in [
          (jsonEncode(live), false),
          ('{broken', false),
          ('', false),
          (jsonEncode({...expired, 'sharing_setup': 'true'}), false),
          (jsonEncode({...expired, 'attempt_id': ''}), false),
          (jsonEncode(expired), true),
          (jsonEncode({...live, 'sharing_setup': true}), true),
        ]) {
          FlutterSecureStorage.setMockInitialValues({
            if (!direct) AppPrefsKeys.communitySession: session(),
            AppPrefsKeys.communityPendingLogin: pending,
          });
          expect((await android(path)).sameAndroidOwner, accepts);
          expect(
            await const FlutterSecureStorage().read(key: AppPrefsKeys.communityPendingLogin),
            pending,
          );
        }
      });
    }

    test(
      'the direct member needs no session and the read leaves both DBs intact',
      () async {
        final path = await original();
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(DirectKakaoOwner.prefsMemberIdKey, member);
        final personal = await File(personalPath).readAsBytes();
        final shared = await File(path).readAsBytes();
        final intake = await android(path);
        expect(intake.sameAndroidOwner, isTrue);
        expect(intake.ownerEvidence?.usesSession, isFalse);
        expect(await File(personalPath).readAsBytes(), personal);
        expect(await File(path).readAsBytes(), shared);
      },
    );

    test(
      'strict local session works only without direct markers and with a current pair',
      () async {
        final path = await original();
        await journal(path);
        final prefs = await SharedPreferences.getInstance();
        for (final bad in [
          session(issuerValue: 'https://another.example'),
          session(audience: 'another'),
          session(kakao: '98654'),
        ]) {
          FlutterSecureStorage.setMockInitialValues({
            'community_session_v1': bad,
          });
          expect((await android(path)).sameAndroidOwner, isFalse);
        }
        FlutterSecureStorage.setMockInitialValues({
          'community_session_v1': session(),
        });
        final proof = (await android(path)).ownerEvidence!;
        expect(proof.usesSession, isTrue);
        FlutterSecureStorage.setMockInitialValues({
          'community_session_v1': session(tag: 'rotation'),
        });
        expect((await android(path)).ownerEvidence?.digest, proof.digest);
        await prefs.setString(DirectKakaoOwner.prefsMemberIdKey, '98654');
        expect((await android(path)).sameAndroidOwner, isFalse);
        await prefs.setString(DirectKakaoOwner.prefsMemberIdKey, member);
        FlutterSecureStorage.setMockInitialValues({
          'local_owner_kakao_accepted_v1': jsonEncode({
            'member': '98654',
            'id_token': null,
            'access_token': 'fixture',
            'nonce': 'fixture',
            'expires_at': 0,
          }),
          'community_session_v1': session(),
        });
        expect((await android(path)).sameAndroidOwner, isFalse);
      },
    );

    test(
      'rotated rows never prove current scope or conflict with its matching pair',
      () async {
        final path = await original();
        final db = await databaseFactory.openDatabase(path);
        await db.update('meta', {
          'value': jsonEncode([
            {
              'dataset_id': older,
              'reason': 'fixture',
              'rotated_at': '2026-02-01T00:00:00Z',
            },
          ]),
        }, where: "key='dataset_history'");
        await db.close();
        FlutterSecureStorage.setMockInitialValues({
          'community_session_v1': session(),
        });
        await journal(path, datasetId: older);
        expect((await android(path)).sameAndroidOwner, isFalse);
        await journal(
          path,
          datasetId: older,
          fingerprint: '11111111111111111111111111111111',
        );
        await journal(path);
        expect((await android(path)).sameAndroidOwner, isTrue);
        await journal(path, fingerprint: '11111111111111111111111111111111');
        expect((await android(path)).sameAndroidOwner, isFalse);
      },
    );

    test(
      'inactive context cannot prove fallback and an unclassified journal row stops it',
      () async {
        final path = await original();
        FlutterSecureStorage.setMockInitialValues({'community_session_v1': session()});
        final db = await databaseFactory.openDatabase(path);
        await db.update('context', {
          'contributor_fingerprint': normalContributor(owner), 'dataset_key': dataset,
          'connection_id': 'fixture-connection', 'writer_epoch': 1, 'consent_grant_id': 'grant',
        });
        await db.close();
        expect((await android(path)).sameAndroidOwner, isFalse);
        final active = await databaseFactory.openDatabase(path);
        await active.update('context', {'state': 'active'});
        await active.close();
        expect((await android(path)).sameAndroidOwner, isTrue);
        await journal(path, datasetId: '6006bf24-7fa0-40b7-8688-0a6852f8fac4');
        expect((await android(path)).sameAndroidOwner, isFalse);
      },
    );

    test(
      'same path and rows on another inode cannot retain the evidence digest',
      () async {
        final path = await original();
        await journal(path);
        FlutterSecureStorage.setMockInitialValues({
          'community_session_v1': session(),
        });
        final before = (await android(path)).ownerEvidence!;
        final copy = await File(personalPath).copy('$personalPath.copy');
        await copy.rename(personalPath);
        expect(
          (await android(path)).ownerEvidence?.digest,
          isNot(before.digest),
        );
        await expectLater(before.verify(), throwsA(anything));
      },
    );
  });

  test('D228 clean: 10키 전부 absent, incarnation null', () async {
    final intake = await read(await seedClean());
    expect(intake.reads.keys.toSet(), hasLength(10));
    for (final v in intake.reads.values) {
      expect(v, RecoveryIntakeReadStatus.absent);
    }
    expect(intake.incarnation, isNull);
  });

  test('a 197 producer row retains the ordinary OWNER refusal', () async {
    final path = await seedClean();
    final db = await databaseFactory.openDatabase(path);
    try {
      await db.insert('meta', {
        'key': 'raw_backfill_unstick',
        'value': '2026-10-22.1',
      });
    } finally {
      await db.close();
    }
    final intake = await read(path);
    expect(intake.reads['sharedJournal'], RecoveryIntakeReadStatus.absent);
    expect(intake.reads['recoveryHistory'], RecoveryIntakeReadStatus.malformed);
    expect(intake.producerInventory.sharedJournal, RecoveryIntakeReadStatus.present);
    expect(intake.producerInventory.unclassified, RecoveryIntakeReadStatus.absent);
  });

  test('D246: db_incarnation 원값 present + incarnation', () async {
    final intake = await read(await seedClean(incarnation: _kept));
    expect(
      _read(intake.reads, 'canonicalUuid'),
      RecoveryIntakeReadStatus.present,
    );
    expect(intake.incarnation, _kept);
    for (final k in intake.reads.keys.where((k) => k != 'canonicalUuid')) {
      expect(intake.reads[k], RecoveryIntakeReadStatus.absent, reason: k);
    }
  });

  test('Q1: context 행 없음은 trace', () async {
    final path = await seedClean();
    final db = await databaseFactory.openDatabase(path);
    await db.delete('context');
    await db.close();
    final intake = await read(path);
    expect(
      _read(intake.reads, 'sharedContext'),
      RecoveryIntakeReadStatus.present,
    );
  });

  test('context 중립 이유 밖의 값은 trace (P2-1a 경계)', () async {
    Future<RecoveryIntakeReadStatus> withReason(String? reason) async {
      final path = await seedClean();
      final db = await databaseFactory.openDatabase(path);
      await db.update(
        'context',
        {'state': 'inactive', 'inactive_reason': reason},
        where: 'id = 1',
      );
      await db.close();
      return _read((await read(path)).reads, 'sharedContext');
    }

    // 중립 3종만 absent.
    expect(await withReason('mode_unselected'), RecoveryIntakeReadStatus.absent);
    expect(await withReason('demo_mode'), RecoveryIntakeReadStatus.absent);
    expect(
      await withReason('gate:kakao_required'),
      RecoveryIntakeReadStatus.absent,
    );
    // 그 밖(사용·알 수 없음)은 흔적. neutralReasons 넓히기 변이를 죽인다.
    expect(await withReason('active'), RecoveryIntakeReadStatus.present);
    expect(await withReason('gate:ok'), RecoveryIntakeReadStatus.present);
    expect(await withReason(null), RecoveryIntakeReadStatus.present);
  });

  test('활성 context·신원 컬럼은 trace', () async {
    final path = await seedClean();
    final db = await databaseFactory.openDatabase(path);
    await db.update('context', {
      'state': 'active',
      'connection_id': 'c1',
    }, where: 'id = 1');
    await db.close();
    final intake = await read(path);
    expect(
      _read(intake.reads, 'sharedContext'),
      RecoveryIntakeReadStatus.present,
    );
  });

  test('게이트 ok·모르는 상태는 trace, kakao_required 중립은 absent', () async {
    Future<RecoveryIntakeReadStatus> gateCache(String state) async {
      final path = await seedClean();
      SharedPreferences.setMockInitialValues({
        'community_gate_cache_v1': jsonEncode({
          'state': state,
          'owner': null,
          'last_success_at': null,
          'verified_at': 1,
        }),
      });
      return _read((await read(path)).reads, 'sharedAccessEvidence');
    }

    expect(await gateCache('ok'), RecoveryIntakeReadStatus.present);
    expect(await gateCache('no_such_state'), RecoveryIntakeReadStatus.present);
    expect(await gateCache('kakao_required'), RecoveryIntakeReadStatus.absent);
  });

  test('denial 중립 pair여도 revoke·세대·귀속 흔적은 trace (P1)', () async {
    Future<RecoveryIntakeReadStatus> withExtras(Map<String, String> extra) async {
      final path = await seedClean();
      final db = await databaseFactory.openDatabase(path);
      await db.insert('meta', {
        'key': 'access_explicit_denial_v1',
        'value': 'kakao_required',
      });
      await db.insert('meta', {'key': 'access_denial_revision_v1', 'value': '3'});
      for (final e in extra.entries) {
        await db.insert('meta', {'key': e.key, 'value': e.value});
      }
      await db.close();
      SharedPreferences.setMockInitialValues({
        'community_access_revision_v1': 3,
      });
      return _read((await read(path)).reads, 'sharedAccessEvidence');
    }

    expect(await withExtras({}), RecoveryIntakeReadStatus.absent);
    for (final extra in [
      {'revoke_pending': '1'},
      {'work_generation': '7'},
      {'source_generation': '7'},
      {'sharing_capture_origin_v1': 'x'},
    ]) {
      expect(
        await withExtras(extra),
        RecoveryIntakeReadStatus.present,
        reason: '$extra',
      );
    }
  });

  test('denial pair 불일치는 trace', () async {
    Future<RecoveryIntakeReadStatus> withPair(
      String? denial,
      String? metaRev,
      Object? prefsRev,
    ) async {
      final path = await seedClean();
      final db = await databaseFactory.openDatabase(path);
      if (denial != null) {
        await db.insert('meta', {
          'key': 'access_explicit_denial_v1',
          'value': denial,
        });
      }
      if (metaRev != null) {
        await db.insert('meta', {
          'key': 'access_denial_revision_v1',
          'value': metaRev,
        });
      }
      await db.close();
      final init = <String, Object>{};
      if (prefsRev != null) init['community_access_revision_v1'] = prefsRev;
      SharedPreferences.setMockInitialValues(init);
      return _read((await read(path)).reads, 'sharedAccessEvidence');
    }

    // 중립: kakao_required + 같은 10진 정수 pair.
    expect(
      await withPair('kakao_required', '3', 3),
      RecoveryIntakeReadStatus.absent,
    );
    // pair 깨짐은 trace.
    expect(
      await withPair('kakao_required', '3', 4),
      RecoveryIntakeReadStatus.present,
    );
    expect(
      await withPair('consent_required', '3', 3),
      RecoveryIntakeReadStatus.present,
    );
  });

  test('secure session·consent 기록은 어떤 모양도 trace, pending/callback은 중립', () async {
    Future<RecoveryIntakeReadStatus> secure(Map<String, String> values) async {
      FlutterSecureStorage.setMockInitialValues(values);
      return _read((await read(await seedClean())).reads, 'sharedAccessEvidence');
    }

    expect(
      await secure({'community_session_v1': jsonEncode({'a': 1})}),
      RecoveryIntakeReadStatus.present,
    );
    expect(
      await secure({'community_consent_history_v1:x': jsonEncode({'g': 1})}),
      RecoveryIntakeReadStatus.present,
    );
    expect(
      await secure({'community_pending_login_v1': 'pending-1'}),
      RecoveryIntakeReadStatus.absent,
    );
    expect(
      await secure({'community_consumed_callback_v1': 'ab12'}),
      RecoveryIntakeReadStatus.absent,
    );
  });

  test('secure 연결 기록은 sharedContext trace', () async {
    FlutterSecureStorage.setMockInitialValues({'community_connection_v1': 'c'});
    final intake = await read(await seedClean());
    expect(
      _read(intake.reads, 'sharedContext'),
      RecoveryIntakeReadStatus.present,
    );
  });

  test('secure 빈 값은 malformed', () async {
    FlutterSecureStorage.setMockInitialValues({'community_session_v1': ''});
    final intake = await read(await seedClean());
    expect(
      _read(intake.reads, 'sharedAccessEvidence'),
      RecoveryIntakeReadStatus.malformed,
    );
  });

  test('SQL 흔적 행 하나면 해당 키 present', () async {
    Future<RecoveryIntakeReadStatus> withRow(
      String sql,
      List<Object?> args,
      String key,
    ) async {
      final path = await seedClean();
      final db = await databaseFactory.openDatabase(path);
      await db.rawInsert(sql, args);
      await db.close();
      return _read((await read(path)).reads, key);
    }

    expect(
      await withRow('INSERT INTO source_journal (event_id) VALUES (?)', ['e1'], 'sharedJournal'),
      RecoveryIntakeReadStatus.present,
    );
    expect(
      await withRow('INSERT INTO outbox (event_id) VALUES (?)', ['e1'], 'sharedJournal'),
      RecoveryIntakeReadStatus.present,
    );
    expect(
      await withRow(
        'INSERT INTO leases (name, owner, until) VALUES (?,?,?)',
        ['upload', 'o', 'u'],
        'recoveryHistory',
      ),
      RecoveryIntakeReadStatus.present,
    );
  });

  test('personal phase·pending·공유변경은 trace', () async {
    Future<Map<String, RecoveryIntakeReadStatus>> setup({
      String? phase,
      String? pending,
      String? sharedChange,
    }) async {
      final pdb = await databaseFactory.openDatabase(personalPath);
      if (phase != null) {
        await pdb.insert('sync_meta', {
          'key': 'official_account_change_phase_v1',
          'value': phase,
        });
      }
      if (pending != null) {
        await pdb.insert('sync_meta', {
          'key': 'official_account_change_pending',
          'value': pending,
        });
      }
      await pdb.close();
      final path = await seedClean();
      if (sharedChange != null) {
        final db = await databaseFactory.openDatabase(path);
        await db.insert('meta', {
          'key': 'official_account_change_shared_scope_v1',
          'value': sharedChange,
        });
        await db.close();
      }
      return (await read(path)).reads;
    }

    var reads = await setup(phase: jsonEncode({'stage': 'ready'}));
    expect(
      _read(reads, 'personalAccountChangePhase'),
      RecoveryIntakeReadStatus.present,
    );
    reads = await setup(pending: 'p1');
    expect(
      _read(reads, 'personalAccountChangePending'),
      RecoveryIntakeReadStatus.present,
    );
    reads = await setup(sharedChange: jsonEncode({'change_id': 'c'}));
    expect(
      _read(reads, 'personalAccountChangePending'),
      RecoveryIntakeReadStatus.present,
    );
  });

  test('표 읽기 실패 분류: 소실이 아니면 unreadable, absent 아님 (P2-1b)', () {
    // 순수 분류기 단언. 분류기는 오류의 문자열(드라이버 메시지)만 본다.
    // 호출 지점 10곳이 실제 DB 읽기 실패를 이 분류기로 넘기는지는 아래
    // '호출 지점별 실제 DB 읽기 실패' 묶음이 지점마다 따로 지킨다.
    final noSuch = StateError('no such table: foo (code 1 SQLITE_ERROR)');
    final io = StateError('disk I/O error (code 10 SQLITE_IOERR)');
    expect(
      classifyIntakeTableReadError(noSuch, base: true),
      RecoveryIntakeReadStatus.malformed,
    );
    expect(
      classifyIntakeTableReadError(noSuch, base: false),
      RecoveryIntakeReadStatus.absent,
    );
    // 일반 실패를 absent로 낮추는 변이를 죽인다.
    expect(
      classifyIntakeTableReadError(io, base: true),
      RecoveryIntakeReadStatus.unreadable,
    );
    expect(
      classifyIntakeTableReadError(io, base: false),
      RecoveryIntakeReadStatus.unreadable,
    );
    expect(
      classifyIntakeTableReadError(StateError('x'), base: false),
      RecoveryIntakeReadStatus.unreadable,
    );
  });

  test('base표 소실은 malformed, 파손 파일은 community 전체 unreadable', () async {
    var path = await seedClean();
    var db = await databaseFactory.openDatabase(path);
    await db.execute('DROP TABLE outbox');
    await db.close();
    expect(
      _read((await read(path)).reads, 'sharedJournal'),
      RecoveryIntakeReadStatus.malformed,
    );

    path = await seedClean();
    await File(path).writeAsBytes([0, 1, 2, 3, 4, 5, 6, 7]);
    final intake = await read(path);
    for (final k in [
      'canonicalUuid',
      'sharedJournal',
      'sharedReceipt',
      'sharedContext',
      'sharedAuthAuthority',
      'sharedAccessEvidence',
      'exchangeHistory',
      'recoveryHistory',
    ]) {
      expect(_read(intake.reads, k), RecoveryIntakeReadStatus.unreadable);
    }
  });

  test('파일 교환 흔적·알 수 없는 표는 trace/malformed', () async {
    final exchange = File('$personalPath.exchange.json');
    await exchange.writeAsString('{}');
    try {
      final intake = await read(await seedClean());
      expect(
        _read(intake.reads, 'exchangeHistory'),
        RecoveryIntakeReadStatus.present,
      );
    } finally {
      await exchange.delete();
    }

    final path = await seedClean();
    final db = await databaseFactory.openDatabase(path);
    await db.execute('CREATE TABLE mystery_v275 (a TEXT)');
    await db.close();
    final intake2 = await read(path);
    expect(
      _read(intake2.reads, 'recoveryHistory'),
      RecoveryIntakeReadStatus.malformed,
    );
  });

  test('커뮤니티 파일 없음은 community 키 unreadable·개인 키 독립', () async {
    // 키별 독립: community.db 없이는 community 기반 부분을 증명할 수 없지만,
    // 온전히 개인 기반인 phase 키는 그대로 absent다. pending 키는 community
    // meta(shared_change)도 포함하므로 unreadable이다.
    final intake = await read('${dir.path}/no-such.db');
    for (final k in [
      'canonicalUuid',
      'sharedJournal',
      'sharedReceipt',
      'sharedContext',
      'sharedAuthAuthority',
      'sharedAccessEvidence',
      'exchangeHistory',
      'recoveryHistory',
      'personalAccountChangePending',
    ]) {
      expect(_read(intake.reads, k), RecoveryIntakeReadStatus.unreadable);
    }
    expect(
      _read(intake.reads, 'personalAccountChangePhase'),
      RecoveryIntakeReadStatus.absent,
    );
    expect(intake.incarnation, isNull);
  });

  test('meta 비문자열 값·키는 malformed (조용히 absent 금지, P3)', () async {
    // meta.value는 TEXT NOT NULL이라 정상 경로로는 문자열만 들어간다.
    // 비문자열 행은 외래·파손 DB에서만 나오므로 affinity를 풀어 흉내낸다.
    Future<String> looseMetaDb() async {
      final path = await seedClean();
      final db = await databaseFactory.openDatabase(path);
      await db.execute('ALTER TABLE meta RENAME TO meta_old');
      await db.execute('CREATE TABLE meta (key ANY, value ANY)');
      await db.execute('INSERT INTO meta SELECT key, value FROM meta_old');
      await db.execute('DROP TABLE meta_old');
      await db.close();
      return path;
    }

    Future<RecoveryIntakeReadStatus> withMetaRow(
      Object key,
      Object value,
      String readKey,
    ) async {
      final path = await looseMetaDb();
      final db = await databaseFactory.openDatabase(path);
      await db.insert('meta', {'key': key, 'value': value});
      await db.close();
      return _read((await read(path)).reads, readKey);
    }

    // 문자열이 아닌 값은 그 키의 malformed다.
    expect(
      await withMetaRow('revoke_pending', 123, 'sharedAccessEvidence'),
      RecoveryIntakeReadStatus.malformed,
    );
    // 문자열이 아닌 키는 분류 불가 잔여 → malformed.
    var path = await looseMetaDb();
    var db = await databaseFactory.openDatabase(path);
    await db.insert('meta', {'key': 123, 'value': 'x'});
    await db.close();
    expect(
      _read((await read(path)).reads, 'recoveryHistory'),
      RecoveryIntakeReadStatus.malformed,
    );
  });
  test('깨진 db_incarnation·게이트 JSON은 malformed', () async {
    var intake = await read(await seedClean(incarnation: 'not-a-uuid'));
    expect(
      _read(intake.reads, 'canonicalUuid'),
      RecoveryIntakeReadStatus.malformed,
    );
    expect(intake.incarnation, isNull);

    // seedClean이 prefs를 중립값으로 덮으므로 깨진 값을 그 뒤에 둔다.
    final brokenPath = await seedClean();
    SharedPreferences.setMockInitialValues({
      'community_gate_cache_v1': '{broken',
    });
    intake = await read(brokenPath);
    expect(
      _read(intake.reads, 'sharedAccessEvidence'),
      RecoveryIntakeReadStatus.malformed,
    );
  });

  // R1: classifyIntakeTableReadError 호출 지점 10곳을 실제 DB 읽기 실패로
  // 하나씩 재현한다. 각 시험은 그 지점 하나만 실패하게 만들고 10키 전체를
  // 값으로 단언한다 — 그 지점의 catch를 absent로 낮추면 해당 키가 absent가
  // 되어 시험이 죽는다.
  //
  // 재현 수단(모두 실제 SQLite 오류이며 "no such table"이 아니다):
  // - 표를 다른 컬럼만 가진 표로 바꾸면 컬럼을 지목한 질의가
  //   "no such column"으로 실패한다(스키마 어긋남).
  // - 컬럼을 지목하지 않는 질의(SELECT 1 / SELECT *)는 같은 이름의 view로
  //   바꾸고 view 안에서 정수 넘침(abs(INT64_MIN))을 일으켜 실행 중 오류를
  //   만든다. view는 sqlite_master type='view'라 미분류 표 검사에 걸리지 않으므로
  //   그 지점만 실패한다.
  // - 개인 DB sync_meta는 키별 질의라 view의 value를 특정 키에서만 넘치게 해
  //   그 키를 읽는 지점만 실패시킨다.
  group('호출 지점별 실제 DB 읽기 실패는 unreadable (R1)', () {
    const overflow = 'abs(-9223372036854775807-1)';

    Map<String, RecoveryIntakeReadStatus> only(
      Map<String, RecoveryIntakeReadStatus> failing,
    ) => {
      for (final k in const [
        'canonicalUuid',
        'personalAccountChangePhase',
        'personalAccountChangePending',
        'sharedJournal',
        'sharedReceipt',
        'sharedContext',
        'sharedAuthAuthority',
        'sharedAccessEvidence',
        'exchangeHistory',
        'recoveryHistory',
      ])
        k: failing[k] ?? RecoveryIntakeReadStatus.absent,
    };

    Future<Map<String, RecoveryIntakeReadStatus>> communityWith(
      List<String> statements,
    ) async {
      final path = await seedClean();
      final db = await databaseFactory.openDatabase(path);
      for (final sql in statements) {
        await db.execute(sql);
      }
      await db.close();
      return (await read(path)).reads;
    }

    Future<Map<String, RecoveryIntakeReadStatus>> personalFailingOn(
      String key, {
      String value = 'x',
    }) async {
      final db = await databaseFactory.openDatabase(personalPath);
      try {
        await db.execute('ALTER TABLE sync_meta RENAME TO sync_meta_rows');
        await db.insert('sync_meta_rows', {'key': key, 'value': value});
        await db.execute(
          "CREATE VIEW sync_meta AS SELECT key, CASE WHEN key = '$key' "
          'THEN $overflow ELSE value END AS value FROM sync_meta_rows',
        );
      } finally {
        await db.close();
      }
      return (await read(await seedClean())).reads;
    }

    test('재현 수단 자체가 no such table이 아닌 실제 오류다', () async {
      final path = await seedClean();
      final db = await databaseFactory.openDatabase(path);
      await db.execute('DROP TABLE outbox');
      await db.execute(
        'CREATE VIEW outbox AS SELECT 1 AS event_id WHERE $overflow',
      );
      Object? error;
      try {
        await db.rawQuery('SELECT 1 FROM outbox LIMIT 1');
      } catch (e) {
        error = e;
      }
      await db.close();
      expect(error, isNotNull);
      expect(error.toString(), isNot(contains('no such table')));
      expect(error.toString(), contains('integer overflow'));
    });

    test('지점 1 rows(): base표(outbox) 실행 오류 → sharedJournal', () async {
      expect(
        await communityWith([
          'DROP TABLE outbox',
          'CREATE VIEW outbox AS SELECT 1 AS event_id WHERE $overflow',
        ]),
        only({'sharedJournal': RecoveryIntakeReadStatus.unreadable}),
      );
    });

    test('지점 1 rows(): lazy표 실행 오류도 absent 아님', () async {
      // lazy표의 "없음"만 absent다. 있는데 읽지 못하면 unreadable.
      expect(
        await communityWith([
          'CREATE VIEW raw_backfill_items AS SELECT 1 AS a WHERE $overflow',
        ]),
        only({'sharedJournal': RecoveryIntakeReadStatus.unreadable}),
      );
      expect(
        await communityWith([
          'CREATE VIEW legacy_outbox_history AS SELECT 1 AS a WHERE $overflow',
        ]),
        only({'sharedReceipt': RecoveryIntakeReadStatus.unreadable}),
      );
      expect(
        await communityWith([
          'CREATE VIEW campaign_runs AS SELECT 1 AS a WHERE $overflow',
        ]),
        only({'recoveryHistory': RecoveryIntakeReadStatus.unreadable}),
      );
    });

    test('지점 2 auth_authority 실행 오류 → sharedAuthAuthority', () async {
      expect(
        await communityWith([
          'CREATE VIEW auth_authority AS SELECT 1 AS a WHERE $overflow',
        ]),
        only({'sharedAuthAuthority': RecoveryIntakeReadStatus.unreadable}),
      );
    });

    test('지점 3 auth_transition_preparation 실행 오류 → sharedAuthAuthority',
        () async {
      expect(
        await communityWith([
          'CREATE VIEW auth_transition_preparation AS SELECT 1 AS a '
              'WHERE $overflow',
        ]),
        only({'sharedAuthAuthority': RecoveryIntakeReadStatus.unreadable}),
      );
    });

    test('지점 4 context 실행 오류 → sharedContext', () async {
      expect(
        await communityWith([
          'DROP TABLE context',
          "CREATE VIEW context AS SELECT 1 AS id, 'inactive' AS state, "
              "'mode_unselected' AS inactive_reason WHERE $overflow",
        ]),
        only({'sharedContext': RecoveryIntakeReadStatus.unreadable}),
      );
    });

    test('지점 5 leases 컬럼 어긋남(zzz만) → recoveryHistory', () async {
      // 검수자 재현과 같은 방법.
      expect(
        await communityWith([
          'DROP TABLE leases',
          'CREATE TABLE leases (zzz TEXT)',
        ]),
        only({'recoveryHistory': RecoveryIntakeReadStatus.unreadable}),
      );
    });

    test('지점 6·7 v3_client_state 컬럼 어긋남 → journal·receipt·recovery',
        () async {
      // _v3KeyGroup(배치 접두사 → sharedJournal, ack 접두사 → sharedReceipt)과
      // _v3Remaining(→ recoveryHistory)이 모두 key 컬럼을 지목한다. 각 키의
      // 다른 부분은 absent이므로 어느 한 지점을 absent로 낮춰도 그 키가 바뀐다.
      expect(
        await communityWith(['CREATE TABLE v3_client_state (zzz TEXT)']),
        only({
          'sharedJournal': RecoveryIntakeReadStatus.unreadable,
          'sharedReceipt': RecoveryIntakeReadStatus.unreadable,
          'recoveryHistory': RecoveryIntakeReadStatus.unreadable,
        }),
      );
    });

    test('지점 8 개인 sync_meta 키 판독(item): pending 실행 오류', () async {
      expect(
        await personalFailingOn('official_account_change_pending'),
        only({
          'personalAccountChangePending': RecoveryIntakeReadStatus.unreadable,
        }),
      );
    });

    test('지점 8 개인 sync_meta 키 판독(item): phase 실행 오류', () async {
      expect(
        await personalFailingOn('official_account_change_phase_v1'),
        only({
          'personalAccountChangePhase': RecoveryIntakeReadStatus.unreadable,
        }),
      );
    });

    test('지점 9 개인 restart 키 실행 오류 → personalAccountChangePhase',
        () async {
      expect(
        await personalFailingOn('official_account_restart_required'),
        only({
          'personalAccountChangePhase': RecoveryIntakeReadStatus.unreadable,
        }),
      );
    });

    test('지점 10 개인 dataset 교환(legacy_reset) 실행 오류 → exchangeHistory',
        () async {
      expect(
        await personalFailingOn('legacy_reset', value: '{}'),
        only({'exchangeHistory': RecoveryIntakeReadStatus.unreadable}),
      );
    });

    test('개인 sync_meta 컬럼 어긋남은 개인 키 모두 unreadable', () async {
      final db = await databaseFactory.openDatabase(personalPath);
      try {
        await db.execute('DROP TABLE sync_meta');
        await db.execute('CREATE TABLE sync_meta (zzz TEXT)');
      } finally {
        await db.close();
      }
      expect(
        (await read(await seedClean())).reads,
        only({
          'personalAccountChangePhase': RecoveryIntakeReadStatus.unreadable,
          'personalAccountChangePending': RecoveryIntakeReadStatus.unreadable,
          'exchangeHistory': RecoveryIntakeReadStatus.unreadable,
        }),
      );
    });
  });
}
