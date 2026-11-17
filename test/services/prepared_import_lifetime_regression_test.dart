import 'dart:io';
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:safetyreport/services/prepared_db_imports.dart';

import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:safetyreport/services/pending_db_import_action.dart';

/// 시험용 티켓. override가 실제 claim을 우회하므로 값 내용은 쓰지 않는다.
class _LifetimeTestTicket extends ImportOwnerTicket {
  const _LifetimeTestTicket();
}

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
}

class _FailingPrefs extends InMemorySharedPreferencesStore {
  _FailingPrefs(this.throws) : super.empty();
  final bool throws;
  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (throws) throw StateError('synthetic preference failure');
    return false;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late File input;
  late PathProviderPlatform oldPaths;
  setUp(() async {
    root = Directory.systemTemp.createTempSync('prepared-lifetime-');
    oldPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root.path);
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath('${root.path}/databases');
    SharedPreferences.setMockInitialValues({});
    final directory = await PrivateFiles.preparedImportsDirectory();
    input = File('${directory.path}/server_db_123.db')
      ..writeAsStringSync('complete download');
    PendingDbImportAction.validateOverride = (_) async {};
    PendingDbImportAction.applyOverride = (_) async => 'applied';
  });
  tearDown(() {
    PendingDbImportAction.applyOverride = null;
    PendingDbImportAction.validateOverride = null;
    PathProviderPlatform.instance = oldPaths;
    root.deleteSync(recursive: true);
  });
  test('applied import deletes only the app-owned preparation', () async {
    await PendingDbImportAction.save(CopyMobileBackupAction(input.path));
    final outcome = await PendingDbImportAction.applyPending(
      ticketFor: (_) async => const _LifetimeTestTicket(),
      onFailure: (_, _) async => null,
    );
    expect(outcome.status, PendingDbImportStatus.applied);
    expect(input.existsSync(), isFalse);
  });
  test('failed then discarded import cleans its preparation', () async {
    await PendingDbImportAction.save(DetectAndApplyDbFileAction(input.path));
    PendingDbImportAction.applyOverride = (_) async =>
        throw StateError('failed');
    final outcome = await PendingDbImportAction.applyPending(
      ticketFor: (_) async => const _LifetimeTestTicket(),
      onFailure: (_, _) async => PendingDbImportFailureChoice.discard,
    );
    expect(outcome.status, PendingDbImportStatus.discarded);
    expect(input.existsSync(), isFalse);
  });
  for (final throws in [false, true]) {
    test(
      'failed pending save cleans unreferenced download (throws=$throws)',
      () async {
        SharedPreferencesStorePlatform.instance = _FailingPrefs(throws);
        await expectLater(
          PendingDbImportAction.save(CopyMobileBackupAction(input.path)),
          throwsStateError,
        );
        expect(input.existsSync(), isFalse);
      },
    );
  }
  test('cancelled handoff cleans input but retry keeps it', () async {
    await PendingDbImportAction.save(CopyMobileBackupAction(input.path));
    PendingDbImportAction.applyOverride = (_) async =>
        throw StateError('failed');
    final outcome = await PendingDbImportAction.applyPending(
      ticketFor: (_) async => const _LifetimeTestTicket(),
      onFailure: (_, _) async => null,
    );
    expect(outcome.status, PendingDbImportStatus.kept);
    expect(input.existsSync(), isTrue);
    await PendingDbImportAction.save(null);
    expect(input.existsSync(), isFalse);
  });
  test(
    'a user-picked original outside prepared imports is preserved',
    () async {
      final original = File('${root.path}/picked.db')
        ..writeAsStringSync('user');
      await PendingDbImportAction.save(
        DetectAndApplyDbFileAction(original.path),
      );
      await PendingDbImportAction.applyPending(ticketFor: (_) async => const _LifetimeTestTicket(), onFailure: (_, _) async => null);
      expect(original.readAsStringSync(), 'user');
    },
  );
  test(
    'old verified completed inputs are collected, unknown or changed ones stay',
    () async {
      final marker = File('${input.path}.completed.json');
      final old = DateTime.now().subtract(const Duration(days: 8));
      marker.writeAsStringSync(
        jsonEncode({
          'completed_at': old.toUtc().toIso8601String(),
          'size': input.lengthSync(),
          'sha256': sha256.convert(input.readAsBytesSync()).toString(),
        }),
      );
      final orphan = File('${input.parent.path}/server_db_456.db')
        ..writeAsStringSync('unknown orphan');
      await PrivateFiles.withActivity(input, () async {
        await PreparedDbImports.sweepCompleted();
        expect(input.existsSync(), isTrue);
      });
      await PreparedDbImports.sweepCompleted();
      expect(input.existsSync(), isFalse);
      expect(marker.existsSync(), isFalse);
      expect(orphan.existsSync(), isTrue);
    },
  );
  test('changed or referenced completed input is not age-deleted', () async {
    final marker = File('${input.path}.completed.json');
    marker.writeAsStringSync(
      jsonEncode({
        'completed_at': DateTime.now()
            .subtract(const Duration(days: 8))
            .toUtc()
            .toIso8601String(),
        'size': input.lengthSync(),
        'sha256': sha256.convert(input.readAsBytesSync()).toString(),
      }),
    );
    await PendingDbImportAction.save(CopyMobileBackupAction(input.path));
    await PreparedDbImports.sweepCompleted();
    expect(input.existsSync(), isTrue);
    input.writeAsStringSync('changed');
    // Removing the preference directly simulates a completed handoff without
    // asking release() to make a fresh terminal marker for the changed bytes.
    await (await SharedPreferences.getInstance()).clear();
    await PreparedDbImports.sweepCompleted();
    expect(input.readAsStringSync(), 'changed');
  });
  test('unknown recovery journal preserves the preparation', () async {
    final databases = Directory('${root.path}/databases')..createSync();
    File(
      '${databases.path}/standalone_reports.db.exchange.json',
    ).writeAsStringSync('unknown');
    await PendingDbImportAction.save(CopyMobileBackupAction(input.path));
    await PendingDbImportAction.applyPending(ticketFor: (_) async => const _LifetimeTestTicket(), onFailure: (_, _) async => null);
    expect(input.existsSync(), isTrue);
  });
}
