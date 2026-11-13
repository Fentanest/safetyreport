import 'dart:io';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
// Test-only adapter from the existing path_provider dependency; no package change.
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:safetyreport/services/app_storage_paths.dart';
import 'package:safetyreport/services/file_manager_service.dart';
import 'package:safetyreport/services/raw_detail.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
}

class _PublicBackupSource extends FileManagerSource {
  _PublicBackupSource(this.raw, this.exports, this.backups);
  final Directory raw, exports;
  final List<Directory> backups;
  @override
  Future<Directory> rawDirectory() async => raw;
  @override
  Future<Directory> exportsDirectory() async => exports;
  @override
  Future<List<Directory>> backupDirectories() async => backups;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp, raw, exports;
  late PathProviderPlatform old;
  setUp(() async {
    temp = await Directory('build').createTemp('file_manager_test_');
    raw = await Directory(
      '${temp.path}/support/raw_details',
    ).create(recursive: true);
    exports = await Directory('${temp.path}/exports').create();
    old = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths('${temp.path}/support');
  });
  tearDown(() async {
    PathProviderPlatform.instance = old;
    await temp.delete(recursive: true);
  });
  test(
    'default writer uses application support and cleans tmp after rename failure',
    () async {
      expect((await AppStoragePaths.rawDetailsDirectory()).path, raw.path);
      final path = await writeRawDetailFile('good', {
        'result': {'C_NAME': 'secret', 'text': '한글'},
      });
      expect(path, '${raw.absolute.path}/good.json');
      expect(await File(path!).readAsString(), isNot(contains('secret')));
      await Directory('${raw.path}/bad.json').create();
      await File('${raw.path}/bad.json/keep').writeAsString('retain');
      await expectLater(
        writeRawDetailFile('bad', {}, dir: raw),
        throwsA(isA<FileSystemException>()),
      );
      expect(await File('${raw.path}/bad.json.tmp').exists(), isFalse);
      expect(await File('${raw.path}/bad.json/keep').readAsString(), 'retain');
    },
  );
  test(
    'sharing diagnostic file is visible with companions but never described as a restore backup',
    () async {
      final names = [
        'sharing_records_1793937770336.db',
        'sharing_records_1793937770336.db-wal',
      ];
      for (final name in names) {
        await File('${exports.path}/$name').writeAsString('synthetic');
      }
      final files = scanFileInventory(raw.path, exports.path).files;
      expect(files, hasLength(1));
      expect(files.single.title, '공유 기록 (문제 확인용)');
      expect(files.single.folder, FileFolder.other);
      expect(files.single.companions, ['${exports.path}/${names.last}']);
      expect(queryManagedFiles(files, folder: FileFolder.backup), isEmpty);
      for (final name in names) {
        expect(await File('${exports.path}/$name').readAsString(), 'synthetic');
      }
    },
  );

  test(
    'classification groups db companions; retains all other files and empty folders; excludes legacy raw',
    () async {
      for (final name in [
        'a.db',
        'a.db-wal',
        'a.db-shm',
        'a.db-journal',
        'orphan.db-wal',
        'x.xlsx',
        'unknown.txt',
        '.hidden',
      ]) {
        await File('${exports.path}/$name').writeAsString('abc');
      }
      await Directory('${exports.path}/empty').create();
      await Directory('${exports.path}/archive/sub').create(recursive: true);
      await File('${exports.path}/archive/sub/nested.csv').writeAsString('n');
      await Directory('${exports.path}/sunwi').create();
      await File('${exports.path}/sunwi/rank.csv').writeAsString('r');
      await Directory('${exports.path}/raw_details').create();
      await File('${exports.path}/raw_details/old.json').writeAsString('old');
      await File('${raw.path}/new.json').writeAsString('{}');
      final inventory = scanFileInventory(raw.path, exports.path);
      expect(inventory.errors, isEmpty);
      final backup = inventory.files.singleWhere(
        (f) => f.folder == FileFolder.backup,
      );
      expect(backup.companions.length, 3);
      expect(backup.size, 12);
      expect(
        queryManagedFiles(inventory.entries, search: 'a.db-wal').single.path,
        backup.path,
      );
      expect(inventory.files.expand((f) => f.paths).length, 11);
      expect(
        inventory.entries.any((f) => f.path.contains('old.json')),
        isFalse,
      );
      expect(inventory.entries.any((f) => f.name == 'raw_details'), isFalse);
      final other = queryManagedFiles(
        inventory.entries,
        folder: FileFolder.other,
      );
      expect(
        other.map((f) => f.name),
        containsAll([
          'orphan.db-wal',
          'unknown.txt',
          '.hidden',
          'empty',
          'archive',
        ]),
      );
      expect(other.map((f) => f.name), isNot(contains('nested.csv')));
      expect(
        queryManagedFiles(inventory.entries, search: 'NESTED').single.name,
        'nested.csv',
      );
    },
  );
  test(
    'both public backup folders retain same names and their own companions',
    () async {
      final docs = await Directory(
        '${temp.path}/Documents/mysafetyreport',
      ).create(recursive: true);
      final downloads = await Directory(
        '${temp.path}/Download/mysafetyreport',
      ).create(recursive: true);
      final before = <String, List<int>>{};
      for (final dir in [docs, downloads]) {
        for (final name in [
          'backup_data_1234567890123.db',
          'backup_data_1234567890123.db-wal',
        ]) {
          final file = File('${dir.path}/$name');
          final bytes = '${dir.path}:$name'.codeUnits;
          await file.writeAsBytes(bytes);
          before[file.path] = bytes;
        }
      }
      await Directory('${downloads.path}/raw_details').create();
      await File(
        '${downloads.path}/raw_details/private.json',
      ).writeAsString('old raw');
      await File('${downloads.path}/old.xlsx').writeAsString('old export');
      final inventory = scanFileInventory(
        raw.path,
        docs.path,
        backupPaths: [
          docs.path,
          downloads.path,
          '${downloads.path}/.',
          '${temp.path}/absent',
        ],
      );
      expect(inventory.errors, isEmpty);
      final scanned = await _PublicBackupSource(raw, docs, [
        docs,
        downloads,
      ]).scan();
      expect(
        scanned.entries.map((f) => f.path).toSet(),
        inventory.entries.map((f) => f.path).toSet(),
      );
      final backups = queryManagedFiles(
        inventory.entries,
        folder: FileFolder.backup,
      );
      expect(backups, hasLength(2));
      expect(backups.map((f) => f.location).toSet(), {'문서 폴더', '다운로드 폴더'});
      expect(backups.expand((f) => f.paths).toSet(), before.keys.toSet());
      for (final backup in backups) {
        expect(backup.companions, ['${backup.path}-wal']);
        expect(
          backup.size,
          before[backup.path]!.length + before['${backup.path}-wal']!.length,
        );
      }
      expect(
        queryManagedFiles(inventory.entries, search: 'backup_data'),
        hasLength(2),
      );
      expect(inventory.entries.any((f) => f.name == 'private.json'), isFalse);
      for (final entry in before.entries) {
        expect(await File(entry.key).readAsBytes(), entry.value);
      }
      expect(
        inventory.entries.where((f) => f.name == 'old.xlsx'),
        hasLength(1),
      );
      // Both roots remain visible regardless of the chosen export destination.
      final fallback = scanFileInventory(
        raw.path,
        downloads.path,
        backupPaths: [docs.path, downloads.path],
      );
      expect(
        queryManagedFiles(fallback.entries, folder: FileFolder.backup),
        hasLength(2),
      );
      expect(fallback.entries.where((f) => f.name == 'old.xlsx'), hasLength(1));
    },
  );

  test(
    'public backup read roots follow the compiled flavor without creating folders',
    () {
      final roots = AppStoragePaths.exportRootsForReading
          .map((d) => d.path)
          .toList();
      expect(roots, [
        '/storage/emulated/0/${AppStoragePaths.exportsDisplayLabel}',
        '/storage/emulated/0/${AppStoragePaths.exportsDisplayLabel.replaceFirst('Documents/', 'Download/')}',
      ]);
    },
  );

  test(
    'empty public roots do not create directories or hide internal raw files',
    () async {
      final absent = '${temp.path}/not-created';
      final snapshot = scanFileInventory(
        raw.path,
        absent,
        backupPaths: ['$absent-download'],
      );
      expect(snapshot.errors, isEmpty);
      expect(Directory(absent).existsSync(), isFalse);
      expect(Directory('$absent-download').existsSync(), isFalse);
      await Directory('${raw.path}/.app-file-storage').create();
      await File(
        '${raw.path}/.app-file-storage/coordination.lock',
      ).writeAsString('internal');
      expect(scanFileInventory(raw.path, absent).entries, isEmpty);
    },
  );

  test('backup dates accept milliseconds and microseconds only', () {
    final date = DateTime(2026, 9, 27, 17);
    for (final name in [
      'backup_data_${date.millisecondsSinceEpoch}.db',
      'standalone_backup_${date.microsecondsSinceEpoch}.db',
    ]) {
      expect(backupTitle(name), '2026년 9월 27일 17:00 백업');
    }
    expect(backupTitle('custom.db'), 'custom.db');
    expect(backupTitle('server_db_${date.millisecondsSinceEpoch}.db'), 'server_db_${date.millisecondsSinceEpoch}.db');
  });
  test(
    'sort, date groups, case-insensitive filename search and share cap including companions',
    () {
      final now = DateTime(2026, 10, 25);
      final a = ManagedFile(
        path: '/a.json',
        folder: FileFolder.raw,
        size: 10,
        modified: now,
      );
      final b = ManagedFile(
        path: '/B.json',
        folder: FileFolder.raw,
        size: 20,
        modified: now.subtract(const Duration(days: 1)),
      );
      expect(queryManagedFiles([a, b]).first, a);
      expect(queryManagedFiles([a, b], sort: FileSort.size).first, b);
      expect(
        queryManagedFiles([a, b], sort: FileSort.name, ascending: true).first,
        a,
      );
      expect(queryManagedFiles([a, b], search: 'b.JSON'), [b]);
      expect(fileDayLabel(now, now), '오늘');
      expect(fileDayLabel(b.modified, now), '어제');
      expect(fileDayLabel(DateTime(2026, 10, 20), now), '10월 20일');
      expect(canShareFiles(List.filled(100, a)), isTrue);
      expect(canShareFiles(List.filled(101, a)), isFalse);
    },
  );
  test(
    'rebuild uses identical sanitized bytes, skips existing, reports corrupt and cancels',
    () async {
      final envelope = {
        'result': {'C_NAME': 'private', 'C_TITLE': '줄\n바꿈 한글'},
      };
      final prepared = prepareRawDetail(envelope);
      Map<String, Object?> row(String id) => {
        'ID': id,
        'raw_zlib': compressRawDetail(prepared.canonical),
        'raw_sha256': prepared.sha256,
      };
      final reference = await writeRawDetailFile(
        'reference',
        prepared.sanitized,
        dir: raw,
      );
      await File('${raw.path}/A.json').writeAsString('keep existing');
      final rows = [
        row('A'),
        row('B'),
        {...row('C'), 'raw_sha256': 'bad'},
      ];
      final result = await rebuildRawFiles(
        directory: raw,
        readPage: (after) async => after.isEmpty ? rows : [],
        total: 3,
        cancel: FileWorkCancel(),
        progress: (_, _) {},
      );
      expect(result.created, 1);
      expect(result.failed, 1);
      expect(await File('${raw.path}/A.json').readAsString(), 'keep existing');
      expect(
        await File('${raw.path}/B.json').readAsBytes(),
        await File(reference!).readAsBytes(),
      );
      final cancel = FileWorkCancel();
      final stopped = await rebuildRawFiles(
        directory: raw,
        readPage: (after) async => after.isEmpty ? [row('D'), row('E')] : [],
        total: 2,
        cancel: cancel,
        progress: (_, _) => cancel.cancel(),
      );
      expect(stopped.created, 1);
      expect(stopped.cancelled, isTrue);
      expect(await File('${raw.path}/E.json').exists(), isFalse);
    },
  );
  test(
    'rebuild pages preserve per-row bytes, skip corrupt existing files and isolate failures',
    () async {
      final rows = <Map<String, Object?>>[];
      final expected = <String, List<int>>{};
      for (var i = 0; i < 130; i++) {
        final id = i.toString().padLeft(3, '0');
        final envelope = {
          'result': {
            'C_NAME': 'private',
            'C_TITLE': '한글 $i\n줄바꿈',
            'empty': '',
            'null': null,
          },
          'number': i,
        };
        final prepared = prepareRawDetail(envelope);
        rows.add({
          'ID': id,
          'raw_zlib': compressRawDetail(prepared.canonical),
          'raw_sha256': prepared.sha256,
        });
        expected[id] = utf8.encode(encodeRawDetailFile(envelope));
      }
      // Corrupt existing files remain untouched and do not count as failures.
      await File('${raw.path}/000.json').writeAsString('keep existing');
      rows[0]['raw_sha256'] = 'bad';
      rows[1]['raw_zlib'] = Uint8List.fromList([0, 1, 2]);
      rows[63]['raw_sha256'] = 'bad'; // last row of the first page
      rows[64]['raw_zlib'] = null; // first row of the second page
      final nonObject = Uint8List.fromList(utf8.encode('[]'));
      rows[65]['raw_zlib'] = compressRawDetail(nonObject);
      rows[65]['raw_sha256'] = sha256Hex(nonObject);
      final invalidJson = Uint8List.fromList(utf8.encode('{'));
      rows[66]['raw_zlib'] = compressRawDetail(invalidJson);
      rows[66]['raw_sha256'] = sha256Hex(invalidJson);
      await Directory('${raw.path}/067.json').create();
      await File(
        '${raw.path}/067.json/keep',
      ).writeAsString('preserve directory');
      final reads = <String>[];
      final progress = <int>[];
      final result = await rebuildRawFiles(
        directory: raw,
        readPage: (after) async {
          reads.add(after);
          return rows
              .where((row) => (row['ID']! as String).compareTo(after) > 0)
              .take(64)
              .toList();
        },
        total: rows.length,
        cancel: FileWorkCancel(),
        progress: (done, total) {
          progress.add(done);
          expect(total, 130);
        },
      );
      expect(reads, ['', '063', '127', '129']);
      expect(progress, List.generate(130, (n) => n + 1));
      expect(result.created, 123);
      expect(result.failed, 6);
      expect(result.cancelled, isFalse);
      expect(
        await File('${raw.path}/000.json').readAsString(),
        'keep existing',
      );
      for (final entry in expected.entries) {
        if ([
          '000',
          '001',
          '063',
          '064',
          '065',
          '066',
          '067',
        ].contains(entry.key)) {
          continue;
        }
        expect(
          await File('${raw.path}/${entry.key}.json').readAsBytes(),
          entry.value,
          reason: entry.key,
        );
      }
      expect(await File('${raw.path}/067.json.tmp').exists(), isFalse);
      expect(
        await File('${raw.path}/067.json/keep').readAsString(),
        'preserve directory',
      );
    },
  );

  test(
    'rebuild cancellation at page boundary and during page read stops further writes',
    () async {
      final prepared = prepareRawDetail({
        'result': {'C_TITLE': 'fixture'},
      });
      final rows = List.generate(
        65,
        (n) => <String, Object?>{
          'ID': n.toString().padLeft(3, '0'),
          'raw_zlib': compressRawDetail(prepared.canonical),
          'raw_sha256': prepared.sha256,
        },
      );
      final cancel = FileWorkCancel();
      var reads = 0;
      final result = await rebuildRawFiles(
        directory: raw,
        readPage: (after) async {
          reads++;
          return rows.take(64).toList();
        },
        total: 65,
        cancel: cancel,
        progress: (done, _) {
          if (done == 64) cancel.cancel();
        },
      );
      expect(reads, 1);
      expect(result.created, 64);
      expect(result.failed, 0);
      expect(result.cancelled, isTrue);
      expect(await File('${raw.path}/064.json').exists(), isFalse);
      final duringRead = FileWorkCancel();
      final stopped = await rebuildRawFiles(
        directory: raw,
        readPage: (_) async {
          duringRead.cancel();
          return [rows.last];
        },
        total: 1,
        cancel: duringRead,
        progress: (_, _) => fail('cancelled page must not advance progress'),
      );
      expect(stopped.created, 0);
      expect(stopped.failed, 0);
      expect(stopped.cancelled, isTrue);
      expect(await File('${raw.path}/064.json').exists(), isFalse);
    },
  );
}
