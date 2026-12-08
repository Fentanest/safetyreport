// RC 324 실기기 회귀: 서버 복원 스테이징(`.restore-stage.db`)은 Android
// `databases/`(dbRoot) 안에 있다. 모든 비읽기 파일 작업은 활성 Exchange 토큰을
// 요구하므로(DatabaseBridge.kt `dbValidateFile`) 정리·재삭제도 교환 잠금 안에서
// 해야 한다. 이 시험은 실제 Kotlin 규칙을 옮긴 공용 대역
// (`test/support/android_database_bridge_fake.dart`) 위에서 돈다.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/v3/wire.dart' show v3Hash;
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/setup_screen.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/services/local_owner/restore_token_holder.dart';
import 'package:safetyreport/services/pending_standalone_credentials.dart';
import 'package:safetyreport/services/safepeople_adapter.dart';
import 'package:safetyreport/services/server_restore_client.dart';
import 'package:safetyreport/services/server_restore_entry.dart';
import 'package:safetyreport/services/server_restore_service.dart';

import '../support/android_database_bridge_fake.dart';
import '../support/kakao_owner.dart';

const _dataset =
    '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

Map<String, dynamic>? _contractBaseCache;

Map<String, dynamic> _contractBase() => _contractBaseCache ??= () {
  final contract =
      jsonDecode(File('contracts/safepeople-read-vectors.json').readAsStringSync())
          as Map;
  return jsonDecode(jsonEncode(contract['base'])) as Map<String, dynamic>;
}();

Map<String, dynamic> _envelope(String id, {int cNow = 20}) {
  final base = jsonDecode(jsonEncode(_contractBase())) as Map<String, dynamic>;
  base['report_id'] = id;
  (base['detail'] as Map)['singoList']['cNo'] = id;
  (base['vehicle'] as Map)['C_NO'] = id;
  (base['detail'] as Map)['singoList']['cNow'] = '$cNow';
  (base['vehicle'] as Map)['C_NOW'] = '$cNow';
  return normalizeNativeDetail(
    reportId: id,
    detail: base['detail'] as Map<String, dynamic>,
    vehicle: base['vehicle'] as Map<String, dynamic>,
    supplement: base['supplement'] as Map<String, dynamic>?,
    previous: base['previous'] as Map<String, dynamic>?,
  );
}

Map<String, Object?> _item(String id, {int cNow = 20}) {
  final body = jsonEncode(_envelope(id, cNow: cNow));
  final bytes = utf8.encode(body);
  final supp = <String, Object?>{
    'rating': 4,
    'rating_cause': '처리 완료',
    'survey_state': '참여 완료',
    'photo_first_at': '2026-03-01T01:10:00Z',
    'photo_last_at': '2026-03-01T01:12:00Z',
    'photo_count': 2,
    'list': <String, Object?>{
      'title': '신고 $id',
      'report_date': '2026-03-01',
      'status': '답변완료',
      'entry_value': '교통위반신고',
      'ssnpc_cd': 'TV',
      'ssnpc_type': '01',
    },
  };
  return {
    'source_report_id': id,
    'report_number': 'SPP-$id',
    'captured_at': '2026-03-01T01:00:00.000Z',
    'raw': {
      'body': body,
      'sha256': sha256.convert(bytes).toString(),
      'size': bytes.length,
      'fetched_at': '2026-03-01T01:00:05.000Z',
      'source': 'safetyreport',
    },
    'supplement': supp,
    'supplement_sha256': v3Hash(supp),
  };
}

http.Response _pageResponse(
  List<Map<String, Object?>> items, {
  String? next,
  int? total,
}) => http.Response(
  jsonEncode({
    'protocol': 1,
    'total': total ?? items.length,
    'items': items,
    'next_cursor': next,
    'restore_token': 'restore-token-next',
    'restore_token_expires_at': '2026-12-07T03:15:00.000Z',
    'server_time': '2026-12-07T03:00:00.000Z',
  }),
  200,
  headers: {'content-type': 'application/json'},
);

Map<String, Object?>? _diagnostic(
  List<String> lines, {
  required String code,
  String? phase,
}) {
  for (final line in lines.reversed) {
    if (!line.startsWith('${RuntimeDiagnostics.tag} ')) continue;
    final record =
        jsonDecode(line.substring(RuntimeDiagnostics.tag.length + 1)) as Map;
    if (record['code'] != code) continue;
    if (phase != null && record['phase'] != phase) continue;
    return {for (final e in record.entries) '${e.key}': e.value};
  }
  return null;
}

/// `DatabaseException` 은 추상이라 시험용 구체 하위형을 둔다(분류는 타입만 본다).
class _TestDatabaseException extends DatabaseException {
  _TestDatabaseException(super.message);

  @override
  int? getResultCode() => 5;

  @override
  Object? result = 'database is locked';
}

class _Provider extends ReportProvider {
  _Provider(this.events);

  final List<String> events;

  @override
  Future<void> prepareStandaloneAccount(
    String username, {
    Future<bool> Function()? confirmAccountReset,
  }) async {
    events.add('prepare:$username');
  }

  @override
  Future<void> setStandaloneConfig(
    String username, {
    required String phoneNumber,
    bool isDemoMode = false,
    Future<bool> Function()? confirmAccountReset,
  }) async {
    events.add('activate:$username');
  }

  @override
  Future<void> refreshAll() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Directory dir;
  late String personalPath;
  late String communityPath;
  late String stagingPath;
  AndroidDatabaseBridgeFake? bridge;
  final logs = <String>[];

  ServerRestoreService service(MockClientHandler handler) =>
      ServerRestoreService(
        client: ServerRestoreClient(
          origin: Uri.parse('https://example.test'),
          client: MockClient(handler),
        ),
        communityDbPath: () async => communityPath,
        now: () => '2026-12-07T00:00:00.000Z',
      );

  RestoreTokenHolder token() => RestoreTokenHolder()..put('id-token-1');

  setUp(() async {
    databaseFactory = databaseFactoryFfi;
    dir = await Directory.systemTemp.createTemp('sr_restore_bridge_');
    await databaseFactory.setDatabasesPath(dir.path);
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    personalPath = p.join(dir.path, 'standalone_reports.db');
    communityPath = p.join(dir.path, 'community.db');
    stagingPath = '$personalPath.restore-stage.db';
    logs.clear();
    RuntimeDiagnostics.sink = logs.add;
    restoreRunOverride = null;
    restoreRunOverridePhase = null;
    restoreClientOverride = null;
    await LocalDbService.closeDb();
  });

  tearDown(() async {
    restoreRunOverride = null;
    restoreRunOverridePhase = null;
    restoreClientOverride = null;
    bridge?.uninstall();
    bridge = null;
    DatabaseStorage.debugNativeBridge = false;
    RuntimeDiagnostics.sink = null;
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(communityPath);
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  Future<void> useBridge() async {
    await LocalDbService.closeDb();
    bridge = AndroidDatabaseBridgeFake(dbRoot: dir.path)..install();
    DatabaseStorage.debugNativeBridge = true;
  }

  void expectStagingGone() {
    for (final suffix in const ['', '-wal', '-shm', '-journal']) {
      expect(
        File('$stagingPath$suffix').existsSync(),
        isFalse,
        reason: 'staging sidecar $suffix was left behind',
      );
    }
  }

  void expectEveryDbRootWriteHadExchange(AndroidDatabaseBridgeFake fake) {
    final writes = fake.validateCalls
        .where(
          (c) =>
              c['read'] != true &&
              (c['path'] as String).startsWith(dir.path),
        )
        .toList();
    expect(writes, isNotEmpty);
    final missing = writes.where((c) => c['exchange'] != true).toList();
    expect(
      missing,
      isEmpty,
      reason: 'dbRoot write without an active Exchange lease: $missing',
    );
  }

  test(
    'fresh then RC324 residue fillMissing deletes staging under the exchange lease',
    () async {
      await useBridge();
      final first = service((_) async => _pageResponse([_item('R-1')]));
      final outcome = await first.restore(
        mode: ServerRestoreMode.fresh,
        datasetKey: _dataset,
        idToken: token(),
        memberId: '910001',
      );
      expect(outcome.restored, 1);
      expectStagingGone();

      // RC 324: fresh/overwrite 뒤 `.restore-stage.db`(cursor null, done)가 남은 상태.
      final residue = await LocalDbService.openPersonalDatabaseAt(stagingPath);
      await residue.insert('sync_meta', {
        'key': ServerRestoreService.stageMetaKey,
        'value': jsonEncode({
          'version': 1,
          'dataset_key': _dataset,
          'cursor': null,
          'received': 1,
          'updated_at': '2026-12-07T00:00:00.000Z',
        }),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      await residue.close();
      expect(File(stagingPath).existsSync(), isTrue);

      final fill = service(
        (_) async => _pageResponse([_item('R-1'), _item('R-2')], total: 2),
      );
      final filled = await fill.restore(
        mode: ServerRestoreMode.fillMissing,
        datasetKey: _dataset,
        idToken: token(),
        memberId: '910001',
      );
      expect(filled.restored, 1);
      expectStagingGone();
      final rows = await (await LocalDbService.db).query('reports', orderBy: 'ID');
      expect(rows.map((r) => r['ID']), ['R-1', 'R-2']);
      expectEveryDbRootWriteHadExchange(bridge!);
    },
  );

  test(
    'overwrite commit, discard and invalid-cursor reset stay under the lease',
    () async {
      await useBridge();
      final db = await LocalDbService.db;
      await db.insert('reports', {'ID': 'KEEP-1'});

      final preview = await service(
        (_) async => _pageResponse([_item('S-1')]),
      ).prepareOverwrite(
        datasetKey: _dataset,
        idToken: token(),
        memberId: '910001',
      );
      expect(preview.watchlistCount, 0);
      expect(File(stagingPath).existsSync(), isTrue);

      final discard = service((_) async => _pageResponse([_item('S-1')]));
      await discard.discardStaging();
      expectStagingGone();

      final overwrite = service((_) async => _pageResponse([_item('S-1')]));
      await overwrite.prepareOverwrite(
        datasetKey: _dataset,
        idToken: token(),
        memberId: '910001',
      );
      await overwrite.commitOverwrite();
      expectStagingGone();
      final afterCommit = await (await LocalDbService.db).query('reports');
      expect(afterCommit.map((r) => r['ID']), ['S-1']);

      // invalid_cursor 리셋: 첫 실행은 503 으로 커서를 저장하고 멈춘다.
      var run = 0;
      var expired = false;
      final cursorService = service((request) async {
        final cursor = (jsonDecode(request.body) as Map)['cursor'];
        if (run == 0) {
          if (cursor == null) {
            return _pageResponse([_item('I-1')], next: 'cursor-1', total: 2);
          }
          return http.Response(
            jsonEncode({'error': 'service_unavailable'}),
            503,
          );
        }
        if (cursor == 'cursor-1' && !expired) {
          expired = true;
          return http.Response(jsonEncode({'error': 'invalid_cursor'}), 400);
        }
        if (cursor == null) {
          return _pageResponse([_item('I-1')], next: 'cursor-1', total: 2);
        }
        return _pageResponse([_item('I-2')], total: 2);
      });
      await expectLater(
        cursorService.restore(
          mode: ServerRestoreMode.overwrite,
          datasetKey: _dataset,
          idToken: token(),
          memberId: '910001',
        ),
        throwsA(isA<ServerRestoreFailure>()),
      );
      expect(File(stagingPath).existsSync(), isTrue);
      run = 1;
      final outcome = await cursorService.restore(
        mode: ServerRestoreMode.overwrite,
        datasetKey: _dataset,
        idToken: token(),
        memberId: '910001',
      );
      expect(outcome.restored, 2);
      expectStagingGone();
      final rows = await (await LocalDbService.db).query('reports', orderBy: 'ID');
      expect(rows.map((r) => r['ID']), ['I-1', 'I-2']);
      expectEveryDbRootWriteHadExchange(bridge!);
    },
  );

  test(
    'staging cleanup failure keeps the restored result, logs, and is retried',
    () async {
      await useBridge();
      var injected = 0;
      bridge!.onValidateFile = (args) {
        if (args['read'] != true && args['path'] == stagingPath && injected == 0) {
          injected++;
          return PlatformException(
            code: 'FILE_STORAGE',
            message: '파일을 저장하지 못했어요.',
            details: {
              'method': 'dbValidateFile',
              'error': 'java.lang.IllegalStateException',
            },
          );
        }
        return null;
      };

      final first = service((_) async => _pageResponse([_item('R-1')]));
      final outcome = await first.restore(
        mode: ServerRestoreMode.fresh,
        datasetKey: _dataset,
        idToken: token(),
        memberId: '910001',
      );
      expect(outcome.restored, 1);
      expect(File(stagingPath).existsSync(), isTrue);
      var record = _diagnostic(
        logs,
        code: 'restore_staging_cleanup_failed',
        phase: 'fresh',
      );
      expect(record, isNotNull);
      expect(record!['v'], 1);
      expect(record['error'], 'platform');
      expect(record['platform_code'], 'FILE_STORAGE');
      expect(record['platform_method'], 'dbValidateFile');

      // 다음 복원 시작이 남은 스테이징을 교환 토큰 안에서 지운다.
      bridge!.onValidateFile = null;
      final fill = service((_) async => _pageResponse([_item('R-1')]));
      await fill.restore(
        mode: ServerRestoreMode.fillMissing,
        datasetKey: _dataset,
        idToken: token(),
        memberId: '910001',
      );
      expectStagingGone();
      expect(injected, 1);

      // 덮어쓰기 커밋 정리 실패도 커밋 성공을 뒤집지 않는다.
      injected = 0;
      logs.clear();
      bridge!.onValidateFile = (args) {
        if (args['read'] != true && args['path'] == stagingPath && injected == 0) {
          injected++;
          return PlatformException(
            code: 'FILE_STORAGE',
            message: '파일을 저장하지 못했어요.',
            details: {
              'method': 'dbValidateFile',
              'error': 'java.lang.IllegalStateException',
            },
          );
        }
        return null;
      };
      final overwrite = service((_) async => _pageResponse([_item('O-1')]));
      await overwrite.prepareOverwrite(
        datasetKey: _dataset,
        idToken: token(),
        memberId: '910001',
      );
      await overwrite.commitOverwrite();
      expect(File(stagingPath).existsSync(), isTrue);
      record = _diagnostic(
        logs,
        code: 'restore_staging_cleanup_failed',
        phase: 'overwrite_commit',
      );
      expect(record, isNotNull);
      expect(record!['v'], 1);
      expect(record['platform_method'], 'dbValidateFile');

      bridge!.onValidateFile = null;
      await service((_) async => _pageResponse([_item('O-1')]))
          .discardStaging();
      expectStagingGone();
    },
  );

  test(
    'LocalDbService.backupBeforeUpgrade deletes old backups under the lease',
    () async {
      // v18 DB 를 먼저 만든 뒤 네이티브 대역을 켠다(생성 자체는 대역 밖).
      final seed = await databaseFactory.openDatabase(
        personalPath,
        options: OpenDatabaseOptions(
          version: 18,
          onCreate: (db, _) => db.execute('CREATE TABLE reports(ID TEXT)'),
        ),
      );
      await seed.close();
      final stamps = [1, 2, 3, 4];
      for (final stamp in stamps) {
        await File('$personalPath.pre_v18.$stamp.bak').writeAsString('old');
      }

      await useBridge();
      final target = await LocalDbService.backupBeforeUpgrade(personalPath);
      expect(target, isNotNull);
      expect(File(target!).existsSync(), isTrue);
      final remaining = Directory(dir.path)
          .listSync()
          .whereType<File>()
          .map((f) => p.basename(f.path))
          .where(
            (n) => n.startsWith('standalone_reports.db.pre_v18.') && n.endsWith('.bak'),
          )
          .toList()
        ..sort();
      expect(remaining, hasLength(3));
      // 가장 오래된 두 개(1, 2)는 교환 토큰 안에서 실제로 지워졌다.
      expect(
        remaining.where((n) => n.endsWith('.1.bak') || n.endsWith('.2.bak')),
        isEmpty,
      );
      expectEveryDbRootWriteHadExchange(bridge!);
    },
  );

  testWidgets(
    'runExistingPhoneRestore surfaces unexpected platform errors with diagnostics',
    (tester) async {
      restoreRunOverride = () async {
        throw PlatformException(
          code: 'FILE_STORAGE',
          message: '파일을 저장하지 못했어요.',
          details: {
            'method': 'dbValidateFile',
            'error': 'java.lang.IllegalStateException',
          },
        );
      };
      restoreRunOverridePhase = ServerRestoreMode.fillMissing;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => runExistingPhoneRestore(context),
                child: const Text('restore'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('restore'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        find.text('휴대폰에 자료를 저장하지 못했어요. 잠시 뒤 다시 시도해 주세요.'),
        findsOneWidget,
      );
      final record = _diagnostic(
        logs,
        code: 'restore_unexpected_error',
        phase: 'fillMissing',
      );
      expect(record, isNotNull);
      expect(record!['v'], 1);
      expect(record['error'], 'platform');
      expect(record['platform_code'], 'FILE_STORAGE');
      expect(record['platform_method'], 'dbValidateFile');
      await tester.pump(const Duration(seconds: 5));
    },
  );

  testWidgets(
    'runExistingPhoneRestore maps storage busy without an unhandled exception',
    (tester) async {
      restoreRunOverride = () async => throw const DatabaseStorageBusy();
      restoreRunOverridePhase = ServerRestoreMode.overwrite;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => runExistingPhoneRestore(context),
                child: const Text('restore'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('restore'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        find.text('다른 작업이 끝난 뒤 다시 시도해 주세요.'),
        findsOneWidget,
      );
      final record = _diagnostic(
        logs,
        code: 'restore_storage_busy',
        phase: 'overwrite',
      );
      expect(record, isNotNull);
      expect(record!['v'], 1);
      expect(record['error'], 'storage_busy');
      await tester.pump(const Duration(seconds: 5));
    },
  );

  testWidgets(
    'runExistingPhoneRestore shows the settings wording for a server 503',
    (tester) async {
      // 설정 경로(기존 폰 복원)는 첫 실행 제안의 「건너뛰고 …」 안내를 쓰지 않는다.
      restoreRunOverride = () async => throw const ServerRestoreFailure(
        ServerRestoreErrorKind.serviceUnavailable,
      );
      restoreRunOverridePhase = ServerRestoreMode.fillMissing;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => runExistingPhoneRestore(context),
                child: const Text('restore'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('restore'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        find.text('지금은 서버 백업을 받아올 수 없어요. 잠시 뒤 다시 시도해 주세요.'),
        findsOneWidget,
      );
      expect(find.textContaining('건너뛰고'), findsNothing);
      await tester.pump(const Duration(seconds: 5));
    },
  );

  testWidgets(
    'runExistingPhoneRestore nonce 503 shows the settings wording',
    (tester) async {
      SharedPreferences.setMockInitialValues({'standaloneUsername': 'user1'});
      restoreClientOverride = () => ServerRestoreClient(
        origin: Uri.parse('https://example.test'),
        client: MockClient(
          (_) async =>
              http.Response(jsonEncode({'error': 'service_unavailable'}), 503),
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => runExistingPhoneRestore(context),
                child: const Text('restore'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('restore'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('없는 신고만 채우기 (추천)'), findsOneWidget);
      await tester.tap(find.text('없는 신고만 채우기 (추천)'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        find.text('지금은 서버 백업을 받아올 수 없어요. 잠시 뒤 다시 시도해 주세요.'),
        findsOneWidget,
      );
      expect(find.textContaining('건너뛰고'), findsNothing);
      await tester.pump(const Duration(seconds: 5));
    },
  );

  testWidgets(
    'SetupScreen fresh restore surfaces a PlatformException with a snackbar',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(900, 2400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final owner = DirectKakaoOwner(
        backend: FakeDirectKakaoBackend(),
        nativeAppKey: 'test-key',
      );
      SetupScreen.standaloneLoginOverride = (u, p) async {};
      SetupScreen.restoreClientOverride = () => ServerRestoreClient(
        origin: Uri.parse('https://example.test'),
        client: MockClient((request) async {
          if (request.url.path.endsWith('/nonce')) {
            return http.Response(
              '{"protocol":1,"nonce":"server-nonce",'
              '"expires_at":"2099-01-01T00:00:00Z",'
              '"server_time":"2026-12-07T00:00:00Z"}',
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          throw PlatformException(
            code: 'FILE_STORAGE',
            message: '파일을 저장하지 못했어요.',
            details: {
              'method': 'dbValidateFile',
              'error': 'java.lang.IllegalStateException',
            },
          );
        }),
      );
      addTearDown(() {
        SetupScreen.standaloneLoginOverride = null;
        SetupScreen.restoreClientOverride = null;
      });

      final carried = PendingStandaloneCredentials();
      AppMode? selected;
      await tester.pumpWidget(
        ChangeNotifierProvider<ReportProvider>.value(
          value: _Provider([]),
          child: MaterialApp(
            home: SetupScreen(
              key: UniqueKey(),
              credentials: carried,
              onModeSelected: (mode) => selected = mode,
              localOwnerIdentity: owner,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.enterText(find.widgetWithText(TextField, '아이디'), 'user');
      await tester.enterText(find.widgetWithText(TextField, '비밀번호'), 'pw1');
      await tester.enterText(
        find.widgetWithText(TextField, '휴대폰번호'),
        '010-1234-5678',
      );
      await tester.pump();
      await tester.tap(find.text('로그인'));
      await settle(tester, () => find.text('카카오톡으로 로그인').evaluate().isNotEmpty);
      await tester.tap(find.text('카카오톡으로 로그인'));
      await settle(tester, () => find.text('이 계정 연결하기').evaluate().isNotEmpty);
      await tester.tap(find.text('이 계정 연결하기'));
      await settle(tester, () => selected == AppMode.standalone);
      expect(selected, AppMode.standalone);
      expect(carried.restoreNonce, 'server-nonce');
      expect(carried.restoreEligible, isTrue);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.pumpWidget(
        ChangeNotifierProvider<ReportProvider>.value(
          value: _Provider([]),
          child: MaterialApp(
            home: SetupScreen(
              key: UniqueKey(),
              initialMode: AppMode.standalone,
              credentials: carried,
              localOwnerIdentity: owner,
            ),
          ),
        ),
      );
      await tester.pump();
      await settle(
        tester,
        () => find.text('서버에 백업된 신고를 받아올까요?').evaluate().isNotEmpty,
      );
      expect(find.text('서버에 백업된 신고를 받아올까요?'), findsOneWidget);
      await tester.tap(find.text('서버에서 받아오기'));
      await settle(
        tester,
        () => find
            .text('휴대폰에 자료를 저장하지 못했어요. 잠시 뒤 다시 시도해 주세요.')
            .evaluate()
            .isNotEmpty,
      );
      expect(
        find.text('휴대폰에 자료를 저장하지 못했어요. 잠시 뒤 다시 시도해 주세요.'),
        findsOneWidget,
      );
      final record = _diagnostic(
        logs,
        code: 'restore_unexpected_error',
        phase: 'fresh',
      );
      expect(record, isNotNull);
      expect(record!['v'], 1);
      expect(record['platform_code'], 'FILE_STORAGE');
      expect(record['platform_method'], 'dbValidateFile');
    },
  );

  test('restoreUnexpectedErrorMessage classifies closed error kinds', () {
    const storage = '휴대폰에 자료를 저장하지 못했어요. 잠시 뒤 다시 시도해 주세요.';
    const processing = '복원 자료를 처리하지 못했어요. 잠시 뒤 다시 시도해 주세요.';
    const existingPhoneServer = '지금은 서버와 연결하지 못했어요. 잠시 뒤 다시 시도해 주세요.';
    final freshServer = restoreFailureMessage(
      ServerRestoreErrorKind.serviceUnavailable,
    );

    for (final error in <Object>[
      PlatformException(code: 'FILE_STORAGE'),
      const FileSystemException('/private/secret.db'),
      _TestDatabaseException('database is locked'),
      PlatformException(
        code: 'UNKNOWN',
        details: {'method': 'dbValidateFile'},
      ),
      PlatformException(
        code: 'UNKNOWN',
        details: {'method': 'removePrivate'},
      ),
      PlatformException(code: 'UNKNOWN', details: {'method': 'movePrivate'}),
    ]) {
      expect(
        restoreUnexpectedErrorMessage(error, isFresh: true),
        storage,
        reason: '${error.runtimeType} is a phone storage error',
      );
      expect(
        restoreUnexpectedErrorMessage(error, isFresh: false),
        storage,
        reason: '${error.runtimeType} is a phone storage error',
      );
    }

    for (final error in <Object>[
      StateError('boom /private/secret.db'),
      PlatformException(code: 'UNKNOWN'),
      FormatException('bad payload'),
    ]) {
      expect(
        restoreUnexpectedErrorMessage(error, isFresh: true),
        processing,
        reason: '${error.runtimeType} is a phone processing error',
      );
      expect(
        restoreUnexpectedErrorMessage(error, isFresh: false),
        processing,
        reason: '${error.runtimeType} is a phone processing error',
      );
    }

    for (final error in <Object>[
      const SocketException('connection refused'),
      TimeoutException('slow'),
      const HttpException('500'),
      http.ClientException('closed', Uri.parse('https://example.test')),
    ]) {
      expect(
        restoreUnexpectedErrorMessage(error, isFresh: true),
        freshServer,
        reason: '${error.runtimeType} keeps the first-run skip wording',
      );
      expect(
        restoreUnexpectedErrorMessage(error, isFresh: false),
        existingPhoneServer,
        reason: '${error.runtimeType} uses the settings retry wording',
      );
    }
  });

  testWidgets(
    'runExistingPhoneRestore records phase other when it fails before a mode is chosen',
    (tester) async {
      // 설정 경로는 방식을 고르기 전이면 진단 단계가 other 여야 한다.
      expect(restoreRunOverridePhase, isNull);
      restoreRunOverride = () async =>
          throw PlatformException(code: 'UNKNOWN');
      restoreRunOverridePhase = null;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => runExistingPhoneRestore(context),
                child: const Text('restore'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('restore'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        find.text('복원 자료를 처리하지 못했어요. 잠시 뒤 다시 시도해 주세요.'),
        findsOneWidget,
      );
      final record = _diagnostic(logs, code: 'restore_unexpected_error');
      expect(record, isNotNull);
      expect(record!['v'], 1);
      expect(record['phase'], 'other');
      expect(record['platform_code'], 'other');
      await tester.pump(const Duration(seconds: 5));
    },
  );

  test('AndroidDatabaseBridgeFake dbValidateFile read requires a real file', () {
    final fake = AndroidDatabaseBridgeFake(dbRoot: dir.path);
    final real = File(p.join(dir.path, 'standalone_reports.db'))
      ..writeAsStringSync('db');
    expect(
      fake.validateFile({'path': real.path, 'read': true}),
      File(real.path).resolveSymbolicLinksSync(),
    );

    final rejected = throwsA(
      isA<PlatformException>()
          .having((e) => e.code, 'code', 'FILE_STORAGE')
          .having(
            (e) => (e.details as Map)['method'],
            'method',
            'dbValidateFile',
          )
          .having(
            (e) => (e.details as Map)['error'],
            'error',
            'java.lang.IllegalArgumentException',
          ),
    );
    // 없는 파일·디렉터리는 dbRoot 안이든 밖이든 Kotlin `require(it.isFile)` 처럼 거절한다.
    expect(
      () => fake.validateFile({
        'path': p.join(dir.path, 'missing.db'),
        'read': true,
      }),
      rejected,
    );
    expect(
      () => fake.validateFile({
        'path': p.join(p.dirname(dir.path), 'outside-missing.db'),
        'read': true,
      }),
      rejected,
    );
    final nested = Directory(p.join(dir.path, 'nested'))..createSync();
    expect(
      () => fake.validateFile({'path': nested.path, 'read': true}),
      rejected,
    );
  });
}

Future<void> settle(
  WidgetTester tester,
  bool Function() done, {
  int rounds = 400,
}) async {
  for (var i = 0; i < rounds && !done(); i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
}
