// M4 값 시험(티켓 흐름): 되돌리기는 직전 직접 확인의 일회용 티켓으로만 돈다.
// 확인 취소·실패면 가져오기 함수 호출 0(DB 그대로, 새로고침 0 — hang이 아니라 값으로),
// 성공이면 1회. 실제 화면 흐름 + 실제 issuer(가짜 backend)로 단언한다.
// 변이(guard `if (revertTicket == null ...) return;` 삭제)를 죽인다.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart'
    show FlutterSecureStorage;
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:file_picker/file_picker.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/settings_screen.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../support/kakao_owner.dart';
import '../support/server_db_fixture.dart';

class _Provider extends ReportProvider {
  int refreshes = 0;

  @override
  AppMode get appMode => AppMode.standalone;

  @override
  bool get isStandaloneDemo => false;

  @override
  Future<void> refreshAll() async => refreshes++;

  @override
  void reevaluateDbOptimize() {}
}

/// 이 앱의 백업 파일(주인 = 시험 계정, 신고 s1 이름 [name]). D178 뒤 남은 입력은
/// 앱 백업뿐이다. 지금 DB는 주인 표식 말고는 바꾸지 않는다(백업 사본만 고친다).
Future<void> _makeMobileBackup(String path, String name) async {
  await stampOwner(await LocalDbService.db);
  await LocalDbService.exportBackup(path);
  final backup = await openDatabase(path, singleInstance: false);
  await backup.delete('reports');
  await backup.insert('reports', {
    'ID': 's1',
    '신고번호': 'SPP-1',
    '신고명': name,
    '위반장소': '서울',
    'category': 'traffic',
  });
  await backup.close();
}

/// 시험 동안 한 번이라도 보인 화면 문구. 안내(스낵바)는 몇 초 뒤 사라지고 앞 안내 뒤에
/// 줄을 서므로, 기다리는 루프마다 모은다.
final _seen = <String>{};
void _collectTexts(WidgetTester tester) {
  for (final t in tester.widgetList<Text>(find.byType(Text))) {
    final d = t.data;
    if (d != null) _seen.add(d);
  }
}

bool _sawText(String part) => _seen.any((d) => d.contains(part));

/// 화면이 시작한 DB 교체가 있으면 먼저 끝나게 한 뒤 읽는다. 교체는 화면 영역(가짜 시간)에서
/// 파일 잠금을 쥐므로, 화면을 그리지 않고 곧바로 DB를 열면 서로 기다려 시험이 멈춘다.
/// (확인 결과를 무시하는 변이가 실제 교체를 시작해도 멈추지 않고 값으로 떨어지게 한다.)
Future<String> _reportName(WidgetTester tester) async {
  for (var i = 0; i < 100; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 100));
    _collectTexts(tester);
  }
  return (await tester.runAsync(
    () async => (await (await LocalDbService.db).query(
      'reports',
      where: 'ID = ?',
      whereArgs: ['s1'],
    )).single['신고명'] as String,
  ))!;
}

/// 앱 지원 폴더(가져오기 준비 사본 자리)만 시험 폴더로 준다.
class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
}

/// 플랫폼 파일 고르기 시험 구현: 파일 하나를 고른다(제품 코드는 그대로 FilePicker를 부른다).
/// D178 뒤 복원은 한 파일 고르기(pickFile)만 쓴다.
class _OnePicker extends FilePickerPlatform {
  _OnePicker(this.path);
  final String path;
  @override
  Future<PlatformFile?> pickFile({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async => _PickedFile(path);
}

/// 디스크의 실제 파일 하나(화면은 이름·경로만 쓴다).
final class _PickedFile extends PlatformFile {
  _PickedFile(this._path);
  final String _path;
  @override
  String get name => _path.split('/').last;
  @override
  Uri get uri => Uri.file(_path);
  @override
  get xFile => throw UnimplementedError('not used by the restore entry');
  @override
  int? lengthSync() => File(_path).lengthSync();
  @override
  Future<int?> length() async => File(_path).length();
  @override
  Future<Uint8List> readAsBytes() => File(_path).readAsBytes();
  @override
  Stream<Uint8List> readAsByteStream() =>
      File(_path).openRead().map(Uint8List.fromList);
}

/// 실제 issuer + 가짜 backend의 직접 확인자. 시험마다 새 backend를 쓴다.
DirectKakaoOwner _owner(FakeDirectKakaoBackend backend) =>
    DirectKakaoOwner(backend: backend, nativeAppKey: 'test-key');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  late Directory dir;
  useTestKakaoAccount();

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = await Directory.systemTemp.createTemp('sr_revert_verify_');
    await databaseFactory.setDatabasesPath(dir.path);
    PackageInfo.setMockInitialValues(
      appName: 'safetyreport',
      packageName: 'x',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
    );
  });
  tearDownAll(() async {
    await LocalDbService.closeDb();
    dir.deleteSync(recursive: true);
  });

  Finder revertButton() => find.text('직전 DB 로 되돌리기');

  Future<_Provider> pumpScreenOnly(
    WidgetTester tester, {
    LocalOwnerIdentity? identity,
  }) async {
    SharedPreferences.setMockInitialValues({});
    await tester.runAsync(() async {
      await LocalDbService.closeDb();
      for (final f in dir.listSync().whereType<File>()) {
        f.deleteSync();
      }
      final a = '${dir.path}/a.db', b = '${dir.path}/b.db';
      await _makeMobileBackup(a, 'A');
      await _makeMobileBackup(b, 'B');
      await restoreFreshDb(a);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await restoreFreshDb(b);
    });
    final provider = _Provider();
    addTearDown(provider.dispose);
    await tester.binding.setSurfaceSize(const Size(900, 4000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      ChangeNotifierProvider<ReportProvider>.value(
        value: provider,
        child: MaterialApp(
          home: SettingsScreen(localOwnerIdentity: identity),
        ),
      ),
    );
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 300)),
    );
    await tester.pump();
    return provider;
  }

  Future<_Provider> pumpRevertScreen(
    WidgetTester tester, {
    LocalOwnerIdentity? identity,
  }) async {
    final provider = await pumpScreenOnly(tester, identity: identity);
    expect(revertButton(), findsOneWidget);
    await tester.ensureVisible(revertButton());
    await tester.tap(revertButton());
    await tester.pumpAndSettle();
    return provider;
  }

  Future<void> chooseAndAcceptKakao(WidgetTester tester) async {
    for (final label in ['카카오톡으로 로그인', '이 계정을 자료 주인으로 사용']) {
      final action = label == '카카오톡으로 로그인'
          ? find.widgetWithText(TextButton, label)
          : find.widgetWithText(FilledButton, label);
      final visible = action.hitTestable();
      if (visible.evaluate().isNotEmpty) {
        await tester.tap(visible);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
      }
    }
  }

  Future<void> confirmDialog(WidgetTester tester) async {
    _seen.clear();
    await tester.tap(find.widgetWithText(FilledButton, '되돌리기'));
    for (var i = 0; i < 40; i++) {
      await chooseAndAcceptKakao(tester);
      _collectTexts(tester);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      // 실제 I/O와 함께 가짜 시간도 보낸다(화면 작업의 타이머가 깨어나게).
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.pump(const Duration(milliseconds: 100));
  }

  Future<void> waitRefreshes(_Provider provider, WidgetTester tester) async {
    final started = DateTime.now();
    var loops = 0;
    for (var i = 0; i < 1000 && provider.refreshes == 0; i++) {
      loops++;
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      // 화면이 띄운 작업의 타이머는 가짜 시간에서 돈다 — 실제 I/O와 함께 가짜 시간도
      // 보낸다(보내지 않으면 DB 닫기가 그 작업을 영원히 기다려 시험이 멈춘다).
      await tester.pump(const Duration(milliseconds: 100));
      _collectTexts(tester);
    }
    // 진단만(시험이 실패할 때만 보임): 기다림이 끝났을 때의 상태. 다음 실패에서 복원이
    // 거절됐는지(안내 문구), 오류였는지, 아직 진행 중이었는지를 가른다.
    printOnFailure(
      'waitRefreshes: refreshes=${provider.refreshes} loops=$loops '
      'real=${DateTime.now().difference(started).inMilliseconds}ms seen=${_seen.toList()}',
    );
  }

  testWidgets('cancelled verify performs no revert', (tester) async {
    final backend = FakeDirectKakaoBackend()
      ..loginError = PlatformException(code: 'CANCELED');
    final provider = await pumpRevertScreen(
      tester,
      identity: _owner(backend),
    );
    await confirmDialog(tester);
    expect(provider.refreshes, 0, reason: '취소면 되돌리기를 부르지 않는다');
    // guard 제거 변이면 티켓 없이 진입해 거절 오류가 뜬다 — 진입 시도 자체가 없어야 한다.
    expect(await _reportName(tester), 'B', reason: 'DB는 그대로다');
    expect(_sawText('되돌리지 못했어요'), isFalse);
  });

  testWidgets('failed verify performs no revert', (tester) async {
    final backend = FakeDirectKakaoBackend()
      ..loginError = const SocketException('offline fixture');
    final provider = await pumpRevertScreen(
      tester,
      identity: _owner(backend),
    );
    await confirmDialog(tester);
    expect(provider.refreshes, 0, reason: '실패면 되돌리기를 부르지 않는다');
    expect(await _reportName(tester), 'B', reason: 'DB는 그대로다');
    expect(_sawText('되돌리지 못했어요'), isFalse);
  });

  testWidgets('verified owner performs the revert once', (tester) async {
    final provider = await pumpRevertScreen(
      tester,
      identity: _owner(FakeDirectKakaoBackend()),
    );
    await confirmDialog(tester);
    await waitRefreshes(provider, tester);
    expect(provider.refreshes, greaterThan(0));
    expect(await _reportName(tester), 'A', reason: '성공이면 되돌리기 1회');
  });

  // 3회차 지적(3회째): 복원(_restoreDb)은 파일 고르기로 시작해 값 시험이 없었다
  // (소스 문자열 시험뿐). 플랫폼 파일 고르기만 시험 구현으로 바꾸고, 화면의 복원
  // 진입 전체를 탄다: 확인 취소·실패면 가져오기 0(DB 그대로), 성공이면 1회.
  // 재시도 때는 새로 확인해 새 티켓을 받는다(앞의 실패가 남지 않는다).
  Future<_Provider> pumpRestore(
    WidgetTester tester, {
    required LocalOwnerIdentity identity,
    Future<void> Function(String path)? makeInput,
  }) async {
    final provider = await pumpScreenOnly(tester, identity: identity);
    final c = '${dir.path}/c.db';
    await tester.runAsync(() => (makeInput ?? (p) => _makeMobileBackup(p, 'C'))(c));
    final previousPicker = FilePickerPlatform.instance;
    final previousPaths = PathProviderPlatform.instance;
    FilePickerPlatform.instance = _OnePicker(c);
    PathProviderPlatform.instance = _Paths('${dir.path}/support');
    addTearDown(() {
      FilePickerPlatform.instance = previousPicker;
      PathProviderPlatform.instance = previousPaths;
    });
    return provider;
  }

  Future<void> tapRestore(WidgetTester tester) async {
    // 앞의 실제 I/O(runAsync) 뒤 화면을 한 번 그린 다음 버튼을 찾는다.
    await tester.pump();
    await tester.ensureVisible(find.text('DB 복원 (업로드)'));
    await tester.tap(find.text('DB 복원 (업로드)'));
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      // 실제 I/O와 함께 가짜 시간도 보낸다(화면 작업의 타이머가 깨어나게).
      await tester.pump(const Duration(milliseconds: 100));
    }
    _seen.clear();
    // Exercise the enabled confirmation callback without making this storage
    // test depend on the timing of the dialog's entrance animation.
    final button = find.widgetWithText(FilledButton, '복원 시작');
    expect(button, findsOneWidget);
    final confirm = tester.widget<FilledButton>(button).onPressed;
    expect(confirm, isNotNull);
    confirm!();
    await tester.pump(const Duration(milliseconds: 300));
    final restoredControl = find.text('DB 복원 (업로드)');
    for (var i = 0; i < 600 && restoredControl.evaluate().isEmpty; i++) {
      await chooseAndAcceptKakao(tester);
      _collectTexts(tester);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      // 실제 I/O와 함께 가짜 시간도 보낸다(화면 작업의 타이머가 깨어나게).
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(restoredControl, findsOneWidget, reason: 'Seen: $_seen');
    await tester.pump(const Duration(milliseconds: 300));
  }

  testWidgets('restore: cancelled verify imports nothing', (tester) async {
    final backend = FakeDirectKakaoBackend()
      ..loginError = PlatformException(code: 'CANCELED');
    final provider = await pumpRestore(tester, identity: _owner(backend));
    await tapRestore(tester);
    expect(provider.refreshes, 0, reason: '취소면 가져오기를 부르지 않는다');
    expect(await _reportName(tester), 'B', reason: 'DB는 그대로다');
    expect(_sawText('DB를 복원하지 못했어요'), isFalse);
  });

  testWidgets('restore: failed verify imports nothing', (tester) async {
    final backend = FakeDirectKakaoBackend()
      ..loginError = const SocketException('offline fixture');
    final provider = await pumpRestore(tester, identity: _owner(backend));
    await tapRestore(tester);
    expect(provider.refreshes, 0, reason: '실패면 가져오기를 부르지 않는다');
    expect(await _reportName(tester), 'B');
    expect(_sawText('DB를 복원하지 못했어요'), isFalse);
  });

  // D178: 앱 백업이 아닌 파일(예전 PC DB)은 카카오 확인을 묻기 전에 거절한다.
  testWidgets('restore: a PC DB is refused before Kakao verification', (
    tester,
  ) async {
    final backend = FakeDirectKakaoBackend()
      ..loginError = StateError('verify must not be asked');
    final provider = await pumpRestore(
      tester,
      identity: _owner(backend),
      makeInput: (path) async {
        final pc = await openServerSchemaDb(path);
        await stampOwner(pc, table: 'mysafety_sync_meta');
        await insertServerReport(pc, {
          'ID': 's1',
          '신고번호': 'SPP-1',
          '신고명': 'PC',
          'category': 'traffic',
        });
        await pc.close();
      },
    );
    await tapRestore(tester);
    expect(provider.refreshes, 0);
    expect(await _reportName(tester), 'B', reason: 'DB는 그대로다');
    expect(_sawText('이 앱에서 만든 백업 파일만 가져올 수 있어요'), isTrue);
    expect(_sawText('verify must not be asked'), isFalse, reason: '확인을 묻지 않았다');
  });

  testWidgets('restore: retry after a cancel verifies again and imports once', (
    tester,
  ) async {
    final backend = FakeDirectKakaoBackend()
      ..loginError = PlatformException(code: 'CANCELED');
    final provider = await pumpRestore(tester, identity: _owner(backend));
    await tapRestore(tester);
    expect(await _reportName(tester), 'B');
    // 두 번째 시도: 확인이 성공하면 새 티켓으로 한 번 들어간다.
    expect(backend.attempts.length, 1);
    backend.loginError = null;
    await tapRestore(tester);
    expect(backend.attempts.length, 2);
    await waitRefreshes(provider, tester);
    expect(provider.refreshes, greaterThan(0));
    expect(await _reportName(tester), 'C', reason: '성공이면 가져오기 1회');
  });
}
