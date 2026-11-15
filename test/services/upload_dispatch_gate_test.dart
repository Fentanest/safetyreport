// P2-4(b): 주기·자정·복구·재개·원본 보충·철회 재시도 예약 작업도 공유 판정 문
// 뒤에 둔다. 미선택 폰은 업로드 gate 확인·전송을 시작하지 않는다(206 요청 0).
// verifyGate·upload 주입이 불리면 실패한다.
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/community/upload/upload_background.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/background_login_check.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory dir;
  late CommunityStore store;

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: 'user1',
      AppPrefsKeys.secureStorageV11Initialized: true,
    });
    FlutterSecureStorage.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('dispatch-gate-');
    await databaseFactory.setDatabasesPath(dir.path);
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
  });

  tearDown(() async {
    try {
      await CommunityStore.closeForTest('${dir.path}/community.db');
    } catch (_) {}
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  Future<bool> run({
    required List<String> verifyCalls,
    required List<String> uploadCalls,
  }) => runCommunityUploadTask(
    'periodic',
    openStore: () async => store,
    verifyGate: (s, p) async {
      verifyCalls.add('verify');
      return HeadlessGate.ok;
    },
    upload: (trigger) async {
      uploadCalls.add(trigger);
      return const UploadRunResult(runId: 'r1', result: 'ok');
    },
  );

  test('unselected phone starts neither gate check nor upload', () async {
    final verifyCalls = <String>[];
    final uploadCalls = <String>[];
    expect(
      await run(verifyCalls: verifyCalls, uploadCalls: uploadCalls),
      isTrue,
    );
    expect(verifyCalls, isEmpty, reason: '미선택 폰은 gate 확인 0');
    expect(uploadCalls, isEmpty, reason: '미선택 폰은 전송 0');
  });

  test('selected phone proceeds to gate check', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(AppPrefsKeys.sharingSelected, true);
    final verifyCalls = <String>[];
    final uploadCalls = <String>[];
    await run(verifyCalls: verifyCalls, uploadCalls: uploadCalls);
    expect(verifyCalls, isNotEmpty);
  });

  test('gate read failure propagates instead of silently disabling', () async {
    // P2-5: 읽기 실패는 false로 덮지 않는다. 호출자가 재시도 쪽으로 닫는다.
    await expectLater(
      mayQuerySharingBackground(
        openStore: () async => throw StateError('disk'),
      ),
      throwsStateError,
    );
  });
}
