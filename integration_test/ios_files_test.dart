import 'dart:io';
import 'dart:typed_data';
import 'support/ios_storage_fixture.dart';
import 'package:safetyreport/services/sqlite_connection.dart';
import 'package:safetyreport/services/db_export_location.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/app_storage_paths.dart';
import 'package:safetyreport/services/file_manager_service.dart';
import 'package:safetyreport/services/ios_file_transfer.dart';
import 'package:path_provider/path_provider.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'SQLite export copy preserves every stored value and removes through S1',
    (tester) async {
      await IosStorageFixture.initialize();
      final root = await IosStorageFixture.temporary('s5-sql-');
      final path = '${root.path}/source.db';
      final db = await openAppDatabase(path);
      await db.execute(
        'CREATE TABLE sample (id INTEGER, text_value TEXT, nullable TEXT, empty TEXT, real_value REAL, bytes BLOB)',
      );
      await db.rawInsert('INSERT INTO sample VALUES (?, ?, ?, ?, ?, ?)', [
        1,
        '한글\n줄바꿈',
        null,
        '',
        3.25,
        Uint8List.fromList([0, 255, 1]),
      ]);
      final expected = await db.query('sample');
      await db.close();
      File? output;
      try {
        final saved = await PublicFileStorage.publish(
          File(path),
          databaseOnly: true,
        );
        output = File.fromUri(Uri.parse(saved!.uri));
        final copy = await openAppDatabase(output.path);
        expect(await copy.query('sample'), expected);
        expect(await copy.rawQuery('PRAGMA integrity_check'), [
          {'integrity_check': 'ok'},
        ]);
        await copy.close();
        await ManagedFiles.remove(output);
        expect(await output.exists(), isFalse);
        expect(await File(path).exists(), isTrue);
        // Deleting a DB preserves its S1 persistent lock. Re-export the same
        // filename and exercise the backup scratch release route as well.
        final repeated = await PublicFileStorage.publish(
          File(path),
          databaseOnly: true,
        );
        output = File.fromUri(Uri.parse(repeated!.uri));
        expect(repeated.filename, saved.filename);
        await DbExportLocation.releaseStage(output);
        expect(await output.exists(), isFalse);
      } finally {
        if (output != null && await output.exists()) {
          await ManagedFiles.remove(output);
        }
        await IosStorageFixture.removeOwned(root);
      }
    },
  );
  testWidgets('iOS export publishes complete private copy outside live DB root', (
    tester,
  ) async {
    final temporary = await PrivateFiles.createTemp(
      await getTemporaryDirectory(),
      's5-export-',
    );
    final source = File(
      '${temporary.path}/s5-${DateTime.now().microsecondsSinceEpoch}.json',
    );
    final bytes = [
      0,
      255,
      ...'한글\n줄바꿈\nNULL != 빈 문자열'.codeUnits.expand((n) => [n & 255, n >> 8]),
    ];
    final files = <File>[];
    try {
      await PrivateFiles.writeBytes(source, bytes);
      final saved = await PublicFileStorage.publish(source);
      expect(saved, isNotNull);
      final output = File.fromUri(Uri.parse(saved!.uri));
      files.add(output);
      expect(await output.readAsBytes(), bytes);
      expect(await source.readAsBytes(), bytes);
      expect(output.path, contains('/Library/Application Support/exports/'));
      expect(output.path, isNot(contains('/Documents/')));
      expect(
        (await AppStoragePaths.exportDirectories()).single.path,
        output.parent.path,
      );
      final again = await PublicFileStorage.publish(source);
      final second = File.fromUri(Uri.parse(again!.uri));
      files.add(second);
      expect(second.path, isNot(output.path));
      expect(await second.readAsBytes(), bytes);
      final interrupted = File('${output.path}.file-storage-part');
      files.add(interrupted);
      await PrivateFiles.writeBytes(interrupted, [1, 2]);
      final raw = File(
        '${(await AppStoragePaths.rawDetailsDirectory()).path}/s5-delete-proof.json',
      );
      await PrivateFiles.writeText(raw, '{}');
      await ManagedFiles.remove(raw);
      expect(await raw.exists(), isFalse);
      final inventory = await const FileManagerSource().scan();
      expect(inventory.files.any((f) => f.path == interrupted.path), isFalse);
      expect(
        inventory.files.map((f) => f.path),
        containsAll([output.path, second.path]),
      );
      expect(
        inventory.files.any((f) => f.path.contains('standalone_reports')),
        isFalse,
      );
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: Text('파일 공유'))),
      );
      final anchor = IosFileTransfer.anchor(
        tester.element(find.text('파일 공유')),
      )!;
      expect(anchor.width, greaterThan(0));
      expect(anchor.height, greaterThan(0));
      final view = tester.binding.platformDispatcher.implicitView!;
      final size = view.physicalSize / view.devicePixelRatio;
      expect(IosFileTransfer.anchor()!.center, size.center(Offset.zero));
      expect(IosFileTransfer.anchor()!.size.isEmpty, isFalse);
    } finally {
      for (final file in files) {
        await PrivateFiles.remove(file);
      }
      await PrivateFiles.remove(temporary, recursive: true);
    }
  });
}
