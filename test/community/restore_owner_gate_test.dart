// 복원·가져오기 진입은 직전 직접 확인의 일회용 티켓으로만 돈다.
// 취소면 null, 실패면 LocalOwnerFailure, 프로그램 오류(Error)는 전파한다.
// 티켓 1개는 진입 1회만 소모한다(재사용 거절).
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/kakao_owner.dart';
import '../support/default_community_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  late Directory dir;
  useTestKakaoAccount();

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = await Directory.systemTemp.createTemp('restore-ticket-gate-');
    await databaseFactory.setDatabasesPath(dir.path);
    await prepareDefaultCommunityStore();
  });
  tearDownAll(() async {
    await LocalDbService.closeDb();
    dir.deleteSync(recursive: true);
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await LocalDbService.closeDb();
  });

  DirectKakaoOwner owner(FakeDirectKakaoBackend backend) =>
      DirectKakaoOwner(backend: backend, nativeAppKey: 'test-key');

  /// 이 앱의 백업(주인 = 시험 계정, 신고 1건 이름 [name]).
  Future<String> appBackup(String name) async {
    final path = '${dir.path}/$name.db';
    final db = await LocalDbService.db;
    await db.delete('reports');
    await stampOwner(db);
    await db.insert('reports', {
      'ID': 's1',
      '신고번호': 'SPP-1',
      '신고명': name,
      '위반장소': '서울',
      'category': 'traffic',
    });
    await LocalDbService.exportBackup(path);
    return path;
  }

  Future<String?> reportName() async => (await (await LocalDbService.db).query(
    'reports',
    where: 'ID = ?',
    whereArgs: ['s1'],
  )).singleOrNull?['신고명'] as String?;

  test('cancelled verify issues no ticket', () async {
    final backend = FakeDirectKakaoBackend()
      ..loginError = PlatformException(code: 'CANCELED');
    final ticket = await owner(backend).verifyForImport(
      interaction: acceptTestOwner,
      current: () => true,
      purpose: ImportPurpose.serverImport,
      sourcePath: 'x.db',
    );
    expect(ticket, isNull);
  });

  test('failed verify throws LocalOwnerFailure', () async {
    final backend = FakeDirectKakaoBackend()
      ..loginError = const SocketException('offline fixture');
    await expectLater(
      owner(backend).verifyForImport(
        interaction: acceptTestOwner,
        current: () => true,
        purpose: ImportPurpose.serverImport,
        sourcePath: 'x.db',
      ),
      throwsA(isA<LocalOwnerFailure>()),
    );
  });

  test('program errors propagate instead of being wrapped', () async {
    final backend = FakeDirectKakaoBackend()..loginError = StateError('boom');
    await expectLater(
      owner(backend).verifyForImport(
        interaction: acceptTestOwner,
        current: () => true,
        purpose: ImportPurpose.serverImport,
        sourcePath: 'x.db',
      ),
      throwsStateError,
    );
  });

  // D178 뒤 남은 진입(앱 백업 복원)으로 1회 소모를 값으로 단언한다.
  test('one ticket is spent by a single entry', () async {
    final once = await appBackup('once');
    final ticket = await freshTicketForTest(
      once,
      purpose: ImportPurpose.backupRestore,
    );
    await LocalDbService.replaceFromBackup(once, ticket: ticket);
    expect(await reportName(), 'once');
    // 같은 파일·같은 티켓으로 다시 들어오면 소모된 티켓이라 거절된다(적용되면 이름이 되돌아간다).
    await (await LocalDbService.db).update('reports', {'신고명': 'changed'});
    await expectLater(
      LocalDbService.replaceFromBackup(once, ticket: ticket),
      throwsA(isA<ForeignDatabaseException>()),
    );
    expect(await reportName(), 'changed');
  });
}
