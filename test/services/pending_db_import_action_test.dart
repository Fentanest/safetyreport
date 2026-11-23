import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:safetyreport/services/pending_db_import_action.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 시험용 티켓. `_runApply`는 null 여부만 보고, 실제 claim은 override가
/// 우회하므로 값 내용은 쓰지 않는다.
class _UnitTestTicket extends ImportOwnerTicket {
  const _UnitTestTicket();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('PendingDbImportAction.decode', () {
    test('decodes supported action formats', () {
      expect(
        PendingDbImportAction.decode('convert:/tmp/server.db'),
        isA<ConvertServerDbAction>(),
      );
      expect(
        PendingDbImportAction.decode('copy:/tmp/mobile.db'),
        isA<CopyMobileBackupAction>(),
      );
      expect(
        PendingDbImportAction.decode('file:/tmp/selected.db'),
        isA<DetectAndApplyDbFileAction>(),
      );
      expect(PendingDbImportAction.decode('unknown:/tmp/x.db'), isNull);
      expect(PendingDbImportAction.decode(null), isNull);
    });
  });

  group('PendingDbImportAction persistence', () {
    test(
      'save and read round-trip the encoded action without clearing it',
      () async {
        await PendingDbImportAction.save(
          const DetectAndApplyDbFileAction('/tmp/picked.db'),
        );

        final prefs = await SharedPreferences.getInstance();
        expect(
          prefs.getString(AppPrefsKeys.pendingDbImport),
          'file:/tmp/picked.db',
        );

        final action = await PendingDbImportAction.read();
        expect(action, isA<DetectAndApplyDbFileAction>());
        expect(action?.encode(), 'file:/tmp/picked.db');
        expect(action?.path, '/tmp/picked.db');
        // 읽기만으로는 지우지 않는다(SQ-B03 — 예전 readAndClear 는 적용 전에 지웠다).
        expect(
          prefs.getString(AppPrefsKeys.pendingDbImport),
          'file:/tmp/picked.db',
        );
      },
    );

    test('save null clears any pending action', () async {
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.pendingDbImport: 'copy:/tmp/backup.db',
      });

      await PendingDbImportAction.save(null);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(AppPrefsKeys.pendingDbImport), isNull);
    });
  });

  // SQ-B03: 적용에 성공하거나 사용자가 버릴 때만 지운다. 실패하면 남겨 다시 시도할 수 있다.
  group('PendingDbImportAction.applyPending', () {
    late int attempts;
    late int failUntil;

    setUp(() {
      attempts = 0;
      failUntil = 0;
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.pendingDbImport: 'copy:/tmp/backup_1.db',
      });
      PendingDbImportAction.validateOverride = (_) async {};
      PendingDbImportAction.applyOverride = (action) async {
        attempts++;
        if (attempts <= failUntil) throw Exception('disk full');
        return 'ok ${action.path}';
      };
    });
    tearDown(() {
      PendingDbImportAction.applyOverride = null;
      PendingDbImportAction.validateOverride = null;
    });

    Future<String?> stored() async => (await SharedPreferences.getInstance())
        .getString(AppPrefsKeys.pendingDbImport);

    test('no pending action does nothing', () async {
      SharedPreferences.setMockInitialValues({});
      final outcome = await PendingDbImportAction.applyPending(
        ticketFor: (_) async => null,
        onFailure: (_, _) async => fail('no failure expected'),
      );
      expect(outcome.status, PendingDbImportStatus.none);
      expect(attempts, 0);
    });

    test('null ticket rejects before the override runs', () async {
      // 취소했는데 import#1 적용이 기록되면 안 된다: 티켓 없이는 override든
      // 실제 적용이든 돌지 않고 typed 거절이 onFailure로 간다.
      final errors = <Object>[];
      final outcome = await PendingDbImportAction.applyPending(
        ticketFor: (_) async => null,
        onFailure: (_, e) async {
          errors.add(e);
          return null;
        },
      );
      expect(attempts, 0, reason: '티켓 없이는 override도 돌지 않는다');
      expect(errors.single, isA<ForeignDatabaseException>());
      expect(outcome.status, PendingDbImportStatus.kept);
      expect(outcome.error, isA<ForeignDatabaseException>());
      expect(await stored(), 'copy:/tmp/backup_1.db');
    });

    test('success removes the action', () async {
      final outcome = await PendingDbImportAction.applyPending(
        ticketFor: (_) async => const _UnitTestTicket(),
        onFailure: (_, _) async => fail('no failure expected'),
      );
      expect(outcome.status, PendingDbImportStatus.applied);
      expect(outcome.message, 'ok /tmp/backup_1.db');
      expect(await stored(), isNull);
    });

    test('failure keeps the action while asking, and retry succeeds', () async {
      failUntil = 1;
      final asked = <String?>[];
      final outcome = await PendingDbImportAction.applyPending(
        ticketFor: (_) async => const _UnitTestTicket(),
        onFailure: (action, error) async {
          asked.add(await stored());
          expect(action.path, '/tmp/backup_1.db');
          expect('$error', contains('disk full'));
          return PendingDbImportFailureChoice.retry;
        },
      );
      expect(asked, ['copy:/tmp/backup_1.db']);
      expect(attempts, 2);
      expect(outcome.status, PendingDbImportStatus.applied);
      expect(await stored(), isNull);
    });

    test('discard removes the action', () async {
      failUntil = 99;
      final outcome = await PendingDbImportAction.applyPending(
        ticketFor: (_) async => const _UnitTestTicket(),
        onFailure: (_, _) async => PendingDbImportFailureChoice.discard,
      );
      expect(outcome.status, PendingDbImportStatus.discarded);
      expect(outcome.action?.path, '/tmp/backup_1.db');
      expect(await stored(), isNull);
    });

    test('no decision keeps the action for the next login', () async {
      failUntil = 99;
      final outcome = await PendingDbImportAction.applyPending(
        ticketFor: (_) async => const _UnitTestTicket(),
        onFailure: (_, _) async => null,
      );
      expect(outcome.status, PendingDbImportStatus.kept);
      expect(await stored(), 'copy:/tmp/backup_1.db');
    });

    test('does not remove a newer action saved meanwhile', () async {
      PendingDbImportAction.applyOverride = (action) async {
        await PendingDbImportAction.save(
          const CopyMobileBackupAction('/tmp/newer.db'),
        );
        return null;
      };
      await PendingDbImportAction.applyPending(
      ticketFor: (_) async => const _UnitTestTicket(),
      onFailure: (_, _) async => null,
    );
      expect(await stored(), 'copy:/tmp/newer.db');
    });
  });
  test(
    'an input that fails the check is refused before account preparation and the ticket',
    () async {
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.pendingDbImport: 'copy:/tmp/not-an-app-backup.db',
      });
      var prepared = 0, applied = 0, tickets = 0;
      PendingDbImportAction.validateOverride = (_) async =>
          throw const BackupInputException();
      PendingDbImportAction.applyOverride = (_) async {
        applied++;
        return null;
      };
      addTearDown(() {
        PendingDbImportAction.validateOverride = null;
        PendingDbImportAction.applyOverride = null;
      });
      final kept = await PendingDbImportAction.applyPending(
        ticketFor: (_) async {
          tickets++;
          return const _UnitTestTicket();
        },
        beforeApply: () async {
          prepared++;
        },
        onFailure: (_, error) async {
          expect(error, isA<BackupInputException>());
          return null;
        },
      );
      expect(kept.status, PendingDbImportStatus.kept);
      expect([prepared, tickets, applied], [0, 0, 0]);
    },
  );
  test(
    'D178 stored convert is refused before account preparation and is kept until explicit discard',
    () async {
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.pendingDbImport: 'convert:/not-opened.db',
      });
      var prepared = 0, applied = 0, tickets = 0;
      PendingDbImportAction.applyOverride = (_) async {
        applied++;
        return null;
      };
      addTearDown(() => PendingDbImportAction.applyOverride = null);
      // 유효한 티켓을 들고 와도 과거 convert는 계정 준비·적용 전에 거절된다.
      final kept = await PendingDbImportAction.applyPending(
        ticketFor: (_) async {
          tickets++;
          return const _UnitTestTicket();
        },
        beforeApply: () async {
          prepared++;
        },
        onFailure: (_, error) async {
          expect(error, isA<BackupInputException>());
          return null;
        },
      );
      expect(kept.status, PendingDbImportStatus.kept);
      expect(prepared, 0);
      expect(applied, 0);
      expect(tickets, 0, reason: '카카오 확인(티켓)을 묻기 전에 거절한다');
      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getString(AppPrefsKeys.pendingDbImport),
        'convert:/not-opened.db',
      );
      final discarded = await PendingDbImportAction.applyPending(
        ticketFor: (_) async {
          tickets++;
          return const _UnitTestTicket();
        },
        beforeApply: () async {
          prepared++;
        },
        onFailure: (_, _) async => PendingDbImportFailureChoice.discard,
      );
      expect(discarded.status, PendingDbImportStatus.discarded);
      expect(prefs.getString(AppPrefsKeys.pendingDbImport), isNull);
      expect(prepared, 0);
      expect(applied, 0);
      expect(tickets, 0, reason: '카카오 확인(티켓)을 묻기 전에 거절한다');
    },
  );
}
