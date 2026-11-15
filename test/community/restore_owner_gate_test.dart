// 복원·가져오기 진입은 직전 직접 확인의 일회용 티켓으로만 돈다.
// 취소면 null, 실패면 LocalOwnerFailure, 프로그램 오류(Error)는 전파한다.
// 티켓 1개는 진입 1회만 소모한다(재사용 거절).
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/kakao_owner.dart';
import '../support/server_db_fixture.dart';
import '../support/default_community_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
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

  Future<String> serverDb(String name) async {
    final path = '${dir.path}/$name.db';
    final db = await openServerSchemaDb(path);
    await stampOwner(db, table: 'mysafety_sync_meta');
    await insertServerReport(db, {
      'ID': 's1',
      '신고번호': 'SPP-1',
      '신고명': name,
      '위반장소': '서울',
      'category': 'traffic',
    });
    await db.close();
    return path;
  }

  test('cancelled verify issues no ticket', () async {
    final backend = FakeDirectKakaoBackend()
      ..loginError = PlatformException(code: 'CANCELED');
    final ticket = await owner(
      backend,
    ).verifyForImport(purpose: ImportPurpose.serverImport, sourcePath: 'x.db');
    expect(ticket, isNull);
  });

  test('failed verify throws LocalOwnerFailure', () async {
    final backend = FakeDirectKakaoBackend()
      ..loginError = const SocketException('offline fixture');
    await expectLater(
      owner(
        backend,
      ).verifyForImport(purpose: ImportPurpose.serverImport, sourcePath: 'x.db'),
      throwsA(isA<LocalOwnerFailure>()),
    );
  });

  test('program errors propagate instead of being wrapped', () async {
    final backend = FakeDirectKakaoBackend()..loginError = StateError('boom');
    await expectLater(
      owner(
        backend,
      ).verifyForImport(purpose: ImportPurpose.serverImport, sourcePath: 'x.db'),
      throwsStateError,
    );
  });

  test('one ticket is spent by a single entry', () async {    final path = await serverDb('once');
    final ticket = await freshTicketForTest(path);
    expect(
      await LocalDbService.importFromServerDb(path, ticket: ticket),
      greaterThan(0),
    );
    await expectLater(
      LocalDbService.importFromServerDb(path, ticket: ticket),
      throwsA(isA<ForeignDatabaseException>()),
    );
  });
}
