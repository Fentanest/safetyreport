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
  await tester.pumpAndSettle();
  _collectTexts(tester);
  return (await tester.runAsync(
    () async => (await (await LocalDbService.db).query(
      'reports',
      where: 'ID = ?',
      whereArgs: ['s1'],
    )).single['신고명'] as String,
  ))!;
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
    for (final label in ['카카오톡으로 로그인', '이 계정 연결하기']) {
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
        () => Future<void>.delayed(Duration.zero),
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
}
