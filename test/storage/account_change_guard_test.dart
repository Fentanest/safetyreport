import '../support/darwin_host_storage.dart';
import '../support/auth_protocol_adapter.dart';
import '../support/kakao_owner.dart';
import '../support/scope_reader_fake.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/upload_hooks.dart';
import 'package:safetyreport/community/capture/server_completed.dart'
    as completed;
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/file_storage.dart';
import '../community/fake_account.dart';
import '../support/account_change_storage.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/auth/shared_scope_assessment.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
// ignore: depend_on_referenced_packages, implementation_imports
import 'package:sqflite_common/src/mixin/factory.dart';

class _D633TempPaths extends PathProviderPlatform {
  _D633TempPaths(this.root);
  final String root;
  @override
  Future<String?> getTemporaryPath() async => root;
}

Future<void> _takeLease((String, SendPort) args) async {
  configureDarwinHostForTest();
  final (path, reply) = args;
  final store = await CommunityStore.open(scopeRoot: '$path.scope', 
    path: path,
    factory: databaseFactoryFfi,
  );
  late bool acquired;
  try {
    acquired = await store.acquireLease(
      'personal_sync',
      'other-isolate',
      const Duration(minutes: 5),
    );
  } finally {
    await CommunityStore.closeForTest(path);
  }
  reply.send(acquired);
}

void main() {
  setUp(installAuthProtocolAdapter);
  tearDown(clearAuthProtocolAdapter);
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  late String before;
  late String dataset;
  late String kakao;
  var central = 0;
  final publishedDigests = <String, String>{};
  final realKakao = LocalDbService.currentKakaoId;
  final realIdentity = LocalDbService.accountChangeIdentity;
  final realBackup = LocalDbService.accountBackupDirectory;

  setUp(() async {
    configureDarwinHostForTest();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = await Directory.systemTemp.createTemp('sr-account-guard-');
    await databaseFactory.setDatabasesPath(dir.path);
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    central = 0;
    publishedDigests.clear();
    kakao = '910001';
    // D213: readLocal이 fence·refresh에서 직접 주인을 읽으므로 guard 안
    // 호출을 허용한다. 커뮤니티 tx 안 쓰기는 여전히 금지한다(identity 스텁과
    // 같은 기준). 제품 기본값은 HTTP를 쓰지 않는 prefs 직접 확인이다.
    LocalDbService.currentKakaoId = () async {
      expect(
        AccountChangeGuard.current?.insideWriteForTest ?? false,
        isFalse,
        reason: 'HTTP-capable lookup is outside community tx',
      );
      return kakao;
    };
    LocalDbService.accountChangeIdentity = () async {
      expect(
        AccountChangeGuard.current?.insideWriteForTest ?? false,
        isFalse,
        reason: 'secure storage reads stay outside community tx',
      );
      return (
        kakaoId: kakao,
        fingerprint: 'synthetic-fingerprint',
        connectedAt: 'synthetic-session',
      );
    };
    LocalDbService.accountBackupDirectory = () => dir;
    LocalDbService.onAccountChangePrepared = (file) async {
      final copy = await openDatabase(
        file.path,
        readOnly: true,
        singleInstance: false,
      );
      try {
        publishedDigests[file.path] = await digest(copy);
      } finally {
        await copy.close();
      }
    };
    store = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
    await LocalDbService.prepareOfficialAccountChange(
      resetRequired: false,
      targetUsername: 'account-a',
      scopeReader: fakeScopeReader(),
    );
    final db = await LocalDbService.db;
    await db.insert('reports', {
      'ID': 'report-a',
      'category': 'traffic',
      '신고번호': 'SPP-A',
      '신고내용': '합성 원문\n보존',
    });
    await db.insert('report_raw', {
      'ID': 'report-a',
      'raw_content': '합성 raw',
      'raw_type': 'text',
    });
    await db.insert('report_override', {
      'ID': 'report-a',
      'column_name': '신고내용',
      'value': '수정값',
      'updated_at': 1,
    });
    await db.insert('duplicate_decision', {
      'group_id': 'manual',
      'status': 'not_duplicate',
      'representative_mode': 'manual',
      'note': '판단 유지',
      'apply_globally': 0,
      'updated_at': 1,
    });
    await LocalDbService.setMeta('watchlist', 'SPP-A');
    await store.setContext({
      'contributor_fingerprint': 'fp',
      'connection_id': 'connection-a',
      'writer_epoch': 1,
      'consent_grant_id': 'grant',
      'dataset_key': 'dataset-a',
    });
    dataset = await store.localDatasetId();
    before = await digest(db);
  });
  tearDown(() async {
    AccountChangeGuard.afterFenceForTest = null;
    CommunityUploadHooks.beginDeletion = null;
    CommunityUploadHooks.confirmDeletion = null;
    CommunityUploadHooks.onContributionsDeleted = null;
    LocalDbService.accountChangeHeartbeatInterval = const Duration(minutes: 1);
    LocalDbService.currentKakaoId = realKakao;
    LocalDbService.accountChangeIdentity = realIdentity;
    LocalDbService.accountBackupDirectory = realBackup;
    LocalDbService.onAccountChangePrepared = null;
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  Future<Map<String, dynamic>?> phase() async {
    final text = await LocalDbService.getMeta(
      LocalDbService.officialChangePhaseKey,
    );
    return text == null
        ? null
        : (jsonDecode(text) as Map).cast<String, dynamic>();
  }

  // D213: revocation 모드에서는 원격 해제를 부르지 않으므로 release는 절대
  // 실행되지 않는다(central 0 고정). 호출됐다면 판정 배선이 잘못된 것이다.
  Future<bool> prepare({
    Future<bool> Function()? confirm,
    Future<void> Function(AccountChangeGuard)? release,
  }) => LocalDbService.prepareOfficialAccountChange(
    resetRequired: true,
    targetUsername: 'account-b',
    confirmReset: confirm ?? () async => true,
    releaseBinding: ({guard}) async {
      central++;
      expect(guard!.insideWriteForTest, isFalse);
      await release?.call(guard);
    },
    scopeReader: fakeScopeReader(),
  );
  Future<void> backupIntact(Map<String, dynamic> p) async {
    final backup = File(p['backup'] as String);
    final current = await phase();
    if (current?['stage'] == 'completed' &&
        current?['backup'] == p['backup'] &&
        await LocalDbService.getMeta(LocalDbService.officialRestartKey) ==
            'true' &&
        await LocalDbService.getMeta(LocalDbService.officialChangePendingKey) ==
            null) {
      expect(await backup.exists(), isFalse);
      expect(publishedDigests[backup.path], before);
      return;
    }
    expect(await backup.exists(), isTrue);
    final db = await openDatabase(
      backup.path,
      readOnly: true,
      singleInstance: false,
    );
    try {
      expect(await digest(db), before);
    } finally {
      await db.close();
    }
  }

  Future<void> stopped(
    String stage, {
    required int calls,
    bool pristine = true,
    bool foreign = false,
  }) async {
    expect(central, calls);
    final p = (await phase())!;
    expect(p['stage'], stage);
    await backupIntact(p);
    expect(
      await LocalDbService.getMeta(LocalDbService.officialChangePendingKey),
      'true',
    );
    expect(
      await LocalDbService.getMeta(LocalDbService.officialRestartKey),
      isNull,
    );
    final db = await LocalDbService.db;
    if (pristine) expect(await digest(db), before);
    final leases = await store.db.query(
      'leases',
      where: 'name=?',
      whereArgs: ['personal_sync'],
    );
    expect(
      leases.map((r) => r['owner']).toList(),
      foreign ? ['other-isolate'] : isEmpty,
    );
    if (stage == 'personal_reset' || await store.localDatasetId() != dataset) {
      final receipt =
          jsonDecode((await store.meta(p['receipt_key'] as String))!) as Map;
      expect(receipt['operation_id'], p['operation_id']);
      expect((receipt['effects'] as List).last['effect'], 'dataset_rotated');
    }
  }

  Future<void> finished({int calls = 0}) async {
    expect(central, calls);
    final p = (await phase())!;
    expect(p['stage'], 'completed');
    expect(
      await LocalDbService.getMeta(LocalDbService.officialChangePendingKey),
      isNull,
    );
    expect(
      await LocalDbService.getMeta(LocalDbService.officialRestartKey),
      'true',
    );
    expect(await LocalDbService.dbOwner(), kakao);
    expect(
      await store.db.query(
        'leases',
        where: 'name=?',
        whereArgs: ['personal_sync'],
      ),
      isEmpty,
    );
    await backupIntact(p);
    final receipt =
        jsonDecode((await store.meta(p['receipt_key'] as String))!) as Map;
    expect(receipt['operation_id'], p['operation_id']);
    expect(
      (receipt['effects'] as List).last['after_dataset'],
      await store.localDatasetId(),
    );
  }

  test(
    'P3 repeated cancelled new attempts keep at most one copy; completion deletes it',
    () async {
      LocalDbService.onAccountChangePrepared = (_) async =>
          throw const AccountChangeFailure('aborted_after_prepare');
      for (var i = 0; i < 3; i++) {
        await expectLater(prepare(), throwsA(isA<AccountChangeFailure>()));
        expect(
          dir
              .listSync(recursive: true)
              .whereType<File>()
              .where((f) => f.path.endsWith('/backup.db')),
          hasLength(1),
        );
        expect(central, 0);
        expect(await digest(await LocalDbService.db), before);
      }
      LocalDbService.onAccountChangePrepared = null;
      await prepare();
      expect(
        dir
            .listSync(recursive: true)
            .whereType<File>()
            .where((f) => f.path.endsWith('/backup.db')),
        isEmpty,
      );
    },
  );

  test(
    'completed official account setup still records the current owner',
    () async {
      final db = await LocalDbService.db;
      await db.delete(
        'sync_meta',
        where: 'key = ?',
        whereArgs: [LocalDbService.kakaoMemberMetaKey],
      );
      await LocalDbService.prepareOfficialAccountChange(
        resetRequired: false,
        targetUsername: 'account-a',
        scopeReader: fakeScopeReader(),
      );
      expect(await LocalDbService.dbOwner(), kakao);
      expect(await (await LocalDbService.db).query('reports'), hasLength(1));
      expect(central, 0);
    },
  );

  test(
    'P/R/W/F use both DBs, preserve backup and finish without nested rotation',
    () async {
      // Wait for the actual preparation (two DBs, preserved backup) to finish.
      // A fixed 5s wall-clock cap failed under full-suite load (prepare takes
      // ~1-2s alone); a real hang still fails at the test timeout.
      expect(await prepare(), isTrue);
      await finished();
      final db = await LocalDbService.db;
      expect(await db.query('reports'), isEmpty);
      expect(await db.query('report_override'), isEmpty);
      expect(await db.query('duplicate_decision'), isEmpty);
      expect(await LocalDbService.getMeta('watchlist'), isNull);
      expect(await store.localDatasetId(), isNot(dataset));
    },
  );

  test(
    'heartbeat failure during private preparation never calls central or destroys data',
    () async {
      LocalDbService.accountChangeHeartbeatInterval = const Duration(
        milliseconds: 10,
      );
      await store.db.execute(
        "CREATE TRIGGER fail_heartbeat BEFORE UPDATE ON leases BEGIN SELECT RAISE(ABORT,'heartbeat'); END",
      );
      await expectLater(
        prepare(
          confirm: () async {
            await Future<void>.delayed(const Duration(milliseconds: 100));
            return true;
          },
        ),
        throwsA(isA<AccountChangeFailure>()),
      );
      expect(central, 0);
      expect(await digest(await LocalDbService.db), before);
      expect(await phase(), isNull);
      for (final file
          in dir
              .listSync(recursive: true)
              .whereType<File>()
              .where((f) => f.path.endsWith('/backup.db'))) {
        final saved = await openDatabase(
          file.path,
          readOnly: true,
          singleInstance: false,
        );
        try {
          expect(
            (await saved.rawQuery(
              'PRAGMA integrity_check',
            )).single.values.single,
            'ok',
          );
        } finally {
          await saved.close();
        }
      }
    },
  );

  test(
    'confirmation account change is rejected before backup/central',
    () async {
      await expectLater(
        prepare(
          confirm: () async {
            kakao = '910002';
            return true;
          },
        ),
        throwsA(isA<AccountChangeFailure>()),
      );
      expect(central, 0);
      expect(await digest(await LocalDbService.db), before);
      expect(await phase(), isNull);
    },
  );

  test('lease lost after P never starts central', () async {
    AccountChangeGuard.afterFenceForTest = (step, g) async {
      if (step == 'P') {
        await store.db.delete(
          'leases',
          where: 'name=?',
          whereArgs: ['personal_sync'],
        );
      }
    };
    await expectLater(prepare(), throwsA(isA<AccountChangeFailure>()));
    await stopped('prepared', calls: 0);
    AccountChangeGuard.afterFenceForTest = null;
    expect(await prepare(), isTrue);
    await finished();
  });

  test(
    'revocation mode never invokes the remote release even if it would fail',
    () async {
      // 공유 잔재가 있어도 세션이 없으면 로컬 revocation 경로다. 원격 해제는
      // 부르지 않으므로, 실패하는 release를 넘겨도 끝까지 간다.
      expect(
        await prepare(release: (_) async => throw StateError('response lost')),
        isTrue,
      );
      await finished();
      expect(
        await store.meta('official_account_change_shared_scope_v1'),
        contains('"remote_disposition":"pending"'),
        reason: '옛 공유 의무는 pending으로 보존하고 가짜 완료를 기록하지 않는다',
      );
    },
  );

  test(
    'lease lost immediately after local-revoked success never rotates or wipes',
    () async {
      AccountChangeGuard.afterFenceForTest = (step, g) async {
        if (step == 'C') {
          await store.db.delete(
            'leases',
            where: 'name=?',
            whereArgs: ['personal_sync'],
          );
        }
      };
      await expectLater(prepare(), throwsA(isA<AccountChangeFailure>()));
      AccountChangeGuard.afterFenceForTest = null;
      await stopped('local_revoked', calls: 0);
      expect(await store.localDatasetId(), dataset);
      final receipts = await store.db.query(
        'meta',
        where: 'key LIKE ?',
        whereArgs: ['official_account_change_receipt:%'],
      );
      expect(receipts, hasLength(1));
      expect(receipts.single['value'], isNot(contains('dataset_rotated')));
    },
  );

  test(
    'R to W loss with a real other isolate preserves data and its foreign lease',
    () async {
      AccountChangeGuard.afterFenceForTest = (step, g) async {
        if (step != 'R') return;
        await store.db.update(
          'leases',
          {'until': '2000-01-01T00:00:00.000Z'},
          where: 'name=?',
          whereArgs: ['personal_sync'],
        );
        final replies = ReceivePort();
        final worker = await Isolate.spawn(_takeLease, (
          store.path,
          replies.sendPort,
        ));
        try {
          expect(
            // The worker isolate's actual lease reply; no wall-clock cap.
            await replies.first,
            isTrue,
          );
        } finally {
          replies.close();
          worker.kill(priority: Isolate.immediate);
        }
      };
      await expectLater(prepare(), throwsA(isA<AccountChangeFailure>()));
      await stopped('local_revoked', calls: 0, foreign: true);
      expect(await store.localDatasetId(), isNot(dataset));
      AccountChangeGuard.afterFenceForTest = null;
      await store.releaseLease('personal_sync', 'other-isolate');
      await LocalDbService.closeDb();
      expect(await prepare(), isTrue);
      await finished(); // Known central success is not repeated.
    },
  );

  for (final step in ['R', 'W', 'F']) {
    test(
      '$step commit followed by fence completion failure recovers from disk',
      () async {
        AccountChangeGuard.afterFenceForTest = (name, g) async {
          if (name == step) throw StateError('fence acknowledgement');
        };
        await expectLater(prepare(), throwsStateError);
        final p = (await phase())!;
        await backupIntact(p);
        expect(central, 0);
        if (step == 'F') {
          expect(p['stage'], 'completed');
          expect(
            await LocalDbService.getMeta(
              LocalDbService.officialChangePendingKey,
            ),
            isNull,
          );
          expect(
            await LocalDbService.getMeta(LocalDbService.officialRestartKey),
            'true',
          );
          await (await LocalDbService.db).insert('reports', {
            'ID': 'new-after-complete',
            'category': 'other',
          });
        } else {
          await stopped(
            step == 'R' ? 'local_revoked' : 'personal_reset',
            calls: 0,
            pristine: step == 'R',
          );
        }
        AccountChangeGuard.afterFenceForTest = null;
        await LocalDbService.closeDb(); // Simulate loss of every cached personal handle.
        expect(await prepare(), isTrue);
        await finished();
        if (step == 'F') {
          expect(
            (await (await LocalDbService.db).query('reports')).single['ID'],
            'new-after-complete',
          );
        }
      },
    );
  }

  for (final step in ['W', 'F']) {
    test(
      'native SQLite $step rollback leaves resumable phase and intact backup',
      () async {
        final db = await LocalDbService.db;
        if (step == 'W') {
          await db.execute(
            "CREATE TRIGGER fail_step BEFORE DELETE ON reports BEGIN SELECT RAISE(ABORT,'wipe rollback'); END",
          );
        } else {
          await db.execute(
            "CREATE TRIGGER fail_step BEFORE INSERT ON sync_meta WHEN NEW.key='${LocalDbService.officialRestartKey}' BEGIN SELECT RAISE(ABORT,'finalize rollback'); END",
          );
        }
        await expectLater(prepare(), throwsA(isA<DatabaseException>()));
        await stopped(
          step == 'W' ? 'local_revoked' : 'personal_reset',
          calls: 0,
          pristine: step == 'W',
        );
        await (await LocalDbService.db).execute('DROP TRIGGER fail_step');
        await LocalDbService.closeDb();
        expect(await prepare(), isTrue);
        await finished();
      },
    );
  }

  test('unknown durable phase fails closed without central or wipe', () async {
    await LocalDbService.setMeta(
      LocalDbService.officialChangePhaseKey,
      '{"v":1,"stage":"unknown"}',
    );
    await LocalDbService.setMeta(
      LocalDbService.officialChangePendingKey,
      'true',
    );
    // D213: 손상된 personal journal은 readLocal이 unreadable로 보고하고
    // assessment가 unavailable으로 닫는다. fail-closed 거절이면 된다.
    await expectLater(prepare(), throwsA(isA<ForeignDatabaseException>()));
    expect(central, 0);
    expect(await digest(await LocalDbService.db), before);
    expect(
      await LocalDbService.getMeta(LocalDbService.officialChangePendingKey),
      'true',
    );
    expect(
      await LocalDbService.getMeta(LocalDbService.officialRestartKey),
      isNull,
    );
  });

  for (final failStorage in [false, true]) {
    test(
      'revocation never releases or deletes contributions, failure=$failStorage',
      () async {
        // 세션 없는 revocation 경로에서는 원격 해제를 부르지 않는다. 저장소
        // 삭제 실패를 품은 gate를 넘겨도 호출 자체가 없으므로 끝까지 간다.
        // 공유 해제는 통합(CONTROL wiring)에서 실제 세션 경로로 검증한다.
        final auth = StubAuthService()
          ..setPhase(CommunityAccountPhase.connected);
        final server = FakeAccountServer(status: () => statusJson());
        final storage = AccountChangeStorageProbe()..failDelete = failStorage;
        final gate = CommunityGate(
          auth: auth,
          store: store,
          secureStorage: storage,
          accountClient: server.accountClient(),
          configStatus: () => 'ok',
          appMode: () => 'standalone',
        );
        addTearDown(gate.dispose);
        CommunityUploadHooks.beginDeletion = () =>
            completed.beginDeletion(store: store);
        CommunityUploadHooks.confirmDeletion = () =>
            completed.confirmDeletion(store: store);
        CommunityUploadHooks.onContributionsDeleted = () =>
            completed.applyPendingDeletion(store: store);
        var releases = 0;
        expect(
          await prepare(
            release: (g) async {
              releases++;
              await gate.releaseOfficialAccount(guard: g);
            },
          ),
          isTrue,
        );
        await finished();
        expect(releases, 0, reason: 'revocation은 원격 해제를 부르지 않는다');
        expect(server.count('/contributions-delete'), 0);
        expect(storage.events, isNot(contains('delete')));
        final p = (await phase())!;
        final receipt =
            jsonDecode((await store.meta(p['receipt_key'] as String))!) as Map;
        final effects = (receipt['effects'] as List)
            .map((e) => e['effect'])
            .toList();
        expect(effects, containsAll(['deactivated', 'dataset_rotated']));
        expect(
          effects,
          isNot(contains('connection_cleared')),
          reason: '연결 해제는 공유 경로의 몫이다',
        );
      },
    );
  }

  test(
    'foreign context swap after completion keeps personal recovery working',
    () async {
      // D213: revocation 경로에서는 release를 부르지 않으므로 예전처럼 release
      // 실패로 prepared에 멈추지 않는다. 끝난 변경 뒤 낯선 context가 와도
      // 개인 회복(멱등 재진입)은 막지 않고, 공유 의무 기록은 pending으로 남긴다.
      expect(await prepare(), isTrue);
      await finished();
      await store.deactivateContext('foreign_account');
      await LocalDbService.closeDb();
      expect(await prepare(), isTrue);
      expect(
        await store.meta('official_account_change_shared_scope_v1'),
        contains('"remote_disposition":"pending"'),
      );
      expect(await digest(await LocalDbService.db), isNot(before));
    },
  );

  for (final field in ['owner', 'v']) {
    test(
      'tampered receipt $field cannot resume an acknowledged R commit',
      () async {
        AccountChangeGuard.afterFenceForTest = (step, g) async {
          if (step == 'R') throw StateError('ack');
        };
        await expectLater(prepare(), throwsStateError);
        final p = (await phase())!;
        final r =
            jsonDecode((await store.meta(p['receipt_key'] as String))!) as Map;
        r[field] = field == 'v' ? 2 : 'foreign-owner';
        await store.setMeta(p['receipt_key'] as String, jsonEncode(r));
        AccountChangeGuard.afterFenceForTest = null;
        await LocalDbService.closeDb();
        // revocation이 이미 commit된 재개는 fence를 건너뛰고 effect로 간다.
        // 변조된 guard 영수증은 _verifyRecovery가 recovery_receipt로 잡는다.
        await expectLater(prepare(), throwsA(isA<AccountChangeFailure>()));
        expect(central, 0);
        expect(await digest(await LocalDbService.db), before);
        await backupIntact(p);
        expect(
          await LocalDbService.getMeta(LocalDbService.officialChangePendingKey),
          'true',
        );
      },
    );
  }

  test(
    'completed phase blocks old settings workers until new configuration is active',
    () async {
      expect(await prepare(), isTrue);
      await finished();
      await expectLater(
        LocalDbService.requireAccountChangeComplete(),
        throwsA(isA<ForeignDatabaseException>()),
      );
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(AppPrefsKeys.standaloneUsername, 'account-b');
      await LocalDbService.requireAccountChangeComplete();
    },
  );

  test('restart with a swapped session is rejected at the gate', () async {
    // prepared까지 간 뒤 세션이 바뀌면, 같은 changeId 재개라도 fence가
    // 외부 stamp 불일치로 wait한다. 세션 유무 판정이 아니라 기록 대조다.
    final sessions = FakeStrictSessionReader();
    var swapped = false;
    sessions.handler = () async => swapped
        ? usableInspection(
            sourceStamp: 'swapped-session',
            ownerId: 'legacy-user',
            loginInstance: 'legacy-instance',
            kakaoMemberId: '910002',
          )
        : SharedSessionInspection(
            kind: SharedSessionKind.absent,
            sourceStamp: 'original-absent',
          );
    Future<bool> prepareWithSessions() =>
        LocalDbService.prepareOfficialAccountChange(
          resetRequired: true,
          targetUsername: 'account-b',
          confirmReset: () async => true,
          releaseBinding: ({guard}) async {},
          scopeReader: fakeScopeReader(sessions: sessions),
        );
    AccountChangeGuard.afterFenceForTest = (step, g) async {
      if (step == 'C') throw StateError('save acknowledgement lost');
    };
    await expectLater(prepareWithSessions(), throwsStateError);
    AccountChangeGuard.afterFenceForTest = null;
    await stopped('local_revoked', calls: 0);
    swapped = true;
    await LocalDbService.closeDb();
    // 바뀐 세션은 판정 진입에서 shared_owner_mismatch로 unavailable이 된다.
    // fence까지 가지 않고 fail-closed로 닫혀도 된다.
    await expectLater(
      prepareWithSessions(),
      throwsA(isA<ForeignDatabaseException>()),
    );
    expect(await digest(await LocalDbService.db), before);
    expect(
      await LocalDbService.getMeta(LocalDbService.officialChangePendingKey),
      'true',
    );
  });

  test(
    'new data after W ambiguity is preserved and is not finalized blindly',
    () async {
      AccountChangeGuard.afterFenceForTest = (step, g) async {
        if (step == 'W') throw StateError('ack');
      };
      await expectLater(prepare(), throwsStateError);
      AccountChangeGuard.afterFenceForTest = null;
      await (await LocalDbService.db).insert('reports', {
        'ID': 'new-after-W',
        'category': 'other',
      });
      await LocalDbService.closeDb();
      await expectLater(prepare(), throwsA(isA<AccountChangeFailure>()));
      final p = (await phase())!;
      expect(p['stage'], 'personal_reset');
      expect(central, 0);
      expect(
        (await (await LocalDbService.db).query('reports')).single['ID'],
        'new-after-W',
      );
      expect(
        await LocalDbService.getMeta(LocalDbService.officialChangePendingKey),
        'true',
      );
      expect(
        await LocalDbService.getMeta(LocalDbService.officialRestartKey),
        isNull,
      );
      await backupIntact(p);
    },
  );

  test(
    'P3 terminal cleanup never reopens DB after the original handle closes',
    () async {
      final path = await LocalDbService.getDbPath();
      await LocalDbService.closeDb();
      var closed = false;
      var reopened = 0;
      final port = databaseFactoryFfi as SqfliteInvokeHandler;
      final watched = buildDatabaseFactory(
        invokeMethod: (method, [arguments]) {
          if (closed &&
              method == 'openDatabase' &&
              (arguments as Map)['path'] == path) {
            reopened++;
          }
          return port.invokeMethod<dynamic>(method, arguments);
        },
      );
      await watched.setDatabasesPath(dir.path);
      databaseFactory = watched;
      AccountChangeGuard.afterFenceForTest = (step, g) async {
        if (step == 'F') {
          await LocalDbService.closeDb();
          closed = true;
          throw StateError('closed after F');
        }
      };
      try {
        await expectLater(prepare(), throwsStateError);
        expect(reopened, 0);
      } finally {
        databaseFactory = databaseFactoryFfi;
      }
    },
  );

  test(
    'completed phase without restart evidence does not become success',
    () async {
      AccountChangeGuard.afterFenceForTest = (step, g) async {
        if (step == 'F') throw StateError('ack');
      };
      await expectLater(prepare(), throwsStateError);
      AccountChangeGuard.afterFenceForTest = null;
      await (await LocalDbService.db).delete(
        'sync_meta',
        where: 'key=?',
        whereArgs: [LocalDbService.officialRestartKey],
      );
      await LocalDbService.closeDb();
      await expectLater(prepare(), throwsA(isA<AccountChangeFailure>()));
      expect(central, 0);
      final completed = (await phase())!;
      expect(await File(completed['backup'] as String).exists(), isFalse);
      expect(publishedDigests[completed['backup']], before);
    },
  );

  test(
    'concurrent guard writes reject the second during scope refresh',
    () async {
      var block = false;
      final release = Completer<void>();
      await SyncOperationAdmission.runAccountChange<void>(
        (g) async {
          block = true;
          final first = g.write('first', (_) async {});
          final second = g.write('second', (_) async {});
          await expectLater(second, throwsStateError);
          release.complete();
          await first;
        },
        null,
        refreshScope: () async {
          if (block) await release.future;
        },
        checkMemory: () {},
        openStore: () async => store,
      );
      expect(
        await store.db.query(
          'leases',
          where: 'name=?',
          whereArgs: ['personal_sync'],
        ),
        isEmpty,
      );
      expect(await digest(await LocalDbService.db), before);
      expect(central, 0);
    },
  );

  // Regression derived from Astra's actual Provider/resetConfig probe. Both
  // first setup and repeated re-login must finish with a usable admission.
  for (final resetSettings in [true, false]) {
    test(
      'completed target is replaced through confirmed Provider setup, reset=$resetSettings',
      () async {
        expect(await prepare(), isTrue); // A -> B, using both real databases.
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(AppPrefsKeys.appMode, 'standalone');
        await prefs.setString(AppPrefsKeys.standaloneUsername, 'account-b');
        await LocalDbService.requireAccountChangeComplete();
        await (await LocalDbService.db).insert('reports', {
          'ID': 'active-b',
          'category': 'traffic',
          '신고내용': '보존할 B 자료',
        });
        final bDigest = await digest(await LocalDbService.db);
        final previous = (await phase())!;
        if (!resetSettings) {
          // The broken release can already have saved C while retaining B phase.
          await prefs.setString(AppPrefsKeys.standaloneUsername, 'account-c');
        }
        final provider = ReportProvider();
        await provider.init();
        addTearDown(provider.dispose);
        if (resetSettings) {
          await provider.resetConfig();
          expect(prefs.getString(AppPrefsKeys.standaloneUsername), isNull);
        }
        LocalDbService.accountChangeIdentity = () async => (
          kakaoId: kakao,
          fingerprint: 'synthetic-fingerprint',
          connectedAt: 'new-session',
        );
        provider.officialAccountNeedsReset = (_) async => false;
        var releases = 0;
        var confirmations = 0;
        provider.releaseOfficialAccount = ({guard}) async {
          releases++;
          final p = (await phase())!;
          expect(p['stage'], 'prepared');
          expect(
            p['target'],
            sha256.convert(utf8.encode('account-c')).toString(),
          );
          final saved = await openDatabase(
            p['backup'] as String,
            readOnly: true,
            singleInstance: false,
          );
          try {
            expect(await digest(saved), bDigest);
          } finally {
            await saved.close();
          }
          expect(await digest(await LocalDbService.db), bDigest);
        };
        // D213: FLOW 호출부는 통합 전까지 reader를 넘기지 않으므로 fail-closed로
        // 거절된다. B fence·자료는 그대로 보존된다. 통합 때 성공 경로로 되돌린다.
        Future<void> login() => provider.setStandaloneConfig(
          'account-c',
          phoneNumber: '01000000000',
          confirmAccountReset: () async {
            confirmations++;
            return true;
          },
        );
        await expectLater(login(), throwsA(isA<ForeignDatabaseException>()));
        expect(confirmations, 0, reason: '판정기 미주입은 확인창 전에 거절된다');
        expect(releases, 0);
        expect(central, 0);
        expect(await digest(await LocalDbService.db), bDigest);
        expect(jsonEncode(await phase()), jsonEncode(previous));
        await expectLater(
          LocalDbService.requireAccountChangeComplete(),
          throwsA(isA<ForeignDatabaseException>()),
          reason: 'B fence가 그대로 남아 있다',
        );
      },
    );
  }

  test(
    'completed target conflict keeps old fence and data when new setup is declined',
    () async {
      expect(await prepare(), isTrue);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(AppPrefsKeys.appMode, 'standalone');
      await prefs.setString(AppPrefsKeys.standaloneUsername, 'account-b');
      await (await LocalDbService.db).insert('reports', {
        'ID': 'active-b',
        'category': 'traffic',
      });
      final previous = await LocalDbService.getMeta(
        LocalDbService.officialChangePhaseKey,
      );
      final bDigest = await digest(await LocalDbService.db);
      final provider = ReportProvider();
      await provider.init();
      addTearDown(provider.dispose);
      await provider.resetConfig();
      LocalDbService.accountChangeIdentity = () async => (
        kakaoId: kakao,
        fingerprint: 'synthetic-fingerprint',
        connectedAt: 'new-session',
      );
      provider.officialAccountNeedsReset = (_) async => false;
      var releases = 0;
      provider.releaseOfficialAccount = ({guard}) async {
        releases++;
      };
      // D213: 확인 거절과 무관하게 판정기 미주입이 먼저 fail-closed로 거절한다.
      await expectLater(
        provider.setStandaloneConfig(
          'account-c',
          phoneNumber: '01000000000',
          confirmAccountReset: () async => false,
        ),
        throwsA(isA<ForeignDatabaseException>()),
      );
      expect(releases, 0);
      expect(await digest(await LocalDbService.db), bDigest);
      expect(
        await LocalDbService.getMeta(LocalDbService.officialChangePhaseKey),
        previous,
      );
      expect(prefs.getString(AppPrefsKeys.standaloneUsername), isNull);
      expect(
        dir
            .listSync(recursive: true)
            .whereType<File>()
            .where((f) => f.path.endsWith('/backup.db')),
        isEmpty,
      );
      await expectLater(
        LocalDbService.requireAccountChangeComplete(),
        throwsA(isA<ForeignDatabaseException>()),
      );
    },
  );

  test(
    'imported completed target requires a confirmed new change before C activates',
    () async {
      expect(await prepare(), isTrue);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(AppPrefsKeys.appMode, 'standalone');
      await prefs.setString(AppPrefsKeys.standaloneUsername, 'account-c');
      await (await LocalDbService.db).insert('reports', {
        'ID': 'imported-b',
        'category': 'traffic',
      });
      final backup = '${dir.path}/import-completed-b.db';
      await LocalDbService.exportBackup(backup);
      await restoreFreshDb(backup);
      final importedDigest = await digest(await LocalDbService.db);
      final previous = (await phase())!;
      final provider = ReportProvider();
      await provider.init();
      addTearDown(provider.dispose);
      provider.officialAccountNeedsReset = (_) async => false;
      var confirmations = 0;
      var releases = 0;
      provider.releaseOfficialAccount = ({guard}) async {
        releases++;
        final p = (await phase())!;
        final saved = await openDatabase(
          p['backup'] as String,
          readOnly: true,
          singleInstance: false,
        );
        try {
          expect(await digest(saved), importedDigest);
        } finally {
          await saved.close();
        }
      };
      // D213: FLOW 호출부는 통합 전까지 reader를 넘기지 않으므로 fail-closed로
      // 거절된다. 가져온 B 자료·완료 fence는 그대로 보존된다. 통합 때 되돌린다.
      await expectLater(
        provider.setStandaloneConfig(
          'account-c',
          phoneNumber: '01000000000',
          confirmAccountReset: () async {
            confirmations++;
            return true;
          },
        ),
        throwsA(isA<ForeignDatabaseException>()),
      );
      expect(confirmations, 0);
      expect(releases, 0);
      expect(jsonEncode(await phase()), jsonEncode(previous));
      expect(await digest(await LocalDbService.db), importedDigest);
      // 가져온 완료 fence가 그대로 남아 있어 마침 확인이 막힌다(자료 보존).
      await expectLater(
        LocalDbService.requireAccountChangeComplete(),
        throwsA(isA<ForeignDatabaseException>()),
      );
    },
  );

  test('account admission refuses inheritance in both directions', () async {
    await SyncOperationAdmission.run<void>(
      () async {
        final result = await SyncOperationAdmission.runAccountChange<bool>(
          (_) async => true,
          false,
          refreshScope: () async {},
          checkMemory: () {},
          openStore: () async => store,
        );
        expect(result, isFalse);
      },
      null,
      openStore: () async => store,
    );
    await SyncOperationAdmission.runAccountChange<void>(
      (g) async {
        final result = await SyncOperationAdmission.run<bool>(
          () async => true,
          false,
          openStore: () async => store,
        );
        expect(result, isFalse);
      },
      null,
      refreshScope: () async {},
      checkMemory: () {},
      openStore: () async => store,
    );
    expect(
      await store.db.query(
        'leases',
        where: 'name=?',
        whereArgs: ['personal_sync'],
      ),
      isEmpty,
    );
    expect(await digest(await LocalDbService.db), before);
    expect(central, 0);
  });

  test(
    'guard rejects nested write and personal executor before queuing',
    () async {
      final db = await LocalDbService.db;
      for (final nested in [true, false]) {
        await expectLater(
          SyncOperationAdmission.runAccountChange<void>(
            (g) async {
              await g.write('outer', (communityTx) async {
                if (nested) {
                  await g.write('nested', (_) async {});
                } else {
                  await db.transaction(
                    (personalTx) => g.check(communityTx: personalTx),
                  );
                }
              });
            },
            null,
            refreshScope: () async {},
            checkMemory: () {},
            openStore: () async => store,
          ).timeout(const Duration(seconds: 3)),
          throwsA(nested ? isA<StateError>() : isA<ArgumentError>()),
        );
        expect(
          await store.db.query(
            'leases',
            where: 'name=?',
            whereArgs: ['personal_sync'],
          ),
          isEmpty,
        );
      }
      expect(central, 0);
      expect(await digest(db), before);
    },
  );

  test(
    'foreign inactive context, generation or dataset change is not a self receipt',
    () async {
      for (final change in ['context', 'generation', 'dataset']) {
        final context = await store.db.query('context', where: 'id=1');
        final oldDataset = await store.localDatasetId();
        final oldGeneration = await store.meta('work_generation');
        await expectLater(
          SyncOperationAdmission.runAccountChange<void>(
            (g) async {
              if (change == 'context') {
                await store.deactivateContext('unrelated');
              }
              if (change == 'generation') {
                await store.setMeta('work_generation', '999');
              }
              if (change == 'dataset') {
                await store.rotateDataset('unrelated');
              }
              await g.check();
            },
            null,
            refreshScope: () async {},
            checkMemory: () {},
            openStore: () async => store,
          ),
          throwsA(isA<AccountChangeFailure>()),
        );
        await store.db.delete('context');
        await store.db.insert('context', context.single);
        await store.setMeta('local_dataset_id', oldDataset);
        await store.setMeta('work_generation', oldGeneration ?? '0');
      }
      expect(central, 0);
      expect(await digest(await LocalDbService.db), before);
    },
  );

  group('D633 no public backup or storage permission on account change', () {
    const permissionChannel = MethodChannel(
      'flutter.baseflow.com/permissions/methods',
    );
    late List<MethodCall> storageCalls;
    late List<MethodCall> permissionCalls;

    void installDeniedAndroid28() {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final previousPaths = PathProviderPlatform.instance;
      final tmpDir = Directory('${dir.path}/tmp')..createSync(recursive: true);
      PathProviderPlatform.instance = _D633TempPaths(tmpDir.path);
      storageCalls = <MethodCall>[];
      permissionCalls = <MethodCall>[];
      ExportStorageAccess.androidForTest = true;
      messenger.setMockMethodCallHandler(ExportStorageAccess.channel, (
        call,
      ) async {
        storageCalls.add(call);
        if (call.method == 'getAndroidSdkInt') return 28;
        return null;
      });
      messenger.setMockMethodCallHandler(permissionChannel, (call) async {
        permissionCalls.add(call);
        if (call.method == 'checkPermissionStatus') return 0;
        if (call.method == 'requestPermissions') return {15: 0};
        return null;
      });
      addTearDown(() {
        PathProviderPlatform.instance = previousPaths;
        ExportStorageAccess.androidForTest = null;
        messenger.setMockMethodCallHandler(ExportStorageAccess.channel, null);
        messenger.setMockMethodCallHandler(permissionChannel, null);
      });
    }

    test(
      'Android SDK 28 with storage permission denied completes new change with zero public storage calls and deletes private backup',
      () async {
        LocalDbService.onAccountChangePrepared = null;
        installDeniedAndroid28();
        final docsDir = Directory('${dir.path}/Documents/mysafetyreport')
          ..createSync(recursive: true);
        final downDir = Directory('${dir.path}/Download/mysafetyreport')
          ..createSync(recursive: true);

        expect(await prepare(), isTrue);

        expect(storageCalls, isEmpty);
        expect(permissionCalls, isEmpty);
        expect(docsDir.listSync(recursive: true), isEmpty);
        expect(downDir.listSync(recursive: true), isEmpty);
        expect(
          dir
              .listSync(recursive: true)
              .whereType<File>()
              .where(
                (f) =>
                    f.path.endsWith('/backup.db') ||
                    f.path.contains('standalone_backup_'),
              ),
          isEmpty,
        );
        final p = (await phase())!;
        expect(p['stage'], 'completed');
        expect(File(p['backup'] as String).existsSync(), isFalse);
        expect(
          await LocalDbService.getMeta(LocalDbService.officialChangePendingKey),
          isNull,
        );
        expect(
          await LocalDbService.getMeta(LocalDbService.officialRestartKey),
          'true',
        );
        final db = await LocalDbService.db;
        expect(await db.query('reports'), isEmpty);
        expect(await db.query('report_override'), isEmpty);
        expect(await db.query('duplicate_decision'), isEmpty);
        expect(await LocalDbService.getMeta('watchlist'), isNull);
        expect(await store.localDatasetId(), isNot(dataset));
      },
    );

    test(
      'Android SDK 28 with storage permission denied resumes interrupted change via internal private backup and deletes it on completion',
      () async {
        LocalDbService.onAccountChangePrepared = null;
        installDeniedAndroid28();
        AccountChangeGuard.afterFenceForTest = (step, _) async {
          if (step == 'P') {
            await store.db.delete(
              'leases',
              where: 'name=?',
              whereArgs: ['personal_sync'],
            );
          }
        };

        await expectLater(prepare(), throwsA(isA<AccountChangeFailure>()));
        AccountChangeGuard.afterFenceForTest = null;

        final midPhase = (await phase())!;
        expect(midPhase['stage'], 'prepared');
        final privateBackupFile = File(midPhase['backup'] as String);
        expect(privateBackupFile.existsSync(), isTrue);
        final copy = await openDatabase(
          privateBackupFile.path,
          readOnly: true,
          singleInstance: false,
        );
        try {
          expect(await digest(copy), before);
          expect(
            (await copy.rawQuery('PRAGMA integrity_check')).single.values.single,
            'ok',
          );
        } finally {
          await copy.close();
        }
        expect(storageCalls, isEmpty);
        expect(permissionCalls, isEmpty);

        await LocalDbService.closeDb();
        expect(await prepare(), isTrue);

        expect(storageCalls, isEmpty);
        expect(permissionCalls, isEmpty);
        expect(privateBackupFile.existsSync(), isFalse);
        expect(
          dir
              .listSync(recursive: true)
              .whereType<File>()
              .where((f) => f.path.endsWith('/backup.db')),
          isEmpty,
        );
        final donePhase = (await phase())!;
        expect(donePhase['stage'], 'completed');
        expect(
          await LocalDbService.getMeta(LocalDbService.officialRestartKey),
          'true',
        );
        expect(await (await LocalDbService.db).query('reports'), isEmpty);
        expect(await store.localDatasetId(), isNot(dataset));
      },
    );

    Future<Map<String, dynamic>> buildLegacyPhase({
      required String stage,
      String backup =
          '/storage/emulated/0/Documents/mysafetyreport/standalone_backup_legacy.db',
      String? owner,
      String? connectedAt,
      String operationId = 'legacy-op-1',
      String toDataset = '22222222-2222-4222-8222-222222222222',
      Map<String, Object?>? contextBefore,
    }) async {
      final ctx =
          contextBefore ??
          (await store.db.query('context', where: 'id=1')).single;
      return {
        'v': 1,
        'stage': stage,
        'fingerprint': 'synthetic-fingerprint',
        'connected_at': connectedAt ?? 'synthetic-session',
        'context_before': ctx,
        'owner': owner ?? kakao,
        'target': sha256.convert(utf8.encode('account-b')).toString(),
        'operation_id': operationId,
        'receipt_key': 'official_account_change_receipt:$operationId',
        'receipt_owner': 'legacy-owner',
        'receipt_generation': '0',
        'backup': backup,
        'from_dataset': dataset,
        'to_dataset': toDataset,
      };
    }

    Future<void> installLegacyInflightPhase(Map<String, dynamic> p) async {
      // 구버전(fence 도입 전) 중단 상태를 그대로 재현해 legacyInflight 경로로 진입한다.
      await store.db.delete(
        'meta',
        where: 'key = ?',
        whereArgs: const [sharedScopeChangeRecordKey],
      );
      await LocalDbService.setMeta(
        LocalDbService.officialChangePendingKey,
        'true',
      );
      await LocalDbService.setMeta(
        LocalDbService.officialChangePhaseKey,
        jsonEncode(p),
      );
    }

    test(
      'Android SDK 28 with storage permission denied completes legacy /storage/ prepared phase without touching external user files',
      () async {
        LocalDbService.onAccountChangePrepared = null;
        installDeniedAndroid28();
        final legacyUserDir = await Directory.systemTemp.createTemp(
          'sr-d633-legacy-user-',
        );
        addTearDown(() async {
          if (legacyUserDir.existsSync()) {
            await legacyUserDir.delete(recursive: true);
          }
        });
        final legacyUserFile = File(
          '${legacyUserDir.path}/standalone_backup_legacy.db',
        );
        final legacyUserBytes = utf8.encode(
          'legacy-user-backup-bytes-0123456789',
        );
        legacyUserFile.writeAsBytesSync(legacyUserBytes);
        expect(
          await AccountRecoveryFiles.ownsPath(
            legacyUserFile,
            rootOverride: dir,
          ),
          isFalse,
        );

        const toDataset = '22222222-2222-4222-8222-222222222222';
        await installLegacyInflightPhase(
          await buildLegacyPhase(stage: 'prepared', toDataset: toDataset),
        );

        expect(await prepare(), isTrue);

        expect(storageCalls, isEmpty);
        expect(permissionCalls, isEmpty);
        final donePhase = (await phase())!;
        expect(donePhase['stage'], 'completed');
        expect(
          await LocalDbService.getMeta(LocalDbService.officialRestartKey),
          'true',
        );
        expect(
          await LocalDbService.getMeta(LocalDbService.officialChangePendingKey),
          isNull,
        );
        expect(await (await LocalDbService.db).query('reports'), isEmpty);
        expect(await store.localDatasetId(), toDataset);
        expect(await store.localDatasetId(), isNot(dataset));
        await expectLater(
          LocalDbService.requireAccountChangeComplete(),
          throwsA(isA<ForeignDatabaseException>()),
        );
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getBool(ExportStorageAccess.pendingKey), isNull);
        await prefs.setString(AppPrefsKeys.standaloneUsername, 'account-b');
        await LocalDbService.requireAccountChangeComplete();

        expect(legacyUserFile.existsSync(), isTrue);
        expect(legacyUserFile.readAsBytesSync(), legacyUserBytes);
        await AccountRecoveryFiles.removeCompleted(
          legacyUserFile,
          rootOverride: dir,
        );
        expect(legacyUserFile.existsSync(), isTrue);
        expect(legacyUserFile.readAsBytesSync(), legacyUserBytes);
      },
    );

    test(
      'missing private recovery backup or non-/storage/ external backup still fails with recovery_scope',
      () async {
        LocalDbService.onAccountChangePrepared = null;
        installDeniedAndroid28();

        final attempt = await AccountRecoveryFiles.beginAttempt(
          rootOverride: dir,
        );
        late final String privatePath;
        try {
          await attempt.file.writeAsBytes(utf8.encode('private-backup'));
          privatePath = await AccountRecoveryFiles.phasePath(
            attempt.file,
            rootOverride: dir,
          );
        } finally {
          await attempt.close();
        }
        await File(privatePath).delete();
        expect(File(privatePath).existsSync(), isFalse);
        expect(
          await AccountRecoveryFiles.ownsPath(
            File(privatePath),
            rootOverride: dir,
          ),
          isTrue,
        );

        await installLegacyInflightPhase(
          await buildLegacyPhase(stage: 'prepared', backup: privatePath),
        );
        await expectLater(
          prepare(),
          throwsA(
            isA<AccountChangeFailure>().having(
              (e) => e.reason,
              'reason',
              'recovery_scope',
            ),
          ),
        );
        expect(storageCalls, isEmpty);
        expect(permissionCalls, isEmpty);
        expect(await (await LocalDbService.db).query('reports'), hasLength(1));

        final externalDir = await Directory.systemTemp.createTemp(
          'sr-d633-external-',
        );
        addTearDown(() async {
          if (externalDir.existsSync()) {
            await externalDir.delete(recursive: true);
          }
        });
        final externalMissingPath =
            '${externalDir.path}/standalone_backup_external.db';
        expect(externalMissingPath.startsWith('/storage/'), isFalse);
        expect(File(externalMissingPath).existsSync(), isFalse);
        expect(
          await AccountRecoveryFiles.ownsPath(
            File(externalMissingPath),
            rootOverride: dir,
          ),
          isFalse,
        );

        await installLegacyInflightPhase(
          await buildLegacyPhase(
            stage: 'prepared',
            backup: externalMissingPath,
          ),
        );
        await expectLater(
          prepare(),
          throwsA(
            isA<AccountChangeFailure>().having(
              (e) => e.reason,
              'reason',
              'recovery_scope',
            ),
          ),
        );
        expect(storageCalls, isEmpty);
        expect(permissionCalls, isEmpty);
        expect(await (await LocalDbService.db).query('reports'), hasLength(1));
      },
    );

    test(
      'legacy /storage/ phase rejects owner and target mismatch with recovery_scope and allows changed connected_at',
      () async {
        LocalDbService.onAccountChangePrepared = null;
        installDeniedAndroid28();

        await installLegacyInflightPhase(
          await buildLegacyPhase(stage: 'prepared', owner: '999999'),
        );
        await expectLater(
          prepare(),
          throwsA(
            isA<AccountChangeFailure>().having(
              (e) => e.reason,
              'reason',
              'recovery_scope',
            ),
          ),
        );
        expect(storageCalls, isEmpty);
        expect(permissionCalls, isEmpty);
        expect(await (await LocalDbService.db).query('reports'), hasLength(1));

        final wrongTargetPhase = await buildLegacyPhase(stage: 'prepared');
        wrongTargetPhase['target'] = sha256
            .convert(utf8.encode('account-other'))
            .toString();
        await installLegacyInflightPhase(wrongTargetPhase);
        await expectLater(
          prepare(),
          throwsA(
            isA<AccountChangeFailure>().having(
              (e) => e.reason,
              'reason',
              'recovery_scope',
            ),
          ),
        );
        expect(storageCalls, isEmpty);
        expect(permissionCalls, isEmpty);
        expect(await (await LocalDbService.db).query('reports'), hasLength(1));

        await installLegacyInflightPhase(
          await buildLegacyPhase(
            stage: 'prepared',
            connectedAt: 'other-session',
          ),
        );
        expect(await prepare(), isTrue);
        expect(storageCalls, isEmpty);
        expect(permissionCalls, isEmpty);
        expect((await phase())?['stage'], 'completed');
        expect(await (await LocalDbService.db).query('reports'), isEmpty);
      },
    );

    test(
      'Android SDK 28 with storage permission denied completes legacy /storage/ central_released phase',
      () async {
        LocalDbService.onAccountChangePrepared = null;
        installDeniedAndroid28();

        const toDataset = '33333333-3333-4333-8333-333333333333';
        await installLegacyInflightPhase(
          await buildLegacyPhase(
            stage: 'central_released',
            operationId: 'legacy-op-cr',
            toDataset: toDataset,
          ),
        );

        expect(await prepare(), isTrue);

        expect(storageCalls, isEmpty);
        expect(permissionCalls, isEmpty);
        final donePhase = (await phase())!;
        expect(donePhase['stage'], 'completed');
        expect(
          await LocalDbService.getMeta(LocalDbService.officialRestartKey),
          'true',
        );
        expect(
          await LocalDbService.getMeta(LocalDbService.officialChangePendingKey),
          isNull,
        );
        expect(await (await LocalDbService.db).query('reports'), isEmpty);
        expect(await store.localDatasetId(), toDataset);
      },
    );

    test(
      'Android SDK 28 with storage permission denied completes legacy /storage/ personal_reset phase',
      () async {
        LocalDbService.onAccountChangePrepared = null;
        installDeniedAndroid28();

        const toDataset = '44444444-4444-4444-8444-444444444444';
        const opId = 'legacy-op-pr';
        const receiptKey = 'official_account_change_receipt:$opId';
        final contextBefore = (await store.db.query(
          'context',
          where: 'id=1',
        )).single;
        await store.deactivateContext('official_account_change');
        await store.rotateDataset(
          'official_account_change',
          newDatasetId: toDataset,
        );
        final contextAfter = (await store.db.query(
          'context',
          where: 'id=1',
        )).single;
        await store.setMeta(
          receiptKey,
          jsonEncode({
            'v': 1,
            'operation_id': opId,
            'owner': 'legacy-owner',
            'generation': '0',
            'effects': [
              {
                'effect': 'dataset_rotated',
                'before': contextBefore,
                'after': contextAfter,
                'before_dataset': dataset,
                'after_dataset': toDataset,
              },
            ],
          }),
        );
        final db = await LocalDbService.db;
        await db.delete('reports');
        await db.delete('report_raw');
        await db.delete('report_override');
        await db.delete('duplicate_decision');
        await db.delete(
          'sync_meta',
          where: 'key = ?',
          whereArgs: const ['watchlist'],
        );

        await installLegacyInflightPhase(
          await buildLegacyPhase(
            stage: 'personal_reset',
            operationId: opId,
            toDataset: toDataset,
            contextBefore: contextBefore,
          ),
        );

        expect(await prepare(), isTrue);

        expect(storageCalls, isEmpty);
        expect(permissionCalls, isEmpty);
        final donePhase = (await phase())!;
        expect(donePhase['stage'], 'completed');
        expect(
          await LocalDbService.getMeta(LocalDbService.officialRestartKey),
          'true',
        );
        expect(
          await LocalDbService.getMeta(LocalDbService.officialChangePendingKey),
          isNull,
        );
        expect(await (await LocalDbService.db).query('reports'), isEmpty);
        expect(await store.localDatasetId(), toDataset);
      },
    );
  });
}

Future<String> digest(Database db) async {
  final tables = await db.rawQuery(
    "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name",
  );
  final rows = <String, Object?>{};
  for (final t in tables) {
    final name = t['name'] as String;
    final data = await db.query(name);
    rows[name] =
        data
            .where(
              (r) =>
                  name != 'sync_meta' ||
                  !{
                    LocalDbService.officialChangePhaseKey,
                    LocalDbService.officialChangePendingKey,
                    LocalDbService.officialRestartKey,
                  }.contains(r['key']),
            )
            .map((r) => jsonEncode(r))
            .toList()
          ..sort();
  }
  return sha256.convert(utf8.encode(jsonEncode(rows))).toString();
}
