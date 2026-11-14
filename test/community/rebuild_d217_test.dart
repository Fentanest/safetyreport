// D217: rebuild factory 배선 — 로컬 개인 확인·공유 상태·공유 wake 주입.
// 계약 파일 verbatim 반입 + 생성자 변경은 손대지 않는다(상태 파일에 md5 기록).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/rebuild/community_rebuild.dart';
import 'package:safetyreport/community/rebuild/rebuild_contract.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/main.dart' show standaloneRebuild;
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Provider extends ReportProvider {
  _Provider(this.username);
  final String username;
  @override
  String get standaloneUsername => username;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory dir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('rebuild-d217-');
    await databaseFactory.setDatabasesPath(dir.path);
    const storage = FlutterSecureStorage();
    await storage.write(
      key: 'official_session_v1',
      value: const OfficialSession(
        token: 't',
        username: 'user1',
        epoch: 'e1',
        cookies: {'JSESSIONID': 'j'},
      ).encode(),
    );
  });

  tearDown(() async {
    SharingScope.resetForTest();
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  Future<CommunityStore> openStore() => CommunityStore.open(
    path: '${dir.path}/community.db',
    factory: databaseFactoryFfi,
  );

  Future<void> closeStore(CommunityStore store) =>
      CommunityStore.closeForTest('${dir.path}/community.db');

  test('factory wires injected personal check, sharing and wake', () async {
    final store = await openStore();
    addTearDown(() => closeStore(store));
    var checks = 0;
    var wakes = 0;
    final sharing = SharingStatusService();
    final rebuild = standaloneRebuild(
      store,
      _Provider('user1'),
      personalCheck: () async {
        checks++;
        return RebuildPersonalAccess.ready;
      },
      sharing: sharing,
      onSharingPending: (_) {
        wakes++;
      },
    );
    expect(identical(rebuild.sharing, sharing), isTrue);
    expect(await rebuild.personalCheck!(), RebuildPersonalAccess.ready);
    expect(checks, 1);
    rebuild.onSharingPending?.call('run-1');
    expect(wakes, 1);
  });

  test('default personal check maps login and owner states without server', () async {
    final store = await openStore();
    addTearDown(() => closeStore(store));
    // 공식 계정 없음 → 로그인부터.
    var rebuild = standaloneRebuild(store, _Provider(''));
    expect(
      await rebuild.personalCheck!(),
      RebuildPersonalAccess.loginRequired,
    );
    // 주인 기록 없음 → 주인 확인부터. 서버 요청 0.
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(AppPrefsKeys.appMode, 'standalone');
    await prefs.setString(AppPrefsKeys.standaloneUsername, 'user1');
    await prefs.setString('official_session_epoch', 'e1');
    rebuild = standaloneRebuild(store, _Provider('user1'));
    expect(
      await rebuild.personalCheck!(),
      RebuildPersonalAccess.ownerRequired,
    );
  });

  test('default sharing is the assembled scope service', () async {
    final store = await openStore();
    addTearDown(() => closeStore(store));
    SharingScope.resetForTest();
    final service = SharingStatusService();
    SharingScope.install(service);
    final rebuild = standaloneRebuild(store, _Provider('user1'));
    expect(identical(rebuild.sharing, service), isTrue);
  });

  test('contract separates personal completion from sharing confirmation', () {
    const done = RebuildResult(
      personal: RebuildPersonalOutcome.completed,
      sharing: RebuildSharingProgress(
        RebuildSharingPhase.pending,
        reasonCode: 'authenticationRequired',
      ),
    );
    expect(done.personalComplete, isTrue);
    expect(done.sharing.confirmed, isFalse);
    const undone = RebuildResult(
      personal: RebuildPersonalOutcome.incomplete,
      sharing: RebuildSharingProgress(RebuildSharingPhase.confirmed),
    );
    expect(undone.personalComplete, isFalse);
    expect(undone.sharing.confirmed, isTrue);
  });
}
