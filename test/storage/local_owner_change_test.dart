import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/shared_scope_assessment.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/gate/gate_state.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/kakao_owner.dart';
import '../support/auth_protocol_adapter.dart';
import '../support/legacy_unshared_owner_change.dart';
import '../support/rebuild_personal_commit.dart';

const _a = testKakaoId;
const _b = '910022';
const _fixtureOfficial = 'fixture-official';
const _bindingRevision = '0a07421a-4411-46b8-8441-cc6a78ca4120';

class _FailingStorage extends FlutterSecureStorage {
  String? rejectKey;

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) {
    if (key.startsWith(rejectKey ?? '\u0000')) {
      throw const FileSystemException('fixture storage unavailable');
    }
    return super.write(key: key, value: value);
  }
}

class _FailingPrefs extends InMemorySharedPreferencesStore {
  _FailingPrefs.withData(super.data) : super.withData();
  String? rejectKey;

  @override
  Future<bool> setValue(String valueType, String key, Object value) {
    if (key == 'flutter.$rejectKey') return Future.value(false);
    return super.setValue(valueType, key, value);
  }
}

class _OfficialSessionReadHook extends TestFlutterSecureStoragePlatform {
  _OfficialSessionReadHook(super.data, this.afterRead);

  final Future<void> Function() afterRead;

  @override
  Future<String?> read({
    required String key,
    required Map<String, String> options,
  }) async {
    final value = await super.read(key: key, options: options);
    if (key == StandaloneAuthService.sessionStorageKey) await afterRead();
    return value;
  }
}

Future<void> _holdFile((String, SendPort, SendPort) args) async {
  final (path, ready, done) = args;
  final release = ReceivePort();
  try {
    await DatabaseStorage.withExchange(path, () async {
      ready.send(release.sendPort);
      await release.first;
    });
    done.send(true);
  } on Exception {
    ready.send(false);
  } finally {
    release.close();
  }
}

Future<Map<String, List<Map<String, Object?>>>> _snapshot(Database db) async {
  final names = await db.rawQuery(
    "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name",
  );
  String quote(String name) => '"${name.replaceAll('"', '""')}"';
  final tables = <String, List<Map<String, Object?>>>{};
  for (final entry in names) {
    final name = entry['name'] as String;
    final table = quote(name);
    final columns = await db.rawQuery('PRAGMA table_info($table)');
    final types = [
      for (final (index, column) in columns.indexed)
        'typeof(${quote(column['name'] as String)}) AS "__fixture_type_$index"',
    ];
    final condition = name == 'sync_meta' ? ' WHERE key <> ?' : '';
    tables[name] = await db.rawQuery(
      'SELECT *, ${types.join(', ')} FROM $table$condition',
      name == 'sync_meta' ? [LocalDbService.kakaoMemberMetaKey] : null,
    );
  }
  return tables;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory dir;
  late CommunityStore store;
  late String personalPath;
  late DirectKakaoOwner local;
  late _FailingStorage storage;
  late _FailingPrefs preferences;
  late String datasetKey;
  late bool active;
  late int bindingReads;
  late String nextState;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('owner-change-test-');
    await databaseFactory.setDatabasesPath(dir.path);
    final oldValues = <String, Object>{
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: _fixtureOfficial,
      AppPrefsKeys.officialSessionEpoch: 'fixture-epoch',
      'native_config_generation': 7,
      DirectKakaoOwner.prefsMemberIdKey: _a,
    };
    SharedPreferences.setMockInitialValues(oldValues);
    preferences = _FailingPrefs.withData({
      for (final entry in oldValues.entries)
        'flutter.${entry.key}': entry.value,
    });
    SharedPreferencesStorePlatform.instance = preferences;
    FlutterSecureStorage.setMockInitialValues({
      StandaloneAuthService.sessionStorageKey: const OfficialSession(
        token: 'fixture',
        username: _fixtureOfficial,
        epoch: 'fixture-epoch',
        cookies: {'JSESSIONID': 'fixture'},
      ).encode(),
    });
    storage = _FailingStorage();
    local = DirectKakaoOwner(
      backend: FakeDirectKakaoBackend(memberId: int.parse(_b)),
      nativeAppKey: 'fixture-key',
      storage: storage,
    );
    store = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
    personalPath = await LocalDbService.getDbPath();
    final db = await LocalDbService.db;
    await stampOwner(db, owner: _a);
    await db.insert('reports', {
      'ID': 'report',
      '신고번호': 'fixture-report',
      '신고명': '시험\n신고',
      '별점': 4,
      '별점사유': '',
      '감시목록': 'Y',
      '위도': 38.5,
      '신고내용': null,
      'category': 'traffic',
    });
    await db.insert('report_override', {
      'ID': 'report',
      'column_name': '신고명',
      'value': '직접 수정',
      'updated_at': 19,
    });
    await db.insert('report_detail_raw', {
      'ID': 'report',
      'raw_zlib': Uint8List.fromList([0, 3, 255, 128]),
      'raw_sha256': 'fixture',
      'raw_size': 4,
      'fetched_at': 'fixture',
      'source': 'fixture',
    });
    await LocalDbService.setMeta('watchlist', 'fixture-report');
    await db.insert('sync_meta', {'key': 'null_fixture', 'value': null});
    await db.insert('sync_meta', {'key': 'empty_fixture', 'value': ''});
    datasetKey = datasetKeyForOfficialId(_fixtureOfficial);
    active = true;
    bindingReads = 0;
    nextState = 'confirmed';
  });

  tearDown(() async {
    LocalOwnerChange.afterCheckpoint = null;
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  Future<OwnerChangeAttempt> capture({String state = 'other'}) =>
      LocalOwnerChange.capture(
        datasetKey: datasetKey,
        authenticatedMember: _a,
        conflict: {
          'protocol': 1,
          'state': state,
          'binding_revision': _bindingRevision,
        },
        current: () => active,
        owner: local,
      );

  Future<OwnerChangeReview> review({
    String member = _b,
    OwnerBindingRecheck? recheck,
    bool pinConnection = true,
  }) async {
    final attempt = await capture();
    final candidate = await local.authenticateCandidate(
      chooseMethod: (_) async => KakaoLoginMethod.account,
      current: () => active,
      databaseScope: pinConnection
          ? LocalDbService.ownerConfirmationScope
          : null,
    );
    return LocalOwnerChange.review(
      attempt,
      candidate: candidate!,
      session: OwnerChangeSession(
        kakaoMember: member,
        isCurrent: () => active,
        recheck:
            recheck ??
            ({required datasetKey, required expectedBindingRevision}) async {
              expect(datasetKey, datasetKeyForOfficialId(_fixtureOfficial));
              expect(expectedBindingRevision, _bindingRevision);
              bindingReads++;
              return {'protocol': 1, 'state': nextState};
            },
      ),
    );
  }

  Matcher rejects(OwnerChangeFailure reason) => throwsA(
    isA<OwnerChangeRejected>().having((e) => e.failure, 'failure', reason),
  );

  List<String> ownerErrors() {
    final previous = RuntimeDiagnostics.sink;
    final errors = <String>[];
    RuntimeDiagnostics.sink = (line) {
      if (!line.startsWith('${RuntimeDiagnostics.tag} ')) return;
      final event =
          jsonDecode(line.substring(RuntimeDiagnostics.tag.length + 1)) as Map;
      if (event['event'] != 'owner' || event['stage'] != 'error') return;
      expect(
        event.keys,
        unorderedEquals([
          'v',
          'pid',
          'source',
          'seq',
          'event',
          'stage',
          'code',
        ]),
      );
      errors.add(event['code'] as String);
    };
    addTearDown(() => RuntimeDiagnostics.sink = previous);
    return errors;
  }

  Future<void> seedSharedLogin(
    DateTime expires, {
    String login = 'fixture-login',
  }) => const FlutterSecureStorage().write(
    key: CommunityAuthService.sessionKey,
    value: jsonEncode({
      'v': 1,
      'user_id': 'fixture-shared-owner',
      'login_instance': login,
      'kakao_id': _a,
      'connected_at': '2026-01-01T00:00:00.000Z',
      'state': 'active',
      'access_token': 'fixture-access',
      'refresh_token': 'fixture-refresh',
      'expires_at': expires.millisecondsSinceEpoch ~/ 1000,
    }),
  );

  test('owner change survives same sharing login token refresh', () async {
    installAuthProtocolAdapter();
    addTearDown(clearAuthProtocolAdapter);
    final originalAuth = CommunityAuthService.instance;
    addTearDown(() => CommunityAuthService.instance = originalAuth);
    var now = DateTime.utc(2026);
    var refreshes = 0;
    final transport = MockClient((request) async {
      expect(request.url.path, '/auth/v1/token');
      expect(request.url.queryParameters['grant_type'], 'refresh_token');
      refreshes++;
      return http.Response(
        jsonEncode({
          'access_token': 'fixture-rotated-access',
          'refresh_token': 'fixture-rotated-refresh',
          'expires_in': 3600,
        }),
        200,
      );
    });
    addTearDown(transport.close);
    final auth = CommunityAuthService(
      config: CommunityAuthConfig.validate(
        url: 'https://example.test',
        key: 'sb_publishable_test',
      ),
      now: () => now,
      refreshLock: (action) => action(),
      client: transport,
    );
    CommunityAuthService.instance = auth;
    await seedSharedLogin(now.add(const Duration(minutes: 5)));
    final checked = await review(
      recheck: ({required datasetKey, required expectedBindingRevision}) async {
        bindingReads++;
        if (bindingReads == 1) {
          now = now.add(const Duration(minutes: 6));
          expect(
            (await auth.getAccessTokenResult()).status,
            CommunityTokenStatus.ok,
          );
        }
        return {'protocol': 1, 'state': 'confirmed'};
      },
    );
    await LocalOwnerChange.commit(checked);
    expect(refreshes, 1);
    expect(bindingReads, 2);
    expect(await LocalDbService.dbOwner(), _b);
  });

  test('an unfinished personal rebuild blocks the owner change; a finished one does not', () async {
    await seedPersonalRebuildJob(state: 'paused');
    await expectLater(review(), rejects(OwnerChangeFailure.busy));
    expect(await LocalDbService.dbOwner(), _a);
    await updateOnlyPersonalRebuildJob({'state': 'completed'});
    await review(); // 끝난 run 은 계정 교체를 막지 않는다.
    expect(await LocalDbService.dbOwner(), _a);
  });

  test(
    'same sharing account with a replacement login instance rejects review',
    () async {
      final errors = ownerErrors();
      final expiry = DateTime.now().add(const Duration(hours: 1));
      await seedSharedLogin(expiry);
      await expectLater(
        review(
          recheck:
              ({required datasetKey, required expectedBindingRevision}) async {
                await seedSharedLogin(expiry, login: 'fixture-replacement');
                return {'protocol': 1, 'state': 'confirmed'};
              },
        ),
        rejects(OwnerChangeFailure.scopeChanged),
      );
      expect(errors, ['owner_change_sharing_scope_changed']);
      expect(await LocalDbService.dbOwner(), _a);
    },
  );

  test(
    'a stored sharing login without either login identity cannot authorize capture',
    () async {
      await seedSharedLogin(DateTime.now().add(const Duration(hours: 1)));
      const secure = FlutterSecureStorage();
      final raw = await secure.read(key: CommunityAuthService.sessionKey);
      final session = (jsonDecode(raw!) as Map)
        ..remove('login_instance')
        ..remove('connected_at');
      await secure.write(
        key: CommunityAuthService.sessionKey,
        value: jsonEncode(session),
      );
      await expectLater(capture(), rejects(OwnerChangeFailure.unavailable));
      expect(await LocalDbService.dbOwner(), _a);
      expect(bindingReads, 0);
    },
  );

  group('sharing scope after capture', () {
    const secure = FlutterSecureStorage();
    final validAt = DateTime.utc(2026, 1, 1, 0, 1);
    final expiresAt = validAt.add(const Duration(minutes: 5));
    final expiredAt = expiresAt.add(const Duration(seconds: 1));
    final historyKey = 'community_consent_history_v1:${'a' * 32}';
    late DateTime now;

    void useSharingServer(String url) {
      final client = MockClient((_) async => fail('Unexpected sharing HTTP'));
      addTearDown(client.close);
      CommunityAuthService.instance = CommunityAuthService(
        config: CommunityAuthConfig.validate(
          url: url,
          key: 'sb_publishable_test',
        ),
        now: () => now,
        client: client,
      );
    }

    setUp(() async {
      final original = CommunityAuthService.instance;
      addTearDown(() => CommunityAuthService.instance = original);
      now = validAt;
      useSharingServer('https://example.test');
      await seedSharedLogin(expiresAt);
    });

    Future<void> changeStoredLogin(
      void Function(Map<String, dynamic>) edit,
    ) async {
      final raw = await secure.read(key: CommunityAuthService.sessionKey);
      final value = jsonDecode(raw!) as Map<String, dynamic>;
      edit(value);
      await secure.write(
        key: CommunityAuthService.sessionKey,
        value: jsonEncode(value),
      );
    }

    Future<void> expectUnchangedOwnerAfter(
      Future<void> Function() change, {
      OwnerChangeFailure failure = OwnerChangeFailure.scopeChanged,
    }) async {
      final errors = ownerErrors();
      final personalBefore = await _snapshot(await LocalDbService.db);
      final communityBefore = await _snapshot(store.db);
      late Map<String, String> storageAfterChange;
      final checkpoints = <OwnerChangeCheckpoint>[];
      LocalOwnerChange.afterCheckpoint = (point) async =>
          checkpoints.add(point);

      await expectLater(
        review(
          recheck:
              ({required datasetKey, required expectedBindingRevision}) async {
                bindingReads++;
                await change();
                storageAfterChange = Map.of(await secure.readAll());
                return {'protocol': 1, 'state': 'confirmed'};
              },
        ),
        rejects(failure),
      );

      expect(bindingReads, 1);
      expect(errors, [
        if (failure == OwnerChangeFailure.scopeChanged)
          'owner_change_sharing_scope_changed',
      ]);
      expect(checkpoints, isEmpty);
      expect(await LocalDbService.dbOwner(), _a);
      expect(await local.currentKakaoId(), _a);
      expect(await _snapshot(await LocalDbService.db), personalBefore);
      expect(await _snapshot(store.db), communityBefore);
      expect(await secure.readAll(), storageAfterChange);
      expect(File('$personalPath.owner-change.json').existsSync(), isFalse);
      expect(File('$personalPath.owner-change.json.tmp').existsSync(), isFalse);
    }

    for (final (label, field, value) in [
      ('different user', 'user_id', 'fixture-other-user'),
      ('different login time', 'connected_at', '2026-01-01T00:00:01.000Z'),
      ('different Kakao member', 'kakao_id', _b),
      ('inactive login', 'state', 'reauth_required'),
    ]) {
      test('$label keeps A and rejects review', () async {
        await expectUnchangedOwnerAfter(
          () => changeStoredLogin((login) => login[field] = value),
        );
      });
    }

    test('deleting the sharing login keeps A and rejects review', () async {
      await expectUnchangedOwnerAfter(
        () => secure.delete(key: CommunityAuthService.sessionKey),
      );
    });

    test('another server namespace keeps A and rejects review', () async {
      await expectUnchangedOwnerAfter(
        () async => useSharingServer('https://another.test'),
      );
    });

    test(
      'a history entry with no sharing obligation still changes the observed scope',
      () async {
        await expectUnchangedOwnerAfter(
          () => secure.write(key: historyKey, value: '{"transitions":[]}'),
        );
      },
    );

    test(
      'a new consent grant triggers the sharing history guard before comparing scope',
      () async {
        await expectUnchangedOwnerAfter(
          () => secure.write(
            key: historyKey,
            value: '{"grant_id":"fixture-grant","transitions":[]}',
          ),
          failure: OwnerChangeFailure.sharingHistory,
        );
      },
    );

    test('changing sharing selection keeps A and rejects review', () async {
      await expectUnchangedOwnerAfter(() async {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool(AppPrefsKeys.sharingSelected, true);
      });
    });

    test('a legacy login differs from the same inactive login', () async {
      await changeStoredLogin((login) => login['state'] = 'reauth_required');
      await expectUnchangedOwnerAfter(
        () => changeStoredLogin((login) => login.remove('v')),
      );
    });

    for (final (label, before, after) in [
      ('usable to expired', validAt, expiredAt),
      ('expired to usable', expiredAt, validAt),
    ]) {
      test('$label with the same login completes owner change', () async {
        now = before;
        final errors = ownerErrors();
        final unchangedLogin = await secure.read(
          key: CommunityAuthService.sessionKey,
        );
        final personalBefore = await _snapshot(await LocalDbService.db);
        final communityBefore = await _snapshot(store.db);
        final checked = await review(
          recheck:
              ({required datasetKey, required expectedBindingRevision}) async {
                bindingReads++;
                now = after;
                return {'protocol': 1, 'state': 'confirmed'};
              },
        );
        await LocalOwnerChange.commit(checked);
        expect(bindingReads, 2);
        expect(errors, isEmpty);
        expect(await LocalDbService.dbOwner(), _b);
        expect(await local.currentKakaoId(), _b);
        expect(await _snapshot(await LocalDbService.db), personalBefore);
        expect(await _snapshot(store.db), communityBefore);
        expect(
          await secure.read(key: CommunityAuthService.sessionKey),
          unchangedLogin,
        );
        expect(File('$personalPath.owner-change.json').existsSync(), isFalse);
      });
    }
  });

  Future<String?> fileOwner(String path) async {
    final db = await openAppDatabaseForTest(path);
    try {
      return (await db.query(
            'sync_meta',
            where: 'key=?',
            whereArgs: [LocalDbService.kakaoMemberMetaKey],
          )).single['value']
          as String?;
    } finally {
      await db.close();
    }
  }

  test(
    'old direct-sync DB changes only the owner, and backup owners stay separate',
    () async {
      final original = '${dir.path}/before.db';
      await LocalDbService.exportBackup(original);
      final before = await _snapshot(await LocalDbService.db);
      final privateHistory = await _snapshot(store.db);
      final reviewed = await review();
      expect(await LocalDbService.dbOwner(), _a);
      expect(await local.currentKakaoId(), _a);
      expect(await _snapshot(await LocalDbService.db), before);
      expect(bindingReads, 1);
      await LocalOwnerChange.commit(reviewed);
      expect(bindingReads, 2);
      expect(await LocalDbService.dbOwner(), _b);
      expect(await local.currentKakaoId(), _b);
      expect(await _snapshot(await LocalDbService.db), before);
      expect(await _snapshot(store.db), privateHistory);
      expect(await fileOwner(original), _a);
      final newer = '${dir.path}/after.db';
      await LocalDbService.exportBackup(newer);
      expect(await fileOwner(newer), _b);
      await expectLater(
        restoreFreshDb(original, _b),
        throwsA(isA<ForeignDatabaseException>()),
      );
      final current = LocalDbService.currentKakaoId;
      LocalDbService.currentKakaoId = () async => _a;
      try {
        await expectLater(
          restoreFreshDb(newer, _a),
          throwsA(isA<ForeignDatabaseException>()),
        );
      } finally {
        LocalDbService.currentKakaoId = current;
      }
      await restoreFreshDb(newer, _b);
      final restored = await _snapshot(await LocalDbService.db);
      // Restore rebuilds its derived projection. The in-place change above
      // is compared against every table.
      for (final table in ['reports', 'report_detail_raw', 'report_override']) {
        expect(restored[table], before[table]);
      }
      expect(await LocalDbService.getMeta('watchlist'), 'fixture-report');
      expect(await LocalDbService.dbOwner(), _b);
    },
  );

  test('the old backup restores for the original owner', () async {
    final backup = '${dir.path}/a.db';
    await LocalDbService.exportBackup(backup);
    await restoreFreshDb(backup, _a);
    expect(await LocalDbService.dbOwner(), _a);
    expect(await LocalDbService.getMeta('watchlist'), 'fixture-report');
  });

  Future<void> saveOfficial(String label, Duration remaining) =>
      StandaloneAuthService.saveToken(
        label,
        username: _fixtureOfficial,
        generation: StandaloneAuthService.credentialGeneration,
        requireCurrentUsername: true,
        expiresAt: DateTime.now().add(remaining).millisecondsSinceEpoch,
        cookies: {'JSESSIONID': 'fixture-cookie-$label'},
      );

  test(
    'expired same-account session refreshes and later token rotation keeps the owner attempt',
    () async {
      await seedLegacyUnsharedOwnerChange(store);
      await saveOfficial('fixture-expired', const Duration(minutes: -20));
      final generation = StandaloneAuthService.credentialGeneration;
      final prefs = await SharedPreferences.getInstance();
      final epoch = prefs.getString(AppPrefsKeys.officialSessionEpoch);
      var logins = 0;
      StandaloneAuthService.passwordReaderOverride = () async =>
          'fixture-password';
      StandaloneAuthService.loginOverride = (username, _) async {
        expect(username, _fixtureOfficial);
        logins++;
        await saveOfficial('fixture-refreshed', const Duration(minutes: 10));
        return 'fixture-refreshed';
      };
      addTearDown(() {
        StandaloneAuthService.loginOverride = null;
        StandaloneAuthService.passwordReaderOverride = null;
      });
      final reviewed = await review(
        recheck:
            ({required datasetKey, required expectedBindingRevision}) async {
              bindingReads++;
              expect(datasetKey, datasetKeyForOfficialId(_fixtureOfficial));
              expect(expectedBindingRevision, _bindingRevision);
              await saveOfficial(
                'fixture-background-$bindingReads',
                const Duration(minutes: 10),
              );
              return {'protocol': 1, 'state': 'confirmed'};
            },
      );
      await LocalOwnerChange.commit(reviewed);
      expect(logins, 1);
      expect(bindingReads, 2);
      expect(StandaloneAuthService.credentialGeneration, generation);
      expect((await StandaloneAuthService.storedSession())!.epoch, epoch);
      expect(await LocalDbService.dbOwner(), _b);
      expect(await local.currentKakaoId(), _b);
    },
  );

  test(
    'same username with a changed official session epoch rejects an in-progress review',
    () async {
      await expectLater(
        review(
          recheck:
              ({required datasetKey, required expectedBindingRevision}) async {
                final prefs = await SharedPreferences.getInstance();
                await prefs.setString(
                  AppPrefsKeys.officialSessionEpoch,
                  'fixture-new-epoch',
                );
                await saveOfficial(
                  'fixture-new-session',
                  const Duration(minutes: 10),
                );
                return {'protocol': 1, 'state': 'confirmed'};
              },
        ),
        rejects(OwnerChangeFailure.scopeChanged),
      );
      expect(await LocalDbService.dbOwner(), _a);
      expect(await local.currentKakaoId(), _a);
      expect(File('$personalPath.owner-change.json').existsSync(), isFalse);
    },
  );

  test(
    'expired official session without saved login asks for official login',
    () async {
      await saveOfficial('fixture-expired', const Duration(minutes: -20));
      await expectLater(
        capture(),
        rejects(OwnerChangeFailure.officialLoginRequired),
      );
      expect(await LocalDbService.dbOwner(), _a);
      expect(await local.currentKakaoId(), _a);
      expect(File('$personalPath.owner-change.json').existsSync(), isFalse);
      expect(bindingReads, 0);
    },
  );

  for (final changeEpoch in [true, false]) {
    test(
      'official refresh diagnoses scope moved during renewal, epoch=$changeEpoch',
      () async {
        final errors = ownerErrors();
        await saveOfficial('fixture-expired', const Duration(minutes: -20));
        StandaloneAuthService.passwordReaderOverride = () async =>
            'fixture-password';
        StandaloneAuthService.loginOverride = (_, _) async {
          if (changeEpoch) {
            final prefs = await SharedPreferences.getInstance();
            await prefs.setString(
              AppPrefsKeys.officialSessionEpoch,
              'fixture-new-epoch',
            );
          } else {
            StandaloneAuthService.invalidateOperations();
          }
          await saveOfficial(
            'fixture-new-session',
            const Duration(minutes: 10),
          );
          return 'fixture-new-session';
        };
        addTearDown(() {
          StandaloneAuthService.loginOverride = null;
          StandaloneAuthService.passwordReaderOverride = null;
        });
        await expectLater(capture(), rejects(OwnerChangeFailure.scopeChanged));
        expect(errors, ['owner_change_official_scope_changed']);
        expect(await LocalDbService.dbOwner(), _a);
        expect(bindingReads, 0);
      },
    );
  }

  test(
    'owner change after first official login preparation on an unshared phone',
    () async {
      await seedUnsharedStartup(store);
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(AppPrefsKeys.standaloneUsername);
      SharingScope.install(SharingStatusService(store: store));
      addTearDown(SharingScope.resetForTest);
      final provider = ReportProvider();
      addTearDown(provider.dispose);
      await provider.init();
      provider.officialAccountNeedsReset = (_) async =>
          fail('unexpected remote lookup');
      expect(provider.standaloneUsername, isEmpty);
      expect(await store.meta(sharedScopeChangeRecordKey), isNull);
      await provider.prepareStandaloneAccount(_fixtureOfficial);
      expect(await store.meta(sharedScopeChangeRecordKey), isNotNull);
      await provider.setStandaloneConfig(_fixtureOfficial, phoneNumber: '');
      final receipt = (await store.meta(sharedScopeChangeRecordKey))!;
      final personalBefore = await _snapshot(await LocalDbService.db);
      final sharingBefore = await _snapshot(store.db);
      await provider.prepareStandaloneAccount(_fixtureOfficial);
      expect(await _snapshot(store.db), sharingBefore);
      await LocalOwnerChange.commit(await review());
      expect(await LocalDbService.dbOwner(), _b);
      expect(await local.currentKakaoId(), _b);
      expect(await _snapshot(await LocalDbService.db), personalBefore);
      expect(await _snapshot(store.db), sharingBefore);
      expect(await store.meta(sharedScopeChangeRecordKey), receipt);
      expect(jsonDecode(receipt)['remote_disposition'], 'not_applicable');
      expect(jsonDecode(receipt)['remote_scopes'], isEmpty);
      expect(bindingReads, 2);
    },
  );

  test(
    '2.7.6 unshared metadata survives A to B without editing the receipt',
    () async {
      final legacy = await seedLegacyUnsharedOwnerChange(store);
      final before = await _snapshot(store.db);
      expect(before['meta'], hasLength(10));
      expect(before['context'], hasLength(1));
      expect(before['rebuild_jobs'], hasLength(1));
      expect(
        before.entries
            .where((table) => table.value.isNotEmpty)
            .map((table) => table.key),
        unorderedEquals(['meta', 'context', 'rebuild_jobs']),
      );
      final personalBefore = await _snapshot(await LocalDbService.db);
      await LocalOwnerChange.commit(await review());
      expect(await LocalDbService.dbOwner(), _b);
      expect(await local.currentKakaoId(), _b);
      expect(await _snapshot(await LocalDbService.db), personalBefore);
      expect(await _snapshot(store.db), before);
      expect(await store.meta(sharedScopeChangeRecordKey), legacy);
      expect(bindingReads, 2);
    },
  );

  for (final (label, changeScope) in <(String, void Function(Map))>[
    ('owner', (scope) => scope['owner'] = 'fixture-owner'),
    ('namespace', (scope) => scope['namespace'] = 'fixture-namespace'),
    (
      'consent history',
      (scope) => scope['history'] = [
        {'grant': 'fixture-grant'},
      ],
    ),
    (
      'connection',
      (scope) => scope['context']['connection_id'] = 'fixture-connection',
    ),
    (
      'policy version',
      (scope) => scope['context']['policy_version'] = 'fixture-policy',
    ),
    ('missing context', (scope) => scope['context'] = null),
    (
      'missing nullable context column',
      (scope) => (scope['context'] as Map).remove('verified_at'),
    ),
    (
      'unknown context column at the same size',
      (scope) {
        final context = scope['context'] as Map;
        context.remove('verified_at');
        context['unknown_fixture_column'] = null;
      },
    ),
    (
      'unknown reason',
      (scope) => scope['context']['inactive_reason'] = 'consent_revoked',
    ),
    ('unresolved evidence', (scope) => scope['unresolved'] = true),
  ]) {
    test(
      'legacy receipt with $label continues to block owner change',
      () async {
        final legacy =
            jsonDecode(await seedLegacyUnsharedOwnerChange(store)) as Map;
        changeScope((legacy['remote_scopes'] as List).single as Map);
        final raw = jsonEncode(legacy);
        await store.setMeta(sharedScopeChangeRecordKey, raw);
        final before = await _snapshot(await LocalDbService.db);
        await expectLater(
          capture(),
          rejects(OwnerChangeFailure.sharingHistory),
        );
        expect(await store.meta(sharedScopeChangeRecordKey), raw);
        expect(await LocalDbService.dbOwner(), _a);
        expect(await local.currentKakaoId(), _a);
        expect(await _snapshot(await LocalDbService.db), before);
        expect(bindingReads, 0);
      },
    );
  }

  test(
    'legacy empty pending receipt with authority rejects owner admission',
    () async {
      final receipt = await seedLegacyUnsharedOwnerChange(store);
      await store.db.execute(AuthCommitFence.schema);
      await store.db.insert('auth_authority', {
        'id': 1,
        'format_version': 1,
        'db_incarnation': await store.meta('db_incarnation'),
        'auth_generation': 1,
        'phase': 'stable',
        'owner_id': 'fixture-owner',
        'login_instance': 'fixture-login',
      });
      final before = await _snapshot(store.db);
      await expectLater(capture(), rejects(OwnerChangeFailure.sharingHistory));
      expect(await _snapshot(store.db), before);
      expect(await store.meta(sharedScopeChangeRecordKey), receipt);
      expect(await LocalDbService.dbOwner(), _a);
      expect(await local.currentKakaoId(), _a);
      expect(bindingReads, 0);
    },
  );

  test(
    'corrupt official receipt never grants a private owner change',
    () async {
      await store.setMeta(sharedScopeChangeRecordKey, '{');
      await expectLater(capture(), rejects(OwnerChangeFailure.unavailable));
      expect(await store.meta(sharedScopeChangeRecordKey), '{');
      expect(await LocalDbService.dbOwner(), _a);
    },
  );

  test('an unprovable recovery preserves the file and credentials', () async {
    final reviewed = await review();
    LocalOwnerChange.afterCheckpoint = (point) async {
      if (point == OwnerChangeCheckpoint.sqlCommitted) {
        throw const FileSystemException('fixture cut');
      }
    };
    await expectLater(
      LocalOwnerChange.commit(reviewed),
      throwsA(isA<FileSystemException>()),
    );
    LocalOwnerChange.afterCheckpoint = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('native_config_generation', 8);
    await expectLater(
      LocalDbService.dbOwner(),
      rejects(OwnerChangeFailure.scopeChanged),
    );
    expect(await fileOwner(personalPath), _b);
    expect(await local.currentKakaoId(), _a);
    expect(File('$personalPath.owner-change.json').existsSync(), isTrue);
    await prefs.setInt('native_config_generation', 7);
    await expectLater(
      LocalDbService.dbOwner(),
      rejects(OwnerChangeFailure.scopeChanged),
    );
    final change = (await LocalOwnerChange.interruptedChange())!;
    final journal = File('$personalPath.owner-change.json');
    final prior = await journal.readAsString();
    final wrong = DirectKakaoOwner(
      backend: FakeDirectKakaoBackend(),
      nativeAppKey: 'fixture-key',
    );
    final confirmedA =
        await wrong.verify(interaction: acceptTestOwner, current: () => true)
            as LocalOwnerVerified;
    await expectLater(
      LocalOwnerChange.resumeInterruptedChange(
        change: change,
        localOwner: wrong,
        confirmation: confirmedA,
        screenCurrent: () => true,
      ),
      rejects(OwnerChangeFailure.wrongAccount),
    );
    expect(await local.currentKakaoId(), _a);
    expect(await journal.readAsString(), prior);
    final confirmedB =
        await local.verify(interaction: acceptTestOwner, current: () => true)
            as LocalOwnerVerified;
    await LocalOwnerChange.resumeInterruptedChange(
      change: change,
      localOwner: local,
      confirmation: confirmedB,
      screenCurrent: () => true,
    );
    expect(await LocalDbService.dbOwner(), _b);
    expect(await local.currentKakaoId(), _b);
    expect(await LocalOwnerChange.interruptedChange(), isNull);
  });

  test(
    'an interrupted official change and unreadable sharing evidence refuse entry',
    () async {
      final db = await LocalDbService.db;
      await db.insert('sync_meta', {
        'key': LocalDbService.officialChangePendingKey,
        'value': 'fixture',
      });
      await expectLater(capture(), rejects(OwnerChangeFailure.scopeChanged));
      await db.delete(
        'sync_meta',
        where: 'key=?',
        whereArgs: [LocalDbService.officialChangePendingKey],
      );
      await store.db.execute('DROP TABLE outbox');
      await expectLater(capture(), rejects(OwnerChangeFailure.unavailable));
      expect(await LocalDbService.dbOwner(), _a);
    },
  );

  for (final point in OwnerChangeCheckpoint.values) {
    test('reopen recovers interruption at ${point.name}', () async {
      final before = await _snapshot(await LocalDbService.db);
      final reviewed = await review();
      LocalOwnerChange.afterCheckpoint = (checkpoint) async {
        if (checkpoint == point) throw const FileSystemException('fixture cut');
      };
      await expectLater(
        LocalOwnerChange.commit(reviewed),
        throwsA(isA<FileSystemException>()),
      );
      LocalOwnerChange.afterCheckpoint = null;
      await LocalDbService.closeDb();
      final expected = point.index < OwnerChangeCheckpoint.sqlCommitted.index
          ? _a
          : _b;
      for (var reopen = 0; reopen < 2; reopen++) {
        expect(await LocalDbService.dbOwner(), expected);
        expect(await local.currentKakaoId(), expected);
        expect(await _snapshot(await LocalDbService.db), before);
        await LocalDbService.closeDb();
      }
      expect(File('$personalPath.owner-change.json').existsSync(), isFalse);
    });
  }

  for (final key in [
    'local_owner_kakao_change_v1:',
    'local_owner_kakao_accepted_v1',
  ]) {
    test(
      'secure write failure recovers the authoritative SQLite side',
      () async {
        final reviewed = await review();
        storage.rejectKey = key;
        await expectLater(
          LocalOwnerChange.commit(reviewed),
          throwsA(isA<FileSystemException>()),
        );
        storage.rejectKey = null;
        expect(await LocalDbService.dbOwner(), key.endsWith(':') ? _a : _b);
        expect(await local.currentKakaoId(), await LocalDbService.dbOwner());
      },
    );
  }

  for (final key in [
    DirectKakaoOwner.prefsMemberIdKey,
    DirectKakaoOwner.prefsOwnerRevisionKey,
  ]) {
    test(
      'preference write failure retains recovery for the committed owner',
      () async {
        final reviewed = await review();
        preferences.rejectKey = key;
        await expectLater(
          LocalOwnerChange.commit(reviewed),
          rejects(OwnerChangeFailure.unavailable),
        );
        expect(File('$personalPath.owner-change.json').existsSync(), isTrue);
        preferences.rejectKey = null;
        await LocalDbService.closeDb();
        expect(await LocalDbService.dbOwner(), _b);
        expect(await local.currentKakaoId(), _b);
      },
    );
  }

  test(
    'the final remote read must confirm the same revision before writes',
    () async {
      final reviewed = await review();
      nextState = 'binding_changed';
      await expectLater(
        LocalOwnerChange.commit(reviewed),
        rejects(OwnerChangeFailure.bindingChanged),
      );
      expect(bindingReads, 2);
      expect(await LocalDbService.dbOwner(), _a);
      expect(File('$personalPath.owner-change.json').existsSync(), isFalse);
    },
  );

  test('wrong account and absent conflict never open the operation', () async {
    await expectLater(
      capture(state: 'mine'),
      rejects(OwnerChangeFailure.bindingChanged),
    );
    await expectLater(
      review(member: _a),
      rejects(OwnerChangeFailure.wrongAccount),
    );
    expect(bindingReads, 0);
    expect(await LocalDbService.dbOwner(), _a);
  });

  test('active sync and an occupied file lease prevent changes', () async {
    final reviewed = await review(pinConnection: false);
    final inside = Completer<void>(), finish = Completer<void>();
    final running = SyncOperationAdmission.runPersonal(
      () async {
        inside.complete();
        await finish.future;
        return true;
      },
      false,
      openStore: () async => store,
    );
    await inside.future;
    await expectLater(
      LocalOwnerChange.commit(reviewed),
      rejects(OwnerChangeFailure.busy),
    );
    finish.complete();
    expect(await running, isTrue);

    await LocalDbService.closeDb();
    final ports = ReceivePort();
    final done = ReceivePort();
    final other = await Isolate.spawn(_holdFile, (
      personalPath,
      ports.sendPort,
      done.sendPort,
    ));
    try {
      final release = await ports.first.timeout(const Duration(seconds: 10));
      expect(release, isA<SendPort>());
      try {
        await expectLater(
          LocalOwnerChange.commit(reviewed),
          rejects(OwnerChangeFailure.busy),
        );
      } finally {
        (release as SendPort).send(true);
      }
      await done.first;
    } finally {
      ports.close();
      done.close();
      other.kill();
    }
    expect(await LocalDbService.dbOwner(), _a);
  });

  test(
    'an active backup or restore blocks before a second server read',
    () async {
      final reviewed = await review();
      await LocalDbService.withFileExclusiveForTest(() async {
        await expectLater(
          LocalOwnerChange.commit(reviewed),
          rejects(OwnerChangeFailure.busy),
        );
      });
      expect(bindingReads, 1);
      expect(await LocalDbService.dbOwner(), _a);
    },
  );

  test('configuration and dataset changes invalidate a review', () async {
    final errors = ownerErrors();
    final prefs = await SharedPreferences.getInstance();
    final configReview = await review();
    await prefs.setInt('native_config_generation', 8);
    await expectLater(
      LocalOwnerChange.commit(configReview),
      rejects(OwnerChangeFailure.scopeChanged),
    );
    await prefs.setInt('native_config_generation', 7);
    final datasetReview = await review();
    await store.setMeta('local_dataset_id', 'fixture-new-dataset');
    await expectLater(
      LocalOwnerChange.commit(datasetReview),
      rejects(OwnerChangeFailure.scopeChanged),
    );
    expect(await LocalDbService.dbOwner(), _a);
    expect(errors, [
      'owner_change_official_scope_changed',
      'owner_change_community_scope_changed',
    ]);
  });

  test(
    'consent and withdrawal block, a selected button and failed request do not',
    () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(AppPrefsKeys.sharingSelected, true);
      await store.db.insert('upload_runs', {
        'run_id': 'fixture-run',
        'trigger': 'test',
        'started_at': 'fixture',
        'result': 'auth_required',
      });
      final reviewed = await review();
      await store.setMeta('revoke_pending', '{}');
      await expectLater(
        LocalOwnerChange.commit(reviewed),
        rejects(OwnerChangeFailure.sharingHistory),
      );
      await store.db.delete(
        'meta',
        where: 'key=?',
        whereArgs: ['revoke_pending'],
      );
      await prefs.setBool(AppPrefsKeys.sharingHadValidConsent, true);
      await expectLater(capture(), rejects(OwnerChangeFailure.sharingHistory));
      await prefs.remove(AppPrefsKeys.sharingHadValidConsent);
      await prefs.setBool(AppPrefsKeys.communityOwnerQuarantined, true);
      await expectLater(capture(), rejects(OwnerChangeFailure.scopeChanged));
      expect(await LocalDbService.dbOwner(), _a);
    },
  );

  Future<void> insertObligation(
    String table, {
    Map<String, Object?> extra = const {},
  }) async {
    await store.db.execute(
      'CREATE TABLE IF NOT EXISTS "$table" (fixture TEXT NOT NULL)',
    );
    final schema = await store.db.rawQuery('PRAGMA table_info("$table")');
    final values = <String, Object?>{
      for (final spec in schema)
        if (spec['notnull'] == 1 && spec['dflt_value'] == null)
          spec['name'] as String: (spec['type'] as String).contains('INT')
              ? 1
              : 'fixture',
      ...extra,
    };
    // Isolate an outbox row from its parent source_journal row in this
    // deliberately inconsistent fixture so each guard is needed on its own.
    if (table == 'outbox') await store.db.execute('PRAGMA foreign_keys = OFF');
    try {
      await store.db.insert(table, values);
    } finally {
      if (table == 'outbox') await store.db.execute('PRAGMA foreign_keys = ON');
    }
  }

  Future<void> seedSecureEvidence(String key, Object value) =>
      const FlutterSecureStorage().write(key: key, value: jsonEncode(value));

  final admissionCases =
      <(String, OwnerChangeFailure, Future<void> Function())>[
        for (final table in [
          'outbox',
          'source_journal',
          'server_completed',
          'schedule_runs',
          'v3_source_cursor',
          'v3_source_queue',
          'v3_client_state',
          'legacy_outbox_handoff',
          'legacy_outbox_handoff_items',
          'legacy_outbox_history',
          'legacy_outbox_disposition',
          'legacy_outbox_resolution',
          'auth_transition_preparation',
        ])
          (
            table,
            OwnerChangeFailure.sharingHistory,
            () => insertObligation(
              table,
              extra: switch (table) {
                'outbox' => const {'state': 'pending'},
                'schedule_runs' => const {'state': 'due'},
                _ => const {},
              },
            ),
          ),
        (
          'context.state',
          OwnerChangeFailure.sharingHistory,
          () async {
            await store.db.insert('context', {'id': 1, 'state': 'active'});
          },
        ),
        for (final field in [
          'dataset_key',
          'connection_id',
          'consent_grant_id',
          'writer_epoch',
          'contributor_fingerprint',
        ])
          (
            'context.$field',
            OwnerChangeFailure.sharingHistory,
            () async {
              await store.db.insert('context', {
                'id': 1,
                'state': 'inactive',
                field: field == 'writer_epoch' ? 1 : 'fixture',
              });
            },
          ),
        (
          'sharing_capture_origin_v1',
          OwnerChangeFailure.sharingHistory,
          () => store.setMeta(
            'sharing_capture_origin_v1',
            '{"grant_id":"fixture"}',
          ),
        ),
        (
          'share_full_sync:v1:',
          OwnerChangeFailure.sharingHistory,
          () => store.setMeta('share_full_sync:v1:fixture', '{}'),
        ),
        (
          'upload_runs',
          OwnerChangeFailure.busy,
          () => insertObligation(
            'upload_runs',
            extra: const {'result': 'running'},
          ),
        ),
        (
          'rebuild_jobs',
          OwnerChangeFailure.busy,
          () => insertObligation(
            'rebuild_jobs',
            extra: const {'state': 'running'},
          ),
        ),
        (
          'another lease',
          OwnerChangeFailure.busy,
          () async {
            expect(
              await store.acquireLease(
                'fixture-lease',
                'fixture-holder',
                const Duration(minutes: 1),
              ),
              isTrue,
            );
          },
        ),
        (
          'community_connection_v1',
          OwnerChangeFailure.sharingHistory,
          () => seedSecureEvidence('community_connection_v1', {
            'connection_id': 'fixture',
          }),
        ),
        (
          'consent withdrawal history',
          OwnerChangeFailure.sharingHistory,
          () => seedSecureEvidence(
            'community_consent_history_v1:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
            {'local_revoke': true, 'transitions': []},
          ),
        ),
        (
          'session history',
          OwnerChangeFailure.sharingHistory,
          () => seedSecureEvidence(
            'community_consent_history_v1:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
            {
              'last_g1': {'member': _a, 'dataset': 'fixture'},
              'transitions': [],
            },
          ),
        ),
        (
          'session binding',
          OwnerChangeFailure.sharingHistory,
          () => seedSecureEvidence('community_v3_upload_session', {
            'connection_id': 'fixture',
          }),
        ),
        (
          'demo mode',
          OwnerChangeFailure.scopeChanged,
          () async {
            await LocalDbService.exportBackup(
              '${dir.path}/${LocalDbService.demoDbFileName}',
            );
            await LocalDbService.closeDb();
            final platform = FlutterSecureStoragePlatform.instance;
            final saved = await const FlutterSecureStorage().readAll();
            final prefs = await SharedPreferences.getInstance();
            addTearDown(() => FlutterSecureStoragePlatform.instance = platform);
            FlutterSecureStoragePlatform.instance = _OfficialSessionReadHook(
              saved,
              () async {
                // Publish the demo setting after storedSession checks it but
                // before admission checks it. Each reload starts the same race.
                await prefs.setBool(AppPrefsKeys.standaloneDemoMode, true);
                await preferences.setValue(
                  'Bool',
                  'flutter.${AppPrefsKeys.standaloneDemoMode}',
                  false,
                );
              },
            );
          },
        ),
        for (final activity in ['background writer', 'native writer'])
          (
            activity,
            OwnerChangeFailure.busy,
            () async {
              final release = Completer<void>();
              final Future<void> work = activity == 'background writer'
                  ? LocalDbService.runBackgroundWork(() => release.future)
                  : OwnershipBroker.engine.runIdentitySource(
                      () => release.future,
                    );
              addTearDown(() async {
                release.complete();
                await work;
              });
            },
          ),
      ];

  for (final (name, reason, install) in admissionCases) {
    test('owner admission denies $name', () async {
      final a = DirectKakaoOwner(
        backend: FakeDirectKakaoBackend(),
        nativeAppKey: 'fixture-key',
      );
      final confirmed =
          await a.verify(interaction: acceptTestOwner, current: () => true)
              as LocalOwnerVerified;
      expect(await a.accept(confirmed, current: () async => true), isTrue);
      final reference = (await a.acceptedCredential(_a))!.reference;
      final before = await _snapshot(await LocalDbService.db);
      await install();
      final communityBefore = await _snapshot(store.db);
      await expectLater(capture(), rejects(reason));
      // Even if the demo selector changed, read the same personal file.
      expect(await fileOwner(personalPath), _a);
      final db = await openAppDatabaseForTest(personalPath);
      try {
        expect(await _snapshot(db), before);
      } finally {
        await db.close();
      }
      expect(await _snapshot(store.db), communityBefore);
      expect((await a.acceptedCredential(_a))!.reference == reference, isTrue);
      expect(File('$personalPath.owner-change.json').existsSync(), isFalse);
      expect(bindingReads, 0);
    });
  }

  test(
    'backup recovers the committed marker before copying the data',
    () async {
      final reviewed = await review();
      LocalOwnerChange.afterCheckpoint = (point) async {
        if (point == OwnerChangeCheckpoint.sqlCommitted) {
          throw const FileSystemException('fixture cut');
        }
      };
      await expectLater(
        LocalOwnerChange.commit(reviewed),
        throwsA(isA<FileSystemException>()),
      );
      LocalOwnerChange.afterCheckpoint = null;
      final backup = '${dir.path}/recovered.db';
      await LocalDbService.exportBackup(backup);
      expect(await fileOwner(backup), _b);
      expect(await local.currentKakaoId(), _b);
      final db = await openAppDatabaseForTest(backup);
      try {
        expect(
          (await db.query('sync_meta')).any(
            (row) => (row['key'] as String).startsWith('local_owner_change_'),
          ),
          isFalse,
        );
      } finally {
        await db.close();
      }
    },
  );

  test(
    'duplicate confirmation, then screen exit, leave the original owner intact',
    () async {
      final errors = ownerErrors();
      final entered = Completer<void>(), release = Completer<void>();
      final reviewed = await review(
        recheck:
            ({required datasetKey, required expectedBindingRevision}) async {
              if (++bindingReads == 2) {
                entered.complete();
                await release.future;
              }
              return {'protocol': 1, 'state': 'confirmed'};
            },
      );
      final first = LocalOwnerChange.commit(reviewed);
      await entered.future;
      await expectLater(
        LocalOwnerChange.commit(reviewed),
        rejects(OwnerChangeFailure.busy),
      );
      active = false;
      final failed = expectLater(
        first,
        rejects(OwnerChangeFailure.scopeChanged),
      );
      release.complete();
      await failed;
      expect(errors, ['owner_change_screen_lost']);
      expect(bindingReads, 2);
      expect(await LocalDbService.dbOwner(), _a);
    },
  );
}

Future<Database> openAppDatabaseForTest(String path) => databaseFactory
    .openDatabase(path, options: OpenDatabaseOptions(readOnly: true));
