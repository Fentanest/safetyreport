import 'package:safetyreport/services/app_version.dart';
import 'package:safetyreport/community/update_requirement.dart';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/campaign/control/control_recovery_types.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption_intake.dart';
import 'package:safetyreport/community/client_notice.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/consent_history.dart';
import 'package:safetyreport/community/gate/gate_state.dart';
import 'package:safetyreport/community/gate/status_verification.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/community/reconfirmation/reconfirmation_record.dart';
import 'package:safetyreport/community/sharing/first_share_confirmation.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/upload/share_upload_service.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _origin = 'https://fixture.example';
const _user = 'fixture_user';
const _member = '12345';
const _owner = '550e8400-e29b-41d4-a716-446655440000';
const _local = '8f0cb022-70e1-43c5-8425-121609431017';
const _connection = '2ae9cc75-a4eb-41f1-a7ec-cc5ed80d88c8';
const _grant = 'e6e2fbb3-04ae-49b3-8ab0-1be4b4738152';
const _change = '4fbe1e31-4043-4efd-ae9a-01ae6cbfca11';
const _operation = '0f8fad5b-d9cb-469f-a165-70867728950e';
const _receiptKey = '$reconfirmationReceiptPrefix$_operation';
const _install = 'd02a5e21-7b39-4b86-8ffb-f2a69069251c';
const _session = 'be24186f-12bf-4fe3-b8bb-be42d145cd8a';
const _time = '2026-11-26T01:00:00.000Z';
final _hash = 'a' * 64;
final _dataset = datasetKeyForOfficialId(_user);
final _fp = normalContributor(_owner);
final _project = sha256
    .convert(utf8.encode(_origin))
    .toString()
    .substring(0, 16);
final _history = {
  'account': _fp,
  'member': _member,
  'grant': _grant,
  'dataset': _dataset,
};

Map<String, Object?> _context() => {
  'id': 1,
  'state': 'active',
  'inactive_reason': null,
  'contributor_fingerprint': _fp,
  'dataset_key': _dataset,
  'connection_id': _connection,
  'writer_epoch': 5,
  'consent_grant_id': _grant,
  'policy_version': 'policy',
  'consent_text_sha256': _hash,
  'source_app': 'safetyreport-mobile',
  'source_mode': 'standalone',
  'verified_at': _time,
};

Map<String, Object?> _fence() => {
  'v': 1,
  'change_id': _change,
  'target_digest': sha256.convert(utf8.encode(_user)).toString(),
  'remote_disposition': 'pending',
  'remote_scopes': [
    {
      'owner': _owner,
      'namespace': _project,
      'context': _context(),
      'history': [_history],
    },
  ],
  'external_stamp': _hash,
  'fenced_sql_stamp': _hash,
};

Map<String, Object?> _receipt() => {
  'v': 1,
  'operation_id': _operation,
  'owner': _install,
  'generation': '0',
  'effects': [
    {
      'effect': 'deactivated',
      'before': _context(),
      'after': {
        ..._context(),
        'state': 'inactive',
        'inactive_reason': 'official_account_change',
      },
      'before_dataset': _local,
      'after_dataset': _local,
    },
  ],
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late String personal, shared;
  late Database db;
  late OwnerLegacyIntakeReader reader;
  late Map<String, String> secure;
  late Map<String, Object> prefs;
  var sealKey = 'installation-one';

  Future<void> meta(String key, String value) => db.insert('meta', {
    'key': key,
    'value': value,
  }, conflictAlgorithm: ConflictAlgorithm.replace);
  Future<ReconfirmationLocalSnapshot> read() =>
      reader.readReconfirmation(shared, personal, _user);

  Future<ReconfirmationRecord> seal(
    ReconfirmationLocalSnapshot local,
    String id, {
    String? filesDigest,
    String? sqlDigest,
    String? externalDigest,
    bool legacyBaseline = false,
  }) {
    final original = Map<String, Object?>.of(local.sql.original)
      ..remove('history');
    return ReconfirmationRecord.seal({
      'v': 1,
      'purpose': reconfirmationKey,
      'confirmation_id': id,
      'action': 'keep_current_connection',
      'confirmed_at': _time,
      'original': original,
      'subject': {
        ...local.sql.subject,
        'installation': _install,
        'native_pin': _hash,
        'files': filesDigest ?? _hash,
        'personal': _hash,
        'login': local.loginDigest,
      },
      'baseline': {
        'external': externalDigest ?? local.externalDigest,
        'sql': sqlDigest ?? local.sql.digest,
        if (!legacyBaseline) 'denial_reason': local.sql.denialReason,
      },
      'server': {
        'origin': _hash,
        'connection': _hash,
        'permissions': _hash,
        'server_time': _time,
        'received_at': _time,
        'session': local.loginDigest,
      },
    });
  }

  Future<void> commit(
    ReconfirmationLocalSnapshot source,
    ReconfirmationRecord record, {
    bool Function()? fresh,
  }) => db.transaction(
    (tx) => reader.recordReconfirmationInTransaction(
      tx,
      baseline: source,
      record: record,
      fresh: fresh ?? () => true,
    ),
    exclusive: true,
  );

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    directory = await Directory.systemTemp.createTemp(
      'sr_reconfirmation_fixture_',
    );
    personal = '${directory.path}/standalone_reports.db';
    shared = '${directory.path}/community.db';
    final config = CommunityAuthConfig.validate(url: _origin, key: 'fixture');
    CommunityAuthService.instance = CommunityAuthService(config: config);
    reader = OwnerLegacyIntakeReader(
      authConfig: config,
      personalDbPath: personal,
      documentsDir: directory.path,
      accountRecoveryRoot: Directory('${directory.path}/account_recovery'),
    );
    final claims = base64UrlEncode(
      utf8.encode(
        jsonEncode({
          'iss': '$_origin/auth/v1',
          'sub': _owner,
          'session_id': _session,
          'exp': 1900000000,
        }),
      ),
    );
    sealKey = 'installation-one';
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(reconfirmationChannel, (call) async {
          final digest = call.arguments['digest'] as String;
          final mac = Hmac(
            sha256,
            utf8.encode(sealKey),
          ).convert(utf8.encode(digest)).toString();
          return call.method == 'sealOfficialAccountReconfirmation'
              ? mac
              : mac == call.arguments['mac'];
        });
    prefs = {
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: _user,
      AppPrefsKeys.officialSessionEpoch: 'fixture-epoch',
      AppPrefsKeys.sharingSelected: true,
      DirectKakaoOwner.prefsMemberIdKey: _member,
      'native_config_generation': 2,
    };
    SharedPreferences.setMockInitialValues(prefs);
    secure = {
      StandaloneAuthService.sessionStorageKey: const OfficialSession(
        token: 'fixture-official',
        username: _user,
        epoch: 'fixture-epoch',
        cookies: {'JSESSIONID': 'fixture'},
      ).encode(),
      CommunityAuthService.sessionKey: jsonEncode({
        'v': 1,
        'state': 'active',
        'user_id': _owner,
        'kakao_id': _member,
        'connected_at': _time,
        'expires_at': 1900000000,
        'access_token': 'fixture.$claims.fixture',
        'refresh_token': 'fixture-refresh',
      }),
      'local_owner_kakao_accepted_v1': jsonEncode({
        'member': _member,
        'id_token': 'fixture',
        'access_token': 'fixture',
        'nonce': 'fixture',
        'expires_at': 1900000000000,
      }),
      'community_connection_v1': jsonEncode({
        'v': 1,
        'connection_id': _connection,
        'connection_secret': 'fixture-secret',
        'dataset_key': _dataset,
        'project_namespace': _project,
        'writer_epoch': 5,
      }),
      'community_consent_history_v1:$_fp': jsonEncode({
        'grant_id': _grant,
        'last_g1': {'dataset': _dataset, 'member': _member},
      }),
    };
    FlutterSecureStorage.setMockInitialValues(secure);
    final owner = await databaseFactory.openDatabase(personal);
    await owner.execute(
      'CREATE TABLE sync_meta (key TEXT PRIMARY KEY, value TEXT)',
    );
    await owner.insert('sync_meta', {
      'key': LocalDbService.kakaoMemberMetaKey,
      'value': _member,
    });
    await owner.close();
    db = await databaseFactory.openDatabase(shared);
    await db.execute(
      'CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
    );
    await db.execute(
      'CREATE TABLE leases (name TEXT PRIMARY KEY, owner TEXT, until TEXT)',
    );
    await db.execute('''
CREATE TABLE context (
 id INTEGER PRIMARY KEY, state TEXT, inactive_reason TEXT,
 contributor_fingerprint TEXT, dataset_key TEXT, connection_id TEXT, writer_epoch INTEGER,
 consent_grant_id TEXT, policy_version TEXT, consent_text_sha256 TEXT, source_app TEXT,
 source_mode TEXT, verified_at TEXT
)''');
    await db.execute('''
CREATE TABLE source_journal (
 local_dataset_id TEXT, project_namespace TEXT, contributor_fingerprint TEXT,
 dataset_key TEXT, connection_id TEXT, consent_grant_id TEXT, writer_epoch INTEGER
)''');
    await db.insert('context', {
      ..._context(),
      'state': 'inactive',
      'inactive_reason': 'gate:kakao_required',
    });
    await db.insert('source_journal', {
      'local_dataset_id': _local,
      'project_namespace': _project,
      'contributor_fingerprint': _fp,
      'dataset_key': _dataset,
      'connection_id': _connection,
      'consent_grant_id': _grant,
      'writer_epoch': 5,
    });
    await meta(reconfirmationFenceKey, ' ${jsonEncode(_fence())}');
    await meta(_receiptKey, '${jsonEncode(_receipt())}\n');
    await meta('local_dataset_id', _local);
    await meta('dataset_history', '[]');
    await meta('access_denial_revision_v1', '10');
    await meta('access_explicit_denial_v1', 'kakao_required');
    await meta(
      'v3_activation:$_owner/$_dataset',
      jsonEncode({'since': _time, 'contributor_fingerprint': _fp}),
    );
    await meta('last_status_work_at', _time);
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(reconfirmationChannel, null);
    await db.close();
    await directory.delete(recursive: true);
  });

  test('D422 classifies operational status generations outside the SQL baseline', () async {
    const generation = '11111111-1111-4111-8111-111111111111';
    final source = await read();
    for (final value in [
      'confirmed:$generation',
      'pending:$generation',
      'probe-wait:',
      'probe-wait:confirmed:$generation',
    ]) {
      await meta(statusVerificationKey, value);
      expect((await read()).sql.digest, source.sql.digest, reason: value);
    }
    final record = await seal(source, _change);
    await meta(statusVerificationKey, 'pending:$generation');
    await commit(source, record);
    final phase = await ReconfirmationProgress.read(
      record, shared, scopeRoot: directory.path,
    );
    await meta(statusVerificationKey, 'confirmed:$generation');
    final checked = await db.transaction((tx) => reader.readReconfirmationSql(
      tx, login: source.login, dataset: source.sql.binding.dataset,
      target: source.sql.subject['target'] as String, progress: phase,
    ));
    expect(checked.digest, source.sql.digest);
    expect(checked.approval, record.encoded);
    await meta(statusVerificationKey, 'unknown');
    await expectLater(read(), throwsA(isA<ReconfirmationLocalRejected>()));
  });

  test('first share confirmation is recognized without granting reconfirmation', () async {
    await meta('db_incarnation', _install);
    final before = await read();
    final store = CommunityStore.attached(db);
    final confirmation = await FirstShareConfirmation.remember(
      store,
      ShareUploadScope(
        projectNamespace: _project,
        ownerId: _owner,
        datasetKey: _dataset,
        localDatasetId: _local,
        consentGrantId: _grant,
      ),
      login: _session,
      current: () => true,
    );
    final after = await read();
    expect(after.sql.approval, isNull);
    expect(after.sql.digest, isNot(before.sql.digest));
    expect((await FirstShareConfirmation.read(store))?.id, confirmation.id);
    expect(
      (await reader.read(shared)).reads['sharedAccessEvidence'],
      RecoveryIntakeReadStatus.present,
    );
    await meta(firstShareConfirmationKey, '{');
    await expectLater(read(), throwsA(isA<ReconfirmationLocalRejected>().having(
      (error) => error.reason, 'reason', ReconfirmationLocalFailure.evidence,
    )));
  });

  test(
    'L28-shaped candidate and idempotent CAS preserve both TEXT values',
    () async {
      final raw = await db.query(
        'meta',
        where: 'key IN (?, ?)',
        whereArgs: [reconfirmationFenceKey, _receiptKey],
        orderBy: 'key',
      );
      final local = await read();
      expect(local.sql.binding.connection, _connection);
      expect(local.sql.subject['work_generation'], isNull);
      expect(local.sql.approval, isNull);
      final record = await seal(local, _change);
      expect(await record.verify(), isTrue);
      expect(
        record.matchesOriginal(
          ' ${jsonEncode(_fence())}',
          _receiptKey,
          '${jsonEncode(_receipt())}\n',
        ),
        isTrue,
      );
      await commit(local, record);
      await commit(local, record);
      expect((await read()).sql.approval, record.encoded);
      expect(
        await db.query(
          'meta',
          where: 'key IN (?, ?)',
          whereArgs: [reconfirmationFenceKey, _receiptKey],
          orderBy: 'key',
        ),
        raw,
      );
      expect(record.encoded, isNot(contains('fixture-secret')));
      expect(record.encoded, isNot(contains(_user)));
      final other = await seal(local, _operation);
      await expectLater(commit(local, other), throwsA(isA<AuthFenceWait>()));
      final ordinary = await reader.read(shared);
      expect(
        ordinary.reads['personalAccountChangePending'],
        RecoveryIntakeReadStatus.present,
      );
      expect(ordinary.reads['sharedReceipt'], RecoveryIntakeReadStatus.present);
    },
  );

  Future<void> inactive(String context, String denial) async {
    await db.update('context', {'inactive_reason': context});
    await meta('access_explicit_denial_v1', denial);
  }

  test(
    'immediate account-change denial is sealed and cannot switch to the Kakao pair',
    () async {
      await inactive('official_account_change', 'reauth_required');
      final local = await read();
      final record = await seal(local, _change);
      expect(record.denialReason, 'reauth_required');
      await commit(local, record);
      final progress = await ReconfirmationProgress.read(
        record,
        shared,
        scopeRoot: directory.path,
      );
      expect(
        (await reader.readReconfirmation(
          shared,
          personal,
          _user,
          progress: progress,
        )).sql.digest,
        local.sql.digest,
      );
      await inactive('gate:kakao_required', 'kakao_required');
      expect((await read()).sql.denialReason, 'kakao_required');
      await expectLater(
        reader.readReconfirmation(shared, personal, _user, progress: progress),
        throwsA(isA<ReconfirmationLocalRejected>()),
      );
    },
  );

  test('old v1 seals still imply the Kakao denial only', () async {
    final local = await read();
    final record = await seal(local, _change, legacyBaseline: true);
    expect(record.denialReason, 'kakao_required');
    await commit(local, record);
    expect(await record.verify(), isTrue);
  });

  final consentKey = ConsentHistory.key(_fp);
  Map<String, Object?> consentHistory() => {
    'result': 'ok',
    'consent_state': 'active',
    'grant_id': _grant,
    'local_revoke': false,
    'suspended': false,
    'catchup_grant': null,
    'catchup_lineage_changed': false,
    'accepted_explicitly': false,
    'status': {
      'consent': {'state': 'active'},
    },
    'transitions': <Object?>[],
    'last_success_at': 1000,
    'last_g1': {
      'at': 1000,
      'member': _member,
      'dataset': _dataset,
      'session': _time,
    },
  };
  void writeHistory(Map<String, Object?> value) {
    FlutterSecureStorage.setMockInitialValues({
      ...secure,
      consentKey: jsonEncode(value),
    });
  }

  bool matches(
    ReconfirmationRecord record,
    ReconfirmationLocalSnapshot local,
  ) => record.matchesSnapshot(
    login: local.loginDigest,
    external: local.externalDigest,
    previousExternal: local.previousExternalDigest,
    legacyExternal: local.legacyExternalDigest,
    sql: local.sql.digest,
    legacySql: local.sql.legacyDigest,
    previousSql: local.sql.previousDigest,
  );

  Future<bool> matchesCurrent(ReconfirmationRecord record) async {
    try {
      return matches(record, await read());
    } on ReconfirmationLocalRejected {
      return false;
    }
  }

  test(
    'same-binding status refresh and display notices preserve the approval',
    () async {
      writeHistory(consentHistory());
      final start = await read();
      final record = await seal(start, _change);
      final store = CommunityStore.attached(db);
      final history = ConsentHistory(store);
      await history.event(
        _fp,
        'ok',
        'background-status',
        status: {
          'consent': {'state': 'active'},
        },
        grant: _grant,
      );
      await history.markG1(
        _fp,
        _member,
        _dataset,
        session: _time,
        successfulAt: DateTime.fromMillisecondsSinceEpoch(2000),
      );
      expect((await history.latest(_fp))?['last_success_at'], 1000);
      // Retain compatibility with the same-session timestamps older builds wrote.
      final refreshed = consentHistory()..['last_success_at'] = 2000;
      (refreshed['last_g1'] as Map)['at'] = 2000;
      writeHistory(refreshed);
      expect(matches(record, await read()), isTrue);
      final notice = {...ClientNotice.fallback, 'level': 'warning'};
      await meta('client_notice', jsonEncode(notice));
      await ClientNotice.markShown(store, notice);
      expect(matches(record, await read()), isTrue);
      await commit(start, record);
      await history.markG1(
        _fp,
        _member,
        _dataset,
        session: _time,
        successfulAt: DateTime.fromMillisecondsSinceEpoch(3000),
      );
      await db.delete('meta', where: 'key=?', whereArgs: ['client_notice']);
      expect(matches(record, await read()), isTrue);
      await meta('client_notice', jsonEncode(ClientNotice.fallback));
      expect(matches(record, await read()), isFalse);
    },
  );

  test(
    'removing a fulfilled version lock preserves the baseline and a new lock blocks',
    () async {
      final version = AppVersion.value;
      addTearDown(() => AppVersion.value = version);
      AppVersion.value = '3.0';
      final p = await SharedPreferences.getInstance();
      Future<void> require(String minimum) => p.setString(
        UpdateRequirement.prefsKey,
        jsonEncode(
          UpdateRequirement(
            locked: true,
            minVersion: minimum,
            decidedAt: 100,
          ).toJson(),
        ),
      );
      await require('2.9');
      final record = await seal(await read(), _change);
      expect((await UpdateRequirement.load(p)).locked, isFalse);
      expect(p.containsKey(UpdateRequirement.prefsKey), isFalse);
      expect(matches(record, await read()), isTrue);
      await require('3.1');
      expect(await matchesCurrent(record), isFalse);
    },
  );

  test(
    'retained byte-sensitive consent seals require the exact old history',
    () async {
      writeHistory(consentHistory());
      final initial = await read();
      const notice =
          '{"level":"info","message":"Fixture","min_version":{},"url":{}}';
      await meta('client_notice', notice);
      // Read the two original digest inputs the same way a retained row would.
      await meta(reconfirmationKey, (await seal(initial, _change)).encoded);
      final local = await read();
      final originalExternal = reconfirmationDigest('external', [
        {
          AppPrefsKeys.standaloneUsername: _user,
          AppPrefsKeys.officialSessionEpoch: 'fixture-epoch',
          AppPrefsKeys.sharingSelected: true,
          AppPrefsKeys.communityOwnerQuarantined: null,
          DirectKakaoOwner.prefsMemberIdKey: _member,
          DirectKakaoOwner.prefsOwnerRevisionKey: null,
          'native_config_generation': 2,
        },
        null,
        null,
        null,
        null,
        [_member, 'fixture', _member],
        ['community_connection_v1', secure['community_connection_v1']],
        [consentKey, jsonEncode(consentHistory())],
      ]);
      expect(local.legacyExternalDigest, originalExternal);
      final record = await seal(
        local,
        _change,
        externalDigest: originalExternal,
        sqlDigest: local.sql.previousDigest!,
      );
      await meta(reconfirmationKey, record.encoded);
      expect(await record.verify(), isTrue);
      expect(matches(record, await read()), isTrue);
      writeHistory({...consentHistory(), 'last_success_at': 2000});
      expect(matches(record, await read()), isFalse);
      writeHistory({...consentHistory(), 'grant_id': _connection});
      expect(await matchesCurrent(record), isFalse);
    },
  );

  test(
    'clearG1 consumes the evidence and changes the external digest',
    () async {
      writeHistory(consentHistory());
      final record = await seal(await read(), _change);
      await ConsentHistory(CommunityStore.attached(db)).clearG1(_fp);
      expect(await matchesCurrent(record), isFalse);
    },
  );

  test('duplicate consent timestamp keys remain byte-sensitive', () async {
    final history = consentHistory();
    writeHistory(history);
    final record = await seal(await read(), _change);
    FlutterSecureStorage.setMockInitialValues({
      ...secure,
      consentKey: jsonEncode(history).replaceFirst(
        '"last_success_at":1000',
        '"last_success_at":2000,"last_success_at":1000',
      ),
    });
    expect(await matchesCurrent(record), isFalse);
  });

  for (final entry in <String, Object?>{
    'result': 'kakao_required',
    'grant_id': _connection,
    'catchup_grant': _grant,
    'catchup_lineage_changed': true,
    'accepted_explicitly': true,
    'transitions': ['changed'],
    'status': {'unexpected': true},
    'unknown': true,
    'last_success_at': true,
    'last_g1': 'invalid',
  }.entries) {
    test('consent evidence detects ${entry.key} changes', () async {
      writeHistory(consentHistory());
      final record = await seal(await read(), _change);
      writeHistory({...consentHistory(), entry.key: entry.value});
      expect(await matchesCurrent(record), isFalse);
    });
  }
  for (final entry in <String, Object?>{
    'member': '99999',
    'dataset': _local,
    'session': 'changed',
    'migrated': true,
    'seeded': true,
    'at': 1000.5,
    'unknown': true,
  }.entries) {
    test('last G1 evidence detects ${entry.key} changes', () async {
      final history = consentHistory();
      writeHistory(history);
      final record = await seal(await read(), _change);
      writeHistory({
        ...history,
        'last_g1': {...history['last_g1'] as Map, entry.key: entry.value},
      });
      expect(await matchesCurrent(record), isFalse);
    });
  }
  for (final entry in <String, Object?>{
    'local_revoke': true,
    'suspended': true,
    'consent_state': 'revoked',
  }.entries) {
    test('consent evidence rejects ${entry.key}', () async {
      writeHistory({...consentHistory(), entry.key: entry.value});
      await expectLater(read(), throwsA(isA<ReconfirmationLocalRejected>()));
    });
  }

  test(
    'operational writes do not change the observation or approval CAS',
    () async {
      final store = CommunityStore.attached(db);
      String ingestStatus(int contract, {String grant = _grant}) => jsonEncode({
        'consent': {
          'state': 'active',
          'grant_id': grant,
          'policy_version': 'policy',
        },
        'ingest': {
          'contracts': [contract],
          'raw_policy_version': 'v$contract',
        },
      });
      await meta('ingest_status', ingestStatus(1));
      final local = await read();
      final record = await seal(local, _change);
      const owner = 'run:fixture:startup';
      expect(
        await store.acquireLease('upload', owner, const Duration(minutes: 1)),
        isTrue,
      );
      for (final entry in {
        'ingest_status': ingestStatus(2),
        'manifest_scope': '$_dataset:5',
        'upload_pause': jsonEncode({
          'paused': true,
          'resume_at': null,
          'wake_at': null,
          'message': null,
          'source': 'status',
          'saved_at': 123,
        }),
        'last_status_work_at': '2026-11-26T01:01:00.000Z',
        'raw_backfill_pace': '{"day":"2026-11-26","fg":1,"bg":0}',
        'raw_backfill_progress_call': jsonEncode({
          'day': '2026-11-26',
          'at': 123,
          'key': jsonEncode(['done', null, null, 'ok', false, false, false]),
        }),
        'progress_report.last': '{"connection":{"at":123}}',
        'progress_report.maintenance': '{"at":"$_time","resume_at":null}',
        'progress_report.result':
            '{"at":123,"status":"skipped","detail":"pace"}',
      }.entries) {
        await meta(entry.key, entry.value);
        expect((await read()).sql.digest, local.sql.digest, reason: entry.key);
      }
      await commit(local, record);
      await store.releaseLease('upload', owner);
      expect((await read()).sql.digest, local.sql.digest);
      expect((await read()).sql.approval, record.encoded);
      await meta('ingest_status', ingestStatus(2, grant: _connection));
      expect((await read()).sql.digest, isNot(local.sql.digest));
    },
  );

  test('a retained approval can match its original SQL digest', () async {
    final local = await read();
    final legacySql = reconfirmationDigest('sql', [
      {
        for (final row in await db.query('meta'))
          row['key'] as String: row['value'],
      },
      ['context', 'leases', 'meta', 'source_journal'],
      (await db.query('context')).single,
      [
        {...(await db.query('source_journal')).single, 'count': 1},
      ],
      [],
    ]);
    expect(legacySql, isNot(local.sql.digest));
    final record = await seal(local, _change, sqlDigest: legacySql);
    await meta(reconfirmationKey, record.encoded);
    Future<bool> matches() async {
      final observed = await read();
      return record.matchesSnapshot(
        login: observed.loginDigest,
        external: observed.externalDigest,
        sql: observed.sql.digest,
        legacySql: observed.sql.legacyDigest,
      );
    }

    expect(await matches(), isTrue);
    await meta('access_denial_revision_v1', '11');
    expect(await matches(), isFalse);
  });

  for (final (name, owner) in [
    ('revoke', 'revoke:$_operation'),
    ('auth_refresh', 'auth:$_operation'),
    ('v3-attestation', _operation),
  ]) {
    test(
      '$name still blocks an existing candidate and the approval CAS',
      () async {
        final local = await read();
        final record = await seal(local, _change);
        await db.insert('leases', {
          'name': name,
          'owner': owner,
          'until': _time,
        });
        final pending = throwsA(
          isA<ReconfirmationLocalRejected>().having(
            (error) => error.reason,
            'reason',
            ReconfirmationLocalFailure.pending,
          ),
        );
        await expectLater(read(), pending);
        await expectLater(commit(local, record), pending);
      },
    );
  }

  test(
    'an active personal writer must drain before observing or sealing',
    () async {
      final first = await read();
      final record = await seal(first, _change);
      final store = CommunityStore.attached(db);
      await store.acquireLease(
        'personal_sync',
        _operation,
        const Duration(minutes: 1),
      );
      await expectLater(read(), throwsA(isA<DatabaseStorageBusy>()));
      await expectLater(
        commit(first, record),
        throwsA(isA<DatabaseStorageBusy>()),
      );
      await store.releaseLease('personal_sync', _operation);
      expect(matches(record, await read()), isTrue);
    },
  );

  for (final name in ['personal_sync', 'rebuild', 'consent-history:$_fp']) {
    test('$name remains part of the compared SQL evidence', () async {
      final local = await read();
      final record = await seal(local, _change);
      await db.insert('leases', {
        'name': name,
        'owner': _operation,
        'until': '2000-01-01T00:00:00.000Z',
      });
      expect((await read()).sql.digest, isNot(local.sql.digest));
      await expectLater(commit(local, record), throwsA(isA<AuthFenceWait>()));
    });
  }

  for (final (key, value) in [
    ('offline_capture', '{"blocked_reason":"consent_denied"}'),
    ('raw_backfill', '{"scope":"changed"}'),
    ('source_generation', '2'),
    ('client_notice_shown', '{"unknown":true}'),
  ]) {
    test('$key remains in the SQL baseline', () async {
      final local = await read();
      final record = await seal(local, _change);
      await meta(key, value);
      expect(matches(record, await read()), isFalse);
      await expectLater(commit(local, record), throwsA(isA<AuthFenceWait>()));
    });
  }

  test('raw receipt bytes remain bound to the approval CAS', () async {
    final local = await read();
    final record = await seal(local, _change);
    await meta(_receiptKey, jsonEncode(_receipt()));
    expect((await read()).sql.digest, isNot(local.sql.digest));
    await expectLater(commit(local, record), throwsA(isA<AuthFenceWait>()));
  });

  for (final (context, denial) in [
    ('official_account_change', 'kakao_required'),
    ('gate:kakao_required', 'reauth_required'),
    ('gate:unrelated', 'kakao_required'),
    ('official_account_change', 'unrelated'),
  ]) {
    test('rejects inactive pair $context / $denial', () async {
      await inactive(context, denial);
      await expectLater(read(), throwsA(isA<ReconfirmationLocalRejected>()));
    });
  }

  for (final mutation in <String, Object?>{
    'source_app': 'different-app',
    'dataset_key': 'f' * 64,
    'inactive_reason': 'gate:needs_foreground',
    'writer_epoch': 6,
    'consent_grant_id': _operation,
    'connection_id': _change,
    'policy_version': 'different-policy',
    'verified_at': '2026-11-31T00:00:00.000Z',
  }.entries) {
    test('reports context evidence for changed ${mutation.key}', () async {
      await read();
      await db.update('context', {mutation.key: mutation.value});
      await expectLater(
        reader.readReconfirmation(shared, personal, _user, allowActive: true),
        throwsA(
          isA<ReconfirmationLocalRejected>()
              .having(
                (error) => error.reason,
                'reason',
                ReconfirmationLocalFailure.evidence,
              )
              .having(
                (error) => error.diagnostic,
                'diagnostic',
                ReconfirmationReason.context,
              ),
        ),
      );
    });
  }

  for (final field in ['local_revoke', 'suspended', 'consent_state']) {
    test(
      'retained history with $field cannot supply reconfirmation evidence',
      () async {
        final key = 'community_consent_history_v1:$_fp';
        final history = jsonDecode(secure[key]!) as Map;
        history[field] = field == 'consent_state' ? 'revoked' : true;
        FlutterSecureStorage.setMockInitialValues({
          ...secure,
          key: jsonEncode(history),
        });
        await expectLater(read(), throwsA(isA<ReconfirmationLocalRejected>()));
      },
    );
  }

  test(
    'changed raw fence conflicts even when the JSON value is the same',
    () async {
      final local = await read();
      final record = await seal(local, _change);
      await meta(reconfirmationFenceKey, jsonEncode(_fence()));
      await expectLater(commit(local, record), throwsA(isA<AuthFenceWait>()));
      expect((await read()).sql.approval, isNull);
    },
  );

  test('expiry or cancellation before or during insert rolls back', () async {
    final local = await read();
    final record = await seal(local, _change);
    await expectLater(
      commit(local, record, fresh: () => false),
      throwsA(isA<AuthFenceWait>()),
    );
    var checks = 0;
    await expectLater(
      commit(local, record, fresh: () => checks++ == 0),
      throwsA(isA<AuthFenceWait>()),
    );
    expect((await read()).sql.approval, isNull);
  });

  test('60-second threshold and bearer expiry both refuse CAS', () async {
    final local = await read();
    final approved = await seal(local, _change);
    final now = DateTime.parse(_time);
    final later = now.add(const Duration(seconds: 10));
    bool allowed(Duration age, DateTime exp) =>
        reconfirmationEvidenceIsFresh(age: age, expiresAt: exp, now: now);
    expect(allowed(const Duration(milliseconds: 59999), later), isTrue);
    await expectLater(
      commit(
        local,
        approved,
        fresh: () => allowed(const Duration(seconds: 60), later),
      ),
      throwsA(isA<AuthFenceWait>()),
    );
    await expectLater(
      commit(local, approved, fresh: () => allowed(Duration.zero, now)),
      throwsA(isA<AuthFenceWait>()),
    );
    expect((await read()).sql.approval, isNull);
  });

  test(
    'a copied file has a different subject even with the original MAC',
    () async {
      final local = await read();
      Future<String> identity(File file) async => reconfirmationDigest(
        'files',
        [_install, await DatabaseFiles.identity(file)],
      );
      final path = File(shared);
      final originalIdentity = await identity(path);
      final record = await seal(local, _change, filesDigest: originalIdentity);
      await commit(local, record);
      final copy = await path.copy('${directory.path}/other.db');
      expect(await record.verify(), isTrue);
      expect(
        record.matchesFiles(
          installation: _install,
          filesDigest: originalIdentity,
        ),
        isTrue,
      );
      expect(
        record.matchesFiles(
          installation: _install,
          filesDigest: await identity(copy),
        ),
        isFalse,
      );
    },
  );

  test(
    'tamper and installation key replacement make the seal unusable',
    () async {
      final record = await seal(await read(), _change);
      final raw = jsonDecode(record.encoded) as Map;
      (raw['seal'] as Map)['mac'] = '0' * 64;
      expect(
        await ReconfirmationRecord.parse(jsonEncode(raw)).verify(),
        isFalse,
      );
      (raw['subject'] as Map)['files'] = '0' * 64;
      expect(() => assertParse(raw), throwsFormatException);
      sealKey = 'installation-two';
      expect(await record.verify(), isFalse);
    },
  );

  test(
    'independent denial and settings ABA change the baseline digest',
    () async {
      final first = await read();
      await meta('access_denial_revision_v1', '11');
      final sqlDenial = await read();
      expect(sqlDenial.sql.digest, isNot(first.sql.digest));
      expect(sqlDenial.externalDigest, first.externalDigest);

      await meta('access_denial_revision_v1', '10');
      SharedPreferences.setMockInitialValues({
        ...prefs,
        'community_access_revision_v1': '11',
      });
      final prefsDenial = await read();
      expect(prefsDenial.sql.digest, first.sql.digest);
      expect(prefsDenial.externalDigest, isNot(first.externalDigest));

      SharedPreferences.setMockInitialValues({
        ...prefs,
        'native_config_generation': 4,
      });
      final after = await read();
      expect(after.username, first.username);
      expect(after.externalDigest, isNot(first.externalDigest));
    },
  );

  final metaMutations = <String, (String, Object? Function())>{
    'unrelated grant': (
      reconfirmationFenceKey,
      () {
        final fence = _fence();
        final scope = (fence['remote_scopes'] as List).single as Map;
        scope['history'] = [
          {..._history, 'grant': _local},
        ];
        return fence;
      },
    ),
    'unresolved remote scope': (
      reconfirmationFenceKey,
      () {
        final fence = _fence();
        ((fence['remote_scopes'] as List).single as Map)['unresolved'] = true;
        return fence;
      },
    ),
    'changed target': (
      reconfirmationFenceKey,
      () => {..._fence(), 'target_digest': _hash},
    ),
    'unrelated receipt generation': (
      _receiptKey,
      () => {..._receipt(), 'generation': '2'},
    ),
    'receipt key mismatch': (
      _receiptKey,
      () => {..._receipt(), 'operation_id': _local},
    ),
    'additional receipt': ('$reconfirmationReceiptPrefix$_local', _receipt),
    'dataset history': ('dataset_history', () => [_local]),
    'pending deletion': ('deletion_pending:$_local', () => {'v': 1}),
    'revoke pending': ('revoke_pending', () => {'v': 1}),
    'upload ownership evidence': ('ownership_upload:$_owner', () => {'v': 1}),
    'unknown writer': ('unknown_writer', () => {'v': 1}),
    'partial approval': (reconfirmationKey, () => {'v': 1}),
  };
  for (final entry in metaMutations.entries) {
    test('rejects ${entry.key}', () async {
      final (key, value) = entry.value;
      await meta(key, jsonEncode(value()));
      await expectLater(read(), throwsA(isA<ReconfirmationLocalRejected>()));
    });
  }

  test(
    'rejects a conflicting source journal or a rotated local dataset',
    () async {
      await db.update('source_journal', {'local_dataset_id': _grant});
      await expectLater(read(), throwsA(isA<ReconfirmationLocalRejected>()));
      await db.update('source_journal', {
        'local_dataset_id': _local,
        'consent_grant_id': _grant,
      });
      await db.update('context', {
        'inactive_reason': 'official_account_change',
      });
      await expectLater(read(), throwsA(isA<ReconfirmationLocalRejected>()));
    },
  );

  test('rejects personal pending and reassigned direct owner', () async {
    final db = await databaseFactory.openDatabase(personal);
    try {
      await db.insert('sync_meta', {
        'key': 'official_account_change_pending',
        'value': 'fixture',
      });
      await expectLater(read(), throwsA(isA<ReconfirmationLocalRejected>()));
      await db.delete(
        'sync_meta',
        where: 'key = ?',
        whereArgs: ['official_account_change_pending'],
      );
      await db.update(
        'sync_meta',
        {'value': '999'},
        where: 'key = ?',
        whereArgs: [LocalDbService.kakaoMemberMetaKey],
      );
      await expectLater(read(), throwsA(isA<ReconfirmationLocalRejected>()));
    } finally {
      await db.close();
    }
  });

  test(
    'origin writer must equal the reconfirmation connection: prior writer is pending, live writer passes',
    () async {
      const liveConnection = '9a9a1ca6-6d1f-4a55-9d36-0f5d4f0f8b31';
      const liveEpoch = 337;
      const oldConnection = 'f3955c45-1f9e-4a4b-8f1c-3f0b8c6a1d22';
      const oldEpoch = 330;
      const incarnation = '5b0e7f3a-4c2d-4e1f-8a9b-000000000abc';
      final liveContext = {
        ..._context(),
        'connection_id': liveConnection,
        'writer_epoch': liveEpoch,
      };
      await meta(
        reconfirmationFenceKey,
        jsonEncode({
          ..._fence(),
          'remote_scopes': [
            {
              'owner': _owner,
              'namespace': _project,
              'context': liveContext,
              'history': [_history],
            },
          ],
        }),
      );
      await meta(
        _receiptKey,
        jsonEncode({
          ..._receipt(),
          'effects': [
            {
              'effect': 'deactivated',
              'before': liveContext,
              'after': {
                ...liveContext,
                'state': 'inactive',
                'inactive_reason': 'official_account_change',
              },
              'before_dataset': _local,
              'after_dataset': _local,
            },
          ],
        }),
      );
      await meta('db_incarnation', incarnation);
      await db.update('context', {
        ...liveContext,
        'state': 'inactive',
        'inactive_reason': 'gate:kakao_required',
      });
      await db.update('source_journal', {
        'connection_id': liveConnection,
        'writer_epoch': liveEpoch,
      });
      FlutterSecureStorage.setMockInitialValues({
        ...secure,
        'community_connection_v1': jsonEncode({
          'v': 1,
          'connection_id': liveConnection,
          'connection_secret': 'fixture-secret',
          'dataset_key': _dataset,
          'project_namespace': _project,
          'writer_epoch': liveEpoch,
        }),
      });
      Map<String, Object?> origin(String connection, int epoch) => {
        'grant_id': _grant,
        'owner_id': _owner,
        'dataset_key': _dataset,
        'local_dataset_id': _local,
        'db_incarnation': incarnation,
        'revocation_revision': 0,
        'recorded_at': _time,
        'contributor_fingerprint': _fp,
        'connection_id': connection,
        'writer_epoch': epoch,
      };

      await meta(
        localCaptureOriginMetaKey,
        jsonEncode(origin(oldConnection, oldEpoch)),
      );
      await expectLater(
        read(),
        throwsA(
          isA<ReconfirmationLocalRejected>().having(
            (error) => error.reason,
            'reason',
            ReconfirmationLocalFailure.pending,
          ),
        ),
      );

      await meta(
        localCaptureOriginMetaKey,
        jsonEncode(origin(liveConnection, liveEpoch)),
      );
      final local = await read();
      expect(local.sql.binding.connection, liveConnection);
      expect(local.sql.binding.epoch, liveEpoch);
    },
  );
}

void assertParse(Map raw) => ReconfirmationRecord.parse(jsonEncode(raw));
