import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:intl/intl.dart';
import 'package:path/path.dart' as p;

import 'app_storage_paths.dart';
import 'local_db_service.dart';
import 'raw_detail.dart';
import 'file_storage.dart';

enum FileFolder { raw, backup, excel, sunwi, other }

enum FileSort { recent, name, size }

extension FileFolderLabel on FileFolder {
  String get label => switch (this) {
    FileFolder.raw => '원본 JSON',
    FileFolder.backup => 'DB 백업',
    FileFolder.excel => '엑셀 내보내기',
    FileFolder.sunwi => '지역 순위',
    FileFolder.other => '기타',
  };
  String get description => switch (this) {
    FileFolder.raw => '신고 상세 원본',
    FileFolder.backup => '복원에 쓰는 백업 파일',
    FileFolder.excel => '신고 목록 xlsx',
    FileFolder.sunwi => '통계 순위 CSV',
    FileFolder.other => '그 밖의 파일과 폴더',
  };
}

class ManagedFile {
  const ManagedFile({
    required this.path,
    required this.folder,
    required this.size,
    required this.modified,
    this.directory = false,
    this.companions = const [],
  });
  final String path;
  final FileFolder folder;
  final int size;
  final DateTime modified;
  final bool directory;
  final List<String> companions;
  String get name => p.basename(path);
  String get title => isSharingRecordsFile(name)
      ? '공유 기록 (문제 확인용)'
      : folder == FileFolder.backup
      ? backupTitle(name)
      : name;
  String get location => folder == FileFolder.raw
      ? '앱 내부'
      : Platform.isIOS
      ? '앱 안의 파일 목록'
      : p.split(path).contains('Download')
      ? '다운로드 폴더'
      : '문서 폴더';
  String get reportId => p.basenameWithoutExtension(path);
  List<String> get paths => [path, ...companions];
}

bool isSharingRecordsFile(String name) =>
    name.startsWith('sharing_records_') && name.endsWith('.db');

String backupTitle(String name) {
  final match = RegExp(
    r'^(?:backup_data|standalone_backup|server_db)_(\d{13}|\d{16})\.db$',
  ).firstMatch(name);
  if (match == null) return name;
  final stamp = int.parse(match[1]!);
  final date = DateTime.fromMillisecondsSinceEpoch(
    match[1]!.length == 16 ? stamp ~/ 1000 : stamp,
  );
  return '${DateFormat('yyyy년 M월 d일 HH:mm').format(date)} 백업';
}

String fileDayLabel(DateTime date, DateTime now) {
  final day = DateTime(date.year, date.month, date.day);
  final today = DateTime(now.year, now.month, now.day);
  if (day == today) return '오늘';
  if (day == DateTime(today.year, today.month, today.day - 1)) return '어제';
  return DateFormat(
    date.year == now.year ? 'M월 d일' : 'yyyy년 M월 d일',
  ).format(date);
}

const fileShareLimit = 100;
bool canShareFiles(Iterable<ManagedFile> files) =>
    files.fold<int>(0, (sum, f) => sum + f.paths.length) <= fileShareLimit;

class FileInventory {
  const FileInventory(this.entries, {this.errors = const []});
  final List<ManagedFile> entries;
  final List<String> errors;
  List<ManagedFile> get files => entries.where((f) => !f.directory).toList();
}

/// Filesystem work stays off the UI isolate. Legacy raw folders are not listed; the storage module may clean verified temp pairs.
class FileManagerSource {
  const FileManagerSource();
  Future<Directory> rawDirectory() => AppStoragePaths.rawDetailsDirectory();
  Future<Directory> exportsDirectory() async =>
      (await AppStoragePaths.exportDirectories()).first;
  Future<List<Directory>> backupDirectories() async =>
      AppStoragePaths.exportDirectories();
  Future<FileInventory> scan() async {
    try {
      await PublicFileStorage.cleanupLegacyRaw();
    } catch (_) {
      /* Optional cleanup cannot hide saved files. */
    }
    final raw = await rawDirectory();
    final exports = await exportsDirectory();
    final backupPaths = (await backupDirectories()).map((d) => d.path).toList();
    return Isolate.run(
      () => scanFileInventory(raw.path, exports.path, backupPaths: backupPaths),
    );
  }

  Future<List<ManagedFile>> query(
    FileInventory inventory, {
    FileFolder? folder,
    String? parent,
    String search = '',
    FileSort sort = FileSort.recent,
    bool ascending = false,
  }) => Isolate.run(
    () => queryManagedFiles(
      inventory.entries,
      folder: folder,
      parent: parent,
      search: search,
      sort: sort,
      ascending: ascending,
    ),
  );

  Future<int> rawCount() async {
    final rows = await (await LocalDbService.db).rawQuery(
      'SELECT COUNT(*) AS n FROM report_detail_raw',
    );
    return rows.first['n'] as int;
  }

  Future<List<Map<String, Object?>>> rawPage(String after) async =>
      (await LocalDbService.db).query(
        'report_detail_raw',
        where: 'ID > ?',
        whereArgs: [after],
        orderBy: 'ID',
        limit: 64,
      );
  Future<RebuildResult> rebuild(
    FileWorkCancel cancel,
    void Function(int, int) progress,
  ) => LocalDbService.runBackgroundWork(
    () async => rebuildRawFiles(
      directory: await rawDirectory(),
      readPage: rawPage,
      total: await rawCount(),
      cancel: cancel,
      progress: progress,
    ),
  );
  Future<int> deleteFiles(List<ManagedFile> files) async {
    var failed = 0;
    for (final file in files) {
      if (file.directory) {
        continue; // Never recursively delete folders or records.
      }
      for (final path in file.paths) {
        try {
          await ManagedFiles.remove(File(path));
        } catch (_) {
          failed++;
        }
      }
    }
    return failed;
  }
}

FileInventory scanFileInventory(
  String rawPath,
  String exportsPath, {
  List<String> backupPaths = const [],
}) {
  final entries = <ManagedFile>[];
  final errors = <String>[];
  void walk(String directory, FileFolder folder, {bool root = false}) {
    try {
      final entities = Directory(directory).listSync(followLinks: false);
      final names = entities.map((e) => p.basename(e.path)).toSet();
      for (final entity in entities) {
        final name = p.basename(entity.path);
        if (name == '.app-file-storage') continue;
        if (Platform.isIOS &&
            (name.endsWith('.file-storage-part') ||
                name.endsWith('.file-storage-write') ||
                name.endsWith('.file-storage-connection.lock'))) {
          continue;
        }
        if (root && name == AppStoragePaths.rawDetailsSubdir) continue;
        if (root &&
            RegExp(r'\.db-(wal|shm|journal)$').hasMatch(name) &&
            names.contains(
              name.replaceFirst(RegExp(r'-(wal|shm|journal)$'), ''),
            )) {
          continue;
        }
        try {
          // Links are visible but never followed into storage outside these roots.
          final isDir = entity is Directory;
          var category = folder;
          if (root) {
            category = isDir && name == 'sunwi'
                ? FileFolder.sunwi
                : !isDir && name.endsWith('.db') && !isSharingRecordsFile(name)
                ? FileFolder.backup
                : !isDir && name.endsWith('.xlsx')
                ? FileFolder.excel
                : FileFolder.other;
          }
          final stat = entity.statSync();
          final companions = <String>[];
          var size = isDir ? 0 : stat.size;
          if (root && !isDir && name.endsWith('.db')) {
            for (final suffix in ['-wal', '-shm', '-journal']) {
              if (names.contains('$name$suffix')) {
                companions.add('${entity.path}$suffix');
                try {
                  size += File('${entity.path}$suffix').lengthSync();
                } catch (_) {
                  errors.add('$name$suffix: 크기를 읽지 못했어요');
                }
              }
            }
          }
          entries.add(
            ManagedFile(
              path: entity.path,
              folder: category,
              size: size,
              modified: stat.modified,
              directory: isDir,
              companions: companions,
            ),
          );
          if (isDir) walk(entity.path, category);
        } catch (_) {
          errors.add('$name: 파일 정보를 읽지 못했어요');
        }
      }
    } catch (_) {
      errors.add('${p.basename(directory)}: 폴더를 읽지 못했어요');
    }
  }

  walk(rawPath, FileFolder.raw);
  if (Directory(exportsPath).existsSync()) {
    walk(exportsPath, FileFolder.other, root: true);
  }
  final scanned = {p.normalize(p.absolute(exportsPath))};
  for (final path in backupPaths) {
    if (!scanned.add(p.normalize(p.absolute(path)))) continue;
    // An absent old folder is normal. Existing unreadable folders still report an error.
    if (Directory(path).existsSync()) {
      walk(path, FileFolder.other, root: true);
    }
  }
  return FileInventory(entries, errors: errors);
}

List<ManagedFile> queryManagedFiles(
  List<ManagedFile> entries, {
  FileFolder? folder,
  String? parent,
  String search = '',
  FileSort sort = FileSort.recent,
  bool ascending = false,
}) {
  final needle = search.toLowerCase().trim();
  final directoryPaths = entries
      .where((f) => f.directory && f.folder == FileFolder.other)
      .map((f) => f.path)
      .toSet();
  final result = entries.where((f) {
    if (folder != null && f.folder != folder) return false;
    if (needle.isNotEmpty) {
      return !f.directory &&
          (parent == null || p.isWithin(parent, f.path)) &&
          f.paths.any(
            (path) => p.basename(path).toLowerCase().contains(needle),
          );
    }
    if (parent != null) return p.dirname(f.path) == parent;
    if (folder == FileFolder.other) {
      // Direct parents are enough: all traversed directories are in the snapshot.
      return !directoryPaths.contains(p.dirname(f.path));
    }
    return !f.directory;
  }).toList();
  result.sort((a, b) {
    if (a.directory != b.directory) return a.directory ? -1 : 1;
    var order = switch (sort) {
      FileSort.recent => a.modified.compareTo(b.modified),
      FileSort.name => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
      FileSort.size => a.size.compareTo(b.size),
    };
    if (order == 0) order = a.path.compareTo(b.path);
    return ascending ? order : -order;
  });
  return result;
}

class FileWorkCancel {
  bool cancelled = false;
  void cancel() => cancelled = true;
}

class RebuildResult {
  const RebuildResult(this.created, this.failed, this.cancelled);
  final int created;
  final int failed;
  final bool cancelled;
}

// One short-lived isolate per DB page, with corrupt rows isolated from their
// neighbours. A null result is counted only if that file actually needs writing.
List<Map<String, dynamic>?> _decodeRawPage(List<Map<String, Object?>> page) =>
    page.map((row) {
      try {
        final bytes = decompressAndVerifyRawDetail(
          row['raw_zlib'] as Uint8List,
          row['raw_sha256'] as String,
        );
        return jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      } catch (_) {
        return null;
      }
    }).toList();

Future<RebuildResult> rebuildRawFiles({
  required Directory directory,
  required Future<List<Map<String, Object?>>> Function(String) readPage,
  required int total,
  required FileWorkCancel cancel,
  required void Function(int, int) progress,
}) async {
  var after = '', created = 0, failed = 0, done = 0;
  while (!cancel.cancelled) {
    final page = await readPage(after);
    if (page.isEmpty || cancel.cancelled) break;
    final envelopes = await Isolate.run(() => _decodeRawPage(page));
    for (var index = 0; index < page.length; index++) {
      if (cancel.cancelled) break;
      final row = page[index];
      after = row['ID'] as String;
      try {
        final path = rawFilePath(after, directory);
        if (path == null) throw const FormatException('안전하지 않은 파일 이름');
        if (!await File(path).exists()) {
          final envelope = envelopes[index];
          if (envelope == null) throw const FormatException('손상된 원본');
          if (cancel.cancelled) break;
          // Same sanitizer and UTF-8 encoder as sync and the raw viewer.
          await writeRawDetailFile(after, envelope, dir: directory);
          created++;
        }
      } catch (_) {
        failed++;
      }
      progress(++done, total);
      await Future<void>.delayed(Duration.zero);
    }
  }
  return RebuildResult(created, failed, cancel.cancelled);
}
