// 일회용 가져오기·복원 티켓의 계약 시험.
//
// 실제 `DirectKakaoOwner.verifyForImport`(가짜 backend)와 실제 issuer·
// 실제 파일로만 검증한다. 가짜 티켓·저장 번호만으로는 진입할 수 없다.
// 206·서버·정부 서버를 쓰지 않는다.
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/kakao_owner.dart';

/// 취소는 PlatformException(CANCELED)으로 온다(공식 문서 예제와 동일).
class _Canceled extends PlatformException {
  _Canceled() : super(code: 'CANCELED');
}

/// `implements`로 흉내 낸 가짜 티켓. issuer 슬롯과 무관해야 한다.
class _ForgedTicket implements ImportOwnerTicket {
  const _ForgedTicket();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  late Directory dir;

  setUpAll(() async {
    dir = Directory.systemTemp.createTempSync('sr_owner_ticket_test_');
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await DirectKakaoOwner.instance.forgetForTest();
  });

  tearDown(() async {
    await DirectKakaoOwner.instance.forgetForTest();
  });

  tearDownAll(() async {
    dir.deleteSync(recursive: true);
  });

  Future<String> sourceFile(String name, String body) async {
    final file = File('${dir.path}/$name');
    await file.writeAsString(body);
    return file.path;
  }

  group('mint', () {
    test('verifyForImport mints a ticket bound to member and purpose', () async {
      final path = await sourceFile('a.db', 'report-a');
      final owner = DirectKakaoOwner(
        backend: FakeDirectKakaoBackend(),
        nativeAppKey: 'test-key',
      );
      final ticket = await owner.verifyForImport(
        interaction: acceptTestOwner,
        current: () => true,
        purpose: ImportPurpose.serverImport,
        sourcePath: path,
      );
      expect(ticket, isNotNull);
      await DirectKakaoOwner.instance.forgetForTest();
    });

    test('cancel mints nothing', () async {
      final owner = DirectKakaoOwner(
        backend: FakeDirectKakaoBackend()..loginError = _Canceled(),
        nativeAppKey: 'test-key',
      );
      expect(
        await owner.verifyForImport(
          interaction: acceptTestOwner,
          current: () => true,
          purpose: ImportPurpose.serverImport,
          sourcePath: 'x',
        ),
        isNull,
      );
    });
  });

  group('claim', () {
    Future<ImportOwnerTicket> minted(String name, {String member = '910001'}) async {
      final path = await sourceFile(name, 'body-$name');
      final owner = DirectKakaoOwner(
        backend: FakeDirectKakaoBackend(memberId: int.parse(member)),
        nativeAppKey: 'test-key',
      );
      final ticket = await owner.verifyForImport(
        interaction: acceptTestOwner,
        current: () => true,
        purpose: ImportPurpose.serverImport,
        sourcePath: path,
      );
      return ticket!;
    }

    Future<void> expectCode(
      Future<void> Function() run,
      ImportTicketFailure code,
    ) =>
        expectLater(
          run(),
          throwsA(
            isA<ImportTicketRejected>().having(
              (e) => e.code,
              'code',
              code,
            ),
          ),
        );

    test('no ticket without verify', () async {
      final path = await sourceFile('no.db', 'x');
      await expectCode(
        () => DirectKakaoOwner.instance.claimImportTicket(
          ticket: const _ForgedTicket(),
          purpose: ImportPurpose.serverImport,
          entryPath: path,
          stagedDbPath: path,
          fileOwner: '910001',
          currentMemberId: '910001',
        ),
        ImportTicketFailure.noTicket,
      );
    });

    test('claim consumes: second claim fails', () async {
      final path = await sourceFile('once.db', 'x');
      final owner = DirectKakaoOwner(
        backend: FakeDirectKakaoBackend(),
        nativeAppKey: 'test-key',
      );
      final ticket = (await owner.verifyForImport(
        interaction: acceptTestOwner,
        current: () => true,
        purpose: ImportPurpose.serverImport,
        sourcePath: path,
      ))!;
      await DirectKakaoOwner.instance.claimImportTicket(
        ticket: ticket,
        purpose: ImportPurpose.serverImport,
        entryPath: path,
        stagedDbPath: path,
        fileOwner: '910001',
        currentMemberId: '910001',
      );
      await expectCode(
        () => DirectKakaoOwner.instance.claimImportTicket(
          ticket: ticket,
          purpose: ImportPurpose.serverImport,
          entryPath: path,
          stagedDbPath: path,
          fileOwner: '910001',
          currentMemberId: '910001',
        ),
        ImportTicketFailure.noTicket,
      );
    });

    test('new verify invalidates the old ticket without consuming the new one', () async {
      final p1 = await sourceFile('old.db', 'old');
      final p2 = await sourceFile('new.db', 'new');
      final owner = DirectKakaoOwner(
        backend: FakeDirectKakaoBackend(),
        nativeAppKey: 'test-key',
      );
      final stale = (await owner.verifyForImport(
        interaction: acceptTestOwner,
        current: () => true,
        purpose: ImportPurpose.serverImport,
        sourcePath: p1,
      ))!;
      final fresh = (await owner.verifyForImport(
        interaction: acceptTestOwner,
        current: () => true,
        purpose: ImportPurpose.serverImport,
        sourcePath: p2,
      ))!;
      await expectCode(
        () => DirectKakaoOwner.instance.claimImportTicket(
          ticket: stale,
          purpose: ImportPurpose.serverImport,
          entryPath: p1,
          stagedDbPath: p1,
          fileOwner: '910001',
          currentMemberId: '910001',
        ),
        ImportTicketFailure.staleTicket,
      );
      // 옛 티켓의 실패가 새 티켓을 소모하지 않는다.
      await DirectKakaoOwner.instance.claimImportTicket(
        ticket: fresh,
        purpose: ImportPurpose.serverImport,
        entryPath: p2,
        stagedDbPath: p2,
        fileOwner: '910001',
        currentMemberId: '910001',
      );
    });

    test('purpose mismatch is rejected', () async {
      final path = await sourceFile('p.db', 'x');
      final t = await minted('p.db');
      await expectCode(
        () => DirectKakaoOwner.instance.claimImportTicket(
          ticket: t,
          purpose: ImportPurpose.backupRestore,
          entryPath: path,
          stagedDbPath: path,
          fileOwner: '910001',
          currentMemberId: '910001',
        ),
        ImportTicketFailure.purposeMismatch,
      );
    });

    test('member or owner mismatch is rejected', () async {
      final path = await sourceFile('m.db', 'x');
      final t = await minted('m.db');
      await expectCode(
        () => DirectKakaoOwner.instance.claimImportTicket(
          ticket: t,
          purpose: ImportPurpose.serverImport,
          entryPath: path,
          stagedDbPath: path,
          fileOwner: '910001',
          currentMemberId: '910002',
        ),
        ImportTicketFailure.memberMismatch,
      );
      final t2 = await minted('m2.db');
      await expectCode(
        () => DirectKakaoOwner.instance.claimImportTicket(
          ticket: t2,
          purpose: ImportPurpose.serverImport,
          entryPath: path,
          stagedDbPath: path,
          fileOwner: '910002',
          currentMemberId: '910001',
        ),
        ImportTicketFailure.memberMismatch,
      );
    });

    test('generation change after verify is rejected', () async {
      final path = await sourceFile('g.db', 'x');
      final t = await minted('g.db');
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt('native_config_generation', 1);
      await expectCode(
        () => DirectKakaoOwner.instance.claimImportTicket(
          ticket: t,
          purpose: ImportPurpose.serverImport,
          entryPath: path,
          stagedDbPath: path,
          fileOwner: '910001',
          currentMemberId: '910001',
        ),
        ImportTicketFailure.generationMismatch,
      );
    });

    test(
      'a durable owner revision invalidates an old ticket for the same member',
      () async {
        final path = await sourceFile('owner-revision.db', 'x');
        final ticket = await minted('owner-revision.db');
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
          DirectKakaoOwner.prefsOwnerRevisionKey,
          'changed',
        );
        await expectCode(
          () => DirectKakaoOwner.instance.claimImportTicket(
            ticket: ticket,
            purpose: ImportPurpose.serverImport,
            entryPath: path,
            stagedDbPath: path,
            fileOwner: '910001',
            currentMemberId: '910001',
          ),
          ImportTicketFailure.generationMismatch,
        );
      },
    );

    test('expired ticket is rejected', () async {
      final path = await sourceFile('e.db', 'x');
      var nowMs = DateTime.now().millisecondsSinceEpoch;
      final owner = DirectKakaoOwner(
        backend: FakeDirectKakaoBackend(),
        nativeAppKey: 'test-key',
        nowMs: () => nowMs,
      );
      final t = (await owner.verifyForImport(
        interaction: acceptTestOwner,
        current: () => true,
        purpose: ImportPurpose.serverImport,
        sourcePath: path,
      ))!;
      nowMs += 6 * 60 * 1000;
      await expectCode(
        () => owner.claimImportTicket(
          ticket: t,
          purpose: ImportPurpose.serverImport,
          entryPath: path,
          stagedDbPath: path,
          fileOwner: '910001',
          currentMemberId: '910001',
        ),
        ImportTicketFailure.expired,
      );
    });

    test('rewritten source after verify is rejected', () async {
      final path = await sourceFile('s.db', 'original');
      final t = await minted('s.db');
      await File(path).writeAsString('swapped');
      await expectCode(
        () => DirectKakaoOwner.instance.claimImportTicket(
          ticket: t,
          purpose: ImportPurpose.serverImport,
          entryPath: path,
          stagedDbPath: path,
          fileOwner: '910001',
          currentMemberId: '910001',
        ),
        ImportTicketFailure.sourceMismatch,
      );
    });

    test('different entry path is rejected', () async {
      final other = await sourceFile('p2.db', 'body-p1.db');
      final t = await minted('p1.db');
      await expectCode(
        () => DirectKakaoOwner.instance.claimImportTicket(
          ticket: t,
          purpose: ImportPurpose.serverImport,
          entryPath: other,
          stagedDbPath: other,
          fileOwner: '910001',
          currentMemberId: '910001',
        ),
        ImportTicketFailure.sourceMismatch,
      );
    });

    test('plain verify does not disturb a live ticket', () async {
      final path = await sourceFile('v.db', 'x');
      final t = await minted('v.db');
      final owner = DirectKakaoOwner(
        backend: FakeDirectKakaoBackend(),
        nativeAppKey: 'test-key',
      );
      expect(
        await owner.verify(interaction: acceptTestOwner, current: () => true),
        isA<LocalOwnerVerified>(),
      );
      await DirectKakaoOwner.instance.claimImportTicket(
        ticket: t,
        purpose: ImportPurpose.serverImport,
        entryPath: path,
        stagedDbPath: path,
        fileOwner: '910001',
        currentMemberId: '910001',
      );
    });

    test('forgetForTest discards the live ticket', () async {
      final staged = await sourceFile('f-staged.db', 'x');
      final t = await minted('f.db');
      await DirectKakaoOwner.instance.forgetForTest();
      await expectCode(
        () => DirectKakaoOwner.instance.claimImportTicket(
          ticket: t,
          purpose: ImportPurpose.serverImport,
          entryPath: 'f',
          stagedDbPath: staged,
          fileOwner: '910001',
          currentMemberId: '910001',
        ),
        ImportTicketFailure.noTicket,
      );
    });
  });
}
