// SQ-B03: 대기 DB 가져오기(설정에서 고른 앱 백업 복원을 로그인 직후 적용).
// - 가져오기가 끝나기(또는 사용자가 버리기 전)까지 Standalone 모드를 켜지 않는다(동기화·drain·초기화가 빈 DB 에 먼저 쓰지 않게).
// - 실패하면 대기 작업을 남기고 "다시 시도 / 버리기"를 묻는다. 받은 파일 위치를 보여 준다.
// - 성공하거나 사용자가 버렸을 때만 대기 작업을 지운다.
//
// 가져오기는 실제 적용 경로로 시험한다(적용 함수 대체 없음): 실제 앱 백업 파일
// (D178 뒤 남은 입력), 실제 확인자(가짜 카카오 뒷면)가 민 일회용 티켓, 실제
// LocalDbService 복원. 과거 PC DB 변환 대기(convert:)는 확인·계정 준비 전에 거절된다.
// 화면이 민 티켓을 적용에 넘겨야 성공하고, '다시 시도'는 다시 확인해 새 티켓으로
// 한 번 더 들어가야 성공한다(티켓은 일회용이고 거절된 티켓은 다시 거절된다).
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart'
    show FlutterSecureStorage;
import 'package:http/http.dart' as http;
import 'package:provider/provider.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/setup_screen.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/kakao_owner.dart';
import '../support/pump_until.dart';
import '../support/selfhost_client_fixture.dart';
import '../support/server_db_fixture.dart';

late String _path;
late Directory _fixtureDir;

/// 앱 백업 원본(주인 = 지금 로그인한 시험 계정, 신고 1건). 시험마다 복사해 쓴다.
late String _templateBackup;

class _RecordingProvider extends ReportProvider {
  _RecordingProvider(this.events);

  final List<String> events;

  @override
  Future<void> prepareStandaloneAccount(
    String username, {
    Future<bool> Function()? confirmAccountReset,
  }) async {
    events.add('verify-account');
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

/// 실제 확인자(가짜 카카오 뒷면)를 감싸 가져오기 확인 횟수를 센다.
/// 시험이 고르는 앞의 [wrongPurposeFirst]번은 다른 목적의 티켓을 민다 — 진짜
/// 티켓이지만 적용 진입의 대조에서 거절된다(실패 → '다시 시도' 경로).
/// [cancelImport]면 가져오기 직전 확인에서 카카오 로그인을 취소한다.
class _ImportOwner implements LocalOwnerIdentity {
  final DirectKakaoOwner _real = DirectKakaoOwner(
    backend: FakeDirectKakaoBackend(),
    nativeAppKey: 'test-key',
  );
  int importVerifies = 0;
  int wrongPurposeFirst = 0;
  bool cancelImport = false;

  @override
  Future<LocalOwnerResult> verify({
    required LocalOwnerInteraction interaction,
    required bool Function() current,
    Future<Object?> Function()? databaseScope,
  }) => _real.verify(interaction: acceptTestOwner, current: current);

  @override
  Future<bool> accept(
    LocalOwnerVerified result, {
    required Future<bool> Function() current,
    Future<bool> Function()? recordOwner,
  }) => _real.accept(result, current: current, recordOwner: recordOwner);

  @override
  Future<String?> currentKakaoId() => _real.currentKakaoId();

  @override
  Future<ImportOwnerTicket?> verifyForImport({
    required ImportPurpose purpose,
    required String sourcePath,
    required LocalOwnerInteraction interaction,
    required bool Function() current,
    Future<Object?> Function()? databaseScope,
  }) async {
    importVerifies++;
    if (cancelImport) {
      // 실제 확인자가 취소를 null로 바꾸는 경로를 탄다.
      final cancelling = DirectKakaoOwner(
        backend: FakeDirectKakaoBackend()
          ..loginError = PlatformException(code: 'CANCELED'),
        nativeAppKey: 'test-key',
      );
      return cancelling.verifyForImport(
        purpose: purpose,
        interaction: acceptTestOwner,
        current: current,
        sourcePath: sourcePath,
      );
    }
    final minted = importVerifies <= wrongPurposeFirst
        ? (purpose == ImportPurpose.serverImport
              ? ImportPurpose.backupRestore
              : ImportPurpose.serverImport)
        : purpose;
    return _real.verifyForImport(
      purpose: minted,
      sourcePath: sourcePath,
      interaction: acceptTestOwner,
      current: current,
    );
  }
}

/// 시험 동안 한 번이라도 보인 화면 문구(안내는 사라지므로 기다리는 동안 모은다).
final _seen = <String>{};
void _collectTexts(WidgetTester tester) {
  for (final t in tester.widgetList<Text>(find.byType(Text))) {
    final d = t.data;
    if (d != null) _seen.add(d);
  }
}

bool _sawText(String part) => _seen.any((d) => d.contains(part));

void main() {
  late List<String> events;
  late Directory dbDir;
  useTestKakaoAccount();

  late Directory templateDir;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    // 앱 백업 원본은 따로 만든 개인 DB에서 내보낸다(시험 DB 폴더와 분리).
    SharedPreferences.setMockInitialValues({});
    templateDir = await Directory.systemTemp.createTemp('setup-import-template-');
    await databaseFactory.setDatabasesPath(templateDir.path);
    final live = await LocalDbService.db;
    await stampOwner(live);
    await live.insert('reports', {
      'ID': 's1',
      '신고번호': 'SPP-1',
      '신고명': '가져온 신고',
      '위반장소': '서울',
      'category': 'traffic',
    });
    _templateBackup = '${templateDir.path}/backup_template.db';
    await LocalDbService.exportBackup(_templateBackup);
    await LocalDbService.closeDb();
    dbDir = await Directory.systemTemp.createTemp('setup-import-db-');
    await databaseFactory.setDatabasesPath(dbDir.path);
  });

  tearDownAll(() async {
    await LocalDbService.closeDb();
    dbDir.deleteSync(recursive: true);
    templateDir.deleteSync(recursive: true);
  });

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    events = [];
    _seen.clear();
    // 실제 앱 백업 파일(주인 = 지금 로그인한 시험 계정, 신고 1건).
    _fixtureDir = Directory.systemTemp.createTempSync('setup-import-');
    _path = '${_fixtureDir.path}/backup_1.db';
    File(_templateBackup).copySync(_path);
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.pendingDbImport: 'copy:$_path',
    });
    SetupScreen.standaloneLoginOverride = (u, p) async => events.add('login');
    var owner = false;
    SetupScreen.ownerCheckOverride = (_) async => owner ? 'ok' : 'empty';
    SetupScreen.ownerAdoptOverride = (_) async {
      owner = true;
      return 'ok';
    };
  });

  tearDown(() {
    try {
      _fixtureDir.deleteSync(recursive: true);
    } catch (_) {}
    SetupScreen.standaloneLoginOverride = null;
    SetupScreen.ownerCheckOverride = null;
    SetupScreen.ownerAdoptOverride = null;
  });

  Future<String?> pendingRaw() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(AppPrefsKeys.pendingDbImport);
  }

  // 실제 I/O(runAsync)와 가짜 시간을 함께 보낸다. 화면 작업의 타이머가 깨어나고
  // 파일 잠금을 쥔 가져오기가 끝나게 한다.
  Future<void> settle(WidgetTester tester, {int rounds = 10}) async {
    for (var i = 0; i < rounds; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 100));
      _collectTexts(tester);
    }
  }

  // 가져오기가 끝(모드 켜짐·실패 대화상자·대기 유지 안내)에 닿을 때까지 기다린다.
  Future<void> settleImport(
    WidgetTester tester, {
    bool stopOnKept = true,
  }) async {
    for (var i = 0; i < 1000; i++) {
      _collectTexts(tester);
      if (events.any((e) => e.startsWith('activate:')) ||
          find.text('DB 가져오기 실패').evaluate().isNotEmpty ||
          (stopOnKept && _sawText('다시 로그인하면 다시 시도해요'))) {
        break;
      }
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  /// 화면 작업(가짜 시간 영역)이 시작한 DB 파일 작업이 끝나고 연결이 닫히기를,
  /// 실제 I/O와 가짜 시간을 함께 보내며 기다린다. 가져오기는 파일 잠금을 쥐므로
  /// 끝나기 전에 시험이 끝나면 다음 시험의 가져오기가 그 잠금을 영영 기다린다.
  Future<void> closeDbInScreenZone(WidgetTester tester) async {
    var done = false;
    Object? error;
    // 가져오기는 공용 저장소(community.db)도 연다. 이 연결도 같은 영역에서 닫는다
    // (다음 시험이 앞 시험 영역의 연결을 이어 쓰면 응답이 오지 않는다).
    unawaited(
      LocalDbService.closeDb()
          .then(
            (_) => CommunityStore.closeForTest('${dbDir.path}/community.db'),
          )
          .then(
            (_) => done = true,
            onError: (Object e) {
              error = e;
              done = true;
            },
          ),
    );
    for (var i = 0; i < 1000 && !done; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(done, isTrue, reason: 'DB 작업이 끝나 연결을 닫았다');
    expect(error, isNull);
  }

  /// 앞 시험의 개인 DB 파일을 지운다(연결은 각 시험 끝에 닫았다).
  Future<void> freshPersonalDb(WidgetTester tester) async {
    await closeDbInScreenZone(tester);
    await tester.runAsync(() async {
      for (final f in dbDir.listSync()) {
        f.deleteSync(recursive: true);
      }
      // OWNER: a NEW community store needs its original creation record under a
      // confirmed root, which a host test has no platform root for
      // (rootUnavailable). Create it here with an explicit test root, as OWNER's
      // own tests do, and close it; the import's default open then reopens the
      // existing file (no root needed), like a phone after its first start.
      final community = '${dbDir.path}/community.db';
      await CommunityStore.open(
        path: community,
        scopeRoot: '${dbDir.path}/creation-scope',
      );
      await CommunityStore.closeForTest(community);
    });
  }

  /// 폰 DB의 신고명들. 화면 작업이 쥔 파일 작업이 끝나게 먼저 기다린 뒤, 앱의
  /// 정적 DB 연결(가짜 시간 영역에서 열렸을 수 있다)을 거치지 않고 파일을 읽기
  /// 전용으로 직접 연다. 파일이 없으면 가져온 것이 없다.
  Future<List<String>> importedNames(WidgetTester tester) async {
    await settle(tester, rounds: 30);
    await closeDbInScreenZone(tester);
    return (await tester.runAsync(() async {
      final path = await LocalDbService.getDbPath();
      if (!File(path).existsSync()) return <String>[];
      final db = await databaseFactory.openDatabase(
        path,
        options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
      );
      try {
        final tables = await db.query(
          'sqlite_master',
          where: "type='table' AND name='reports'",
        );
        if (tables.isEmpty) return <String>[];
        final rows = await db.query('reports', columns: ['신고명']);
        return [for (final r in rows) r['신고명'] as String];
      } finally {
        await db.close();
      }
    }))!;
  }

  Future<void> login(
    WidgetTester tester,
    LocalOwnerIdentity identity, {
    bool fresh = true,
    bool stopOnKept = true,
  }) async {
    if (fresh) await freshPersonalDb(tester);
    await tester.binding.setSurfaceSize(const Size(900, 2400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final provider = _RecordingProvider(events);
    addTearDown(provider.dispose);
    await tester.pumpWidget(
      ChangeNotifierProvider<ReportProvider>.value(
        value: provider,
        child: MaterialApp(
          home: SetupScreen(
            initialMode: AppMode.standalone,
            localOwnerIdentity: identity,
          ),
        ),
      ),
    );
    await tester.enterText(find.widgetWithText(TextField, '아이디'), 'user');
    await tester.enterText(find.widgetWithText(TextField, '비밀번호'), 'pw');
    await tester.enterText(
      find.widgetWithText(TextField, '휴대폰번호'),
      '010-1234-5678',
    );
    await tester.ensureVisible(find.text('로그인'));
    await tester.pump();
    await tester.tap(find.text('로그인'));
    await settleImport(tester, stopOnKept: stopOnKept);
    await settle(tester);
  }

  testWidgets('the verified ticket imports the DB before the Standalone mode '
      'is activated and clears the action only after success', (tester) async {
    final identity = _ImportOwner();
    await login(tester, identity);

    expect(
      find.text('DB 가져오기 실패'),
      findsNothing,
      reason: '화면이 민 티켓으로 적용하면 진입 대조를 통과한다',
    );
    expect(events, ['login', 'verify-account', 'activate:user']);
    expect(identity.importVerifies, 1, reason: '가져오기 직전에 한 번 확인한다');
    expect(await pendingRaw(), isNull);
    expect(_sawText('백업을 복원했어요.'), isTrue);
    expect(await importedNames(tester), ['가져온 신고']);
  });

  testWidgets('a rejected ticket keeps the action and does not activate the '
      'mode; retry verifies again and imports once with the new ticket', (
    tester,
  ) async {
    final identity = _ImportOwner()..wrongPurposeFirst = 1;
    await login(tester, identity);

    expect(find.text('DB 가져오기 실패'), findsOneWidget);
    expect(find.textContaining(_path), findsOneWidget);
    expect(events, ['login', 'verify-account'], reason: '가져오기 전에는 모드를 켜지 않는다');
    expect(await pendingRaw(), 'copy:$_path', reason: '실패하면 지우지 않는다');

    // 뒤로가기로 닫히지 않는다(결정 없이 모드가 켜지면 안 된다).
    await tester.binding.handlePopRoute();
    await settle(tester);
    expect(find.text('DB 가져오기 실패'), findsOneWidget);

    await tester.tap(find.text('다시 시도'));
    // 닫히는 대화상자가 실제로 사라진 뒤에 다음 결과(모드 켜짐·다시 실패)를 기다린다.
    await pumpUntil(
      tester,
      () => find.text('DB 가져오기 실패').evaluate().isEmpty,
      reason: 'import failure dialog closed',
    );
    expect(find.text('DB 가져오기 실패'), findsNothing);
    await settleImport(tester);
    await settle(tester);

    expect(identity.importVerifies, 2, reason: '다시 시도는 다시 확인해 새 티켓을 민다');
    expect(find.text('DB 가져오기 실패'), findsNothing);
    expect(events, ['login', 'verify-account', 'activate:user']);
    expect(await pendingRaw(), isNull);
    expect(await importedNames(tester), ['가져온 신고']);
  });

  testWidgets('cancelled import verification keeps the action and imports '
      'nothing; the next login verifies again and imports once', (
    tester,
  ) async {
    final identity = _ImportOwner()..cancelImport = true;
    await login(tester, identity);

    expect(identity.importVerifies, 1);
    expect(_sawText('카카오 로그인을 취소했어요'), isTrue);
    expect(find.text('DB 가져오기 실패'), findsNothing, reason: '적용에 들어가지 않는다');
    // 순서: 입력 검사 → 계정 준비 → 카카오 확인. 확인을 취소하면 적용하지 않고
    // 모드도 켜지 않는다.
    expect(events, ['login', 'verify-account'], reason: '모드를 켜지 않는다');
    expect(await pendingRaw(), 'copy:$_path', reason: '대기는 남긴다');
    expect(await importedNames(tester), isEmpty, reason: '가져오기 0');

    // 다음 로그인: 가져오기 직전에 다시 확인해 새 티켓으로 한 번 적용한다.
    identity.cancelImport = false;
    events.clear();
    _seen.clear();
    // 앞 시도의 '다음 로그인에서 다시 시도' 안내가 화면에 남아 있으므로 그것으로
    // 기다림을 끝내지 않는다(모드 켜짐·실패 대화상자까지 기다린다).
    await login(tester, identity, fresh: false, stopOnKept: false);
    expect(identity.importVerifies, 2, reason: '다시 확인했다');
    expect(events.last, 'activate:user');
    expect(await pendingRaw(), isNull);
    expect(await importedNames(tester), ['가져온 신고']);
  });

  testWidgets('discard removes the action, says the backup was not imported '
      'and starts with an empty DB', (tester) async {
    final identity = _ImportOwner()..wrongPurposeFirst = 99;
    await login(tester, identity);

    expect(find.text('DB 가져오기 실패'), findsOneWidget);
    await tester.tap(find.text('가져오지 않고 계속'));
    await settle(tester);

    expect(identity.importVerifies, 1, reason: '버리면 다시 확인하지 않는다');
    expect(events, ['login', 'verify-account', 'activate:user']);
    expect(await pendingRaw(), isNull);
    expect(find.text('선택한 백업을 가져오지 않고 계속해요.'), findsOneWidget);
    expect(await importedNames(tester), isEmpty);
  });

  // 쓸 수 없는 대기 파일(앱 백업이 아닌 예전 PC DB)은 실제 입력 검사에서 걸려
  // 카카오 확인·계정 준비를 하기 전에 거절된다. 입력 검사를 빼면 계정 준비와
  // 카카오 확인이 먼저 돌아 이 시험이 실패한다.
  testWidgets(
    'an unusable pending file is refused by the input check before Kakao '
    'verification and account preparation, and is kept until discarded',
    (tester) async {
      final pc = '${_fixtureDir.path}/old_pc.db';
      await tester.runAsync(() async {
        final db = await openServerSchemaDb(pc);
        await stampOwner(db, table: 'mysafety_sync_meta');
        await insertServerReport(db, {
          'ID': 'pc1',
          '신고번호': 'SPP-PC',
          '신고명': 'PC 자료',
          'category': 'traffic',
        });
        await db.close();
      });
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.pendingDbImport: 'copy:$pc',
      });
      final identity = _ImportOwner();
      await login(tester, identity);
      expect(events, ['login'], reason: '계정 준비 전에 거절');
      expect(identity.importVerifies, 0, reason: '쓸 수 없는 파일로 카카오 확인을 묻지 않는다');
      expect(find.text('DB 가져오기 실패'), findsOneWidget);
      expect(find.text('이 앱에서 만든 백업 파일만 가져올 수 있어요.'), findsOneWidget);
      expect(await pendingRaw(), 'copy:$pc', reason: '버릴 때까지 남긴다');
      await tester.tap(find.text('가져오지 않고 계속'));
      await settle(tester);
      expect(events, ['login', 'activate:user']);
      expect(identity.importVerifies, 0);
      expect(await pendingRaw(), isNull);
      expect(await importedNames(tester), isEmpty);
    },
  );

  testWidgets(
    'D178 legacy convert refusal comes before Kakao import verification, '
    'account preparation and initialization confirmation',
    (tester) async {
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.pendingDbImport: 'convert:$_path',
      });
      final identity = _ImportOwner();
      await login(tester, identity);
      expect(events, ['login']);
      expect(identity.importVerifies, 0, reason: '거절할 입력으로 카카오 확인을 묻지 않는다');
      expect(find.text('이 앱에서 만든 백업 파일만 가져올 수 있어요.'), findsOneWidget);
      expect(find.text('DB 가져오기 실패'), findsOneWidget);
      expect(await pendingRaw(), 'convert:$_path');
      await tester.tap(find.text('가져오지 않고 계속'));
      await settle(tester);
      expect(events, ['login', 'activate:user']);
      expect(identity.importVerifies, 0);
      expect(await pendingRaw(), isNull);
      expect(await importedNames(tester), isEmpty, reason: '변환·복원 없음');
    },
  );

  // SQ-B09: 서버 연결 확인 중 화면을 닫으면 응답 뒤 setState 하지 않는다.
  testWidgets('SQ-B09 leaving the server setup during the connection check '
      'does not call setState after dispose', (tester) async {
    resetSelfhostFixture();
    final release = Completer<void>();
    await http.runWithClient(
      () async {
        final provider = _RecordingProvider(events);
        addTearDown(provider.dispose);
        await tester.pumpWidget(
          ChangeNotifierProvider<ReportProvider>.value(
            value: provider,
            child: MaterialApp(
              home: Builder(
                builder: (context) => TextButton(
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) =>
                          const SetupScreen(initialMode: AppMode.server),
                    ),
                  ),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.widgetWithText(TextField, '서버 URL'),
          'https://fixture.test',
        );
        await tester.enterText(
          find.widgetWithText(TextField, 'API Key'),
          'synthetic',
        );
        await tester.tap(find.text('연결 확인 후 시작하기'));
        await tester.pump();
        await tester.binding.handlePopRoute();
        await settle(tester);
        expect(find.byType(SetupScreen), findsNothing);
        release.complete();
        await settle(tester);
        expect(tester.takeException(), isNull);
      },
      () => selfhostMockClient((request) async {
        await release.future;
        return http.Response('{}', 500);
      }),
    );
  });

  testWidgets('Demo asks before dropping a pending backup import', (
    tester,
  ) async {
    final provider = _RecordingProvider(events);
    addTearDown(provider.dispose);
    await tester.pumpWidget(
      ChangeNotifierProvider<ReportProvider>.value(
        value: provider,
        child: const MaterialApp(
          home: SetupScreen(initialMode: AppMode.standalone),
        ),
      ),
    );
    await tester.ensureVisible(find.text('Demo 보기'));
    await tester.tap(find.text('Demo 보기'));
    await settle(tester);

    expect(find.text('백업 가져오기 취소'), findsOneWidget);
    expect(find.textContaining('필요 없어진 앱 사본은 정리하고'), findsOneWidget);
    await tester.tap(find.text('돌아가기'));
    await settle(tester);

    expect(find.text('백업 가져오기 취소'), findsNothing);
    expect(events, isEmpty, reason: 'Demo 로 들어가지 않는다');
    expect(await pendingRaw(), 'copy:$_path', reason: '돌아가면 가져오기를 남긴다');
  });
}
