import '../support/darwin_host_storage.dart';
import '../support/auth_protocol_adapter.dart';
import '../support/kakao_owner.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/upload_hooks.dart';
import 'package:safetyreport/community/capture/server_completed.dart'
    as completed;
import 'package:safetyreport/services/community_auth_service.dart';
import '../community/fake_account.dart';
import '../support/account_change_storage.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
// ignore: depend_on_referenced_packages, implementation_imports
import 'package:sqflite_common/src/mixin/factory.dart';

Future<void> _takeLease((String, SendPort) args) async {
  configureDarwinHostForTest();
  final (path, reply) = args;
  final store = await CommunityStore.open(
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
    LocalDbService.currentKakaoId = () async {
      expect(
        AccountChangeGuard.current,
        isNull,
        reason: 'HTTP-capable lookup is outside admission',
      );
      return kakao;
    };
    await noteFreshVerifyForTest('910001');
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
    LocalDbService.accountBackupPublisher = (file) async {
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
      return true;
    };
    store = await CommunityStore.open();
    await LocalDbService.prepareOfficialAccountChange(
      resetRequired: false,
      targetUsername: 'account-a',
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
    LocalDbService.accountBackupPublisher = null;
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

  Future<void> finished({int calls = 1}) async {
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
      LocalDbService.accountBackupPublisher = (_) async => false;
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
      LocalDbService.accountBackupPublisher = (_) async => true;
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
      );
      expect(await LocalDbService.dbOwner(), kakao);
      expect(await (await LocalDbService.db).query('reports'), hasLength(1));
      expect(central, 0);
    },
  );

  test(
    'P/R/W/F use both DBs, preserve backup and finish without nested rotation',
    () async {
      expect(await prepare().timeout(const Duration(seconds: 5)), isTrue);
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
    'central response loss leaves pending and backup; reopened retry completes',
    () async {
      await expectLater(
        prepare(release: (_) async => throw StateError('response lost')),
        throwsStateError,
      );
      await stopped('prepared', calls: 1);
      await LocalDbService.closeDb();
      expect(await prepare(), isTrue);
      await finished(calls: 2);
    },
  );

  test(
    'lease lost immediately after central success never rotates or wipes',
    () async {
      await expectLater(
        prepare(
          release: (_) async {
            await store.db.delete(
              'leases',
              where: 'name=?',
              whereArgs: ['personal_sync'],
            );
          },
        ),
        throwsA(isA<AccountChangeFailure>()),
      );
      await stopped('prepared', calls: 1);
      expect(await store.localDatasetId(), dataset);
      expect(
        await store.db.query(
          'meta',
          where: 'key LIKE ?',
          whereArgs: ['official_account_change_receipt:%'],
        ),
        isEmpty,
      );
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
            await replies.first.timeout(const Duration(seconds: 5)),
            isTrue,
          );
        } finally {
          replies.close();
          worker.kill(priority: Isolate.immediate);
        }
      };
      await expectLater(prepare(), throwsA(isA<AccountChangeFailure>()));
      await stopped('central_released', calls: 1, foreign: true);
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
        expect(central, 1);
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
            step == 'R' ? 'central_released' : 'personal_reset',
            calls: 1,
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
          step == 'W' ? 'central_released' : 'personal_reset',
          calls: 1,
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
    await expectLater(prepare(), throwsA(isA<AccountChangeFailure>()));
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
      'real gate callback receipts and storage boundary, failure=$failStorage',
      () async {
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
        if (failStorage) {
          await expectLater(
            prepare(release: (g) => gate.releaseOfficialAccount(guard: g)),
            throwsStateError,
          );
          await stopped('prepared', calls: 1);
          expect(server.count('/contributions-delete'), 1);
        }
        expect(
          await prepare(release: (g) => gate.releaseOfficialAccount(guard: g)),
          isTrue,
        );
        await finished(calls: failStorage ? 2 : 1);
        expect(storage.events, contains('delete'));
        expect(server.count('/contributions-delete'), failStorage ? 2 : 1);
        final p = (await phase())!;
        final receipt =
            jsonDecode((await store.meta(p['receipt_key'] as String))!) as Map;
        expect(
          (receipt['effects'] as List).map((e) => e['effect']),
          containsAll(['deactivated', 'connection_cleared', 'dataset_rotated']),
        );
      },
    );
  }

  test('restart rejects foreign context after prepared failure', () async {
    await expectLater(
      prepare(release: (_) async => throw StateError('uncertain')),
      throwsStateError,
    );
    await stopped('prepared', calls: 1);
    await store.deactivateContext('foreign_account');
    await LocalDbService.closeDb();
    await expectLater(prepare(), throwsA(isA<AccountChangeFailure>()));
    expect(central, 1);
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
        await expectLater(prepare(), throwsA(isA<AccountChangeFailure>()));
        expect(central, 1);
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

  test(
    'restart refuses a new session even for the same Kakao member',
    () async {
      await expectLater(
        prepare(release: (_) async => throw StateError('uncertain')),
        throwsStateError,
      );
      final p = (await phase())!;
      LocalDbService.accountChangeIdentity = () async => (
        kakaoId: kakao,
        fingerprint: 'synthetic-fingerprint',
        connectedAt: 'new-session',
      );
      await expectLater(prepare(), throwsA(isA<AccountChangeFailure>()));
      expect(central, 1);
      expect(await digest(await LocalDbService.db), before);
      await backupIntact(p);
      expect(
        await LocalDbService.getMeta(LocalDbService.officialChangePendingKey),
        'true',
      );
    },
  );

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
      expect(central, 1);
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
      expect(central, 1);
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
        Future<void> login() => provider.setStandaloneConfig(
          'account-c',
          phoneNumber: '01000000000',
          confirmAccountReset: () async {
            confirmations++;
            return true;
          },
        );
        await login();
        expect(provider.standaloneUsername, 'account-c');
        expect(prefs.getString(AppPrefsKeys.standaloneUsername), 'account-c');
        Object? admissionError;
        try {
          await LocalDbService.requireAccountChangeComplete();
        } catch (error) {
          admissionError = error;
        }
        await (await LocalDbService.db).insert('reports', {
          'ID': 'fresh-c',
          'category': 'other',
        });
        await login(); // Exercise the offered recovery path before assertions.
        try {
          await LocalDbService.requireAccountChangeComplete();
        } catch (error) {
          admissionError = error;
        }
        expect(
          admissionError,
          isNull,
          reason:
              'successful C setup and repeat login must not retain the B fence',
        );
        expect(confirmations, 1);
        expect(releases, 1);
        expect(
          central,
          1,
          reason: 'the initial A -> B call is separate from Provider C release',
        );
        final current = (await phase())!;
        expect(current['stage'], 'completed');
        expect(
          current['target'],
          sha256.convert(utf8.encode('account-c')).toString(),
        );
        expect(current['operation_id'], isNot(previous['operation_id']));
        expect(current['backup'], isNot(previous['backup']));
        expect(await File(previous['backup'] as String).exists(), isFalse);
        expect(await File(current['backup'] as String).exists(), isFalse);
        expect(publishedDigests[current['backup']], bDigest);
        expect(
          (await (await LocalDbService.db).query(
            'reports',
          )).map((r) => r['ID']),
          ['fresh-c'],
        );
        expect(
          await LocalDbService.getMeta(LocalDbService.officialChangePendingKey),
          isNull,
        );
        expect(
          await LocalDbService.getMeta(LocalDbService.officialRestartKey),
          'true',
        );
        expect(
          await store.db.query(
            'leases',
            where: 'name=?',
            whereArgs: ['personal_sync'],
          ),
          isEmpty,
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
      await provider.setStandaloneConfig(
        'account-c',
        phoneNumber: '01000000000',
        confirmAccountReset: () async {
          confirmations++;
          return true;
        },
      );
      await provider.setStandaloneConfig(
        'account-c',
        phoneNumber: '01000000000',
        confirmAccountReset: () async {
          confirmations++;
          return true;
        },
      );
      await LocalDbService.requireAccountChangeComplete();
      expect(confirmations, 1);
      expect(releases, 1);
      expect(
        (await phase())!['target'],
        sha256.convert(utf8.encode('account-c')).toString(),
      );
      expect((await phase())!['operation_id'], isNot(previous['operation_id']));
      expect(await (await LocalDbService.db).query('reports'), isEmpty);
      expect(
        await store.db.query(
          'leases',
          where: 'name=?',
          whereArgs: ['personal_sync'],
        ),
        isEmpty,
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
