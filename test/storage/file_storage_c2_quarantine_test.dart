import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/file_storage.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late String path;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('c2-quarantine-');
    path = '${root.path}/control.db';
  });
  tearDown(() async {
    DatabaseFiles.faultForTest = null;
    await root.delete(recursive: true);
  });
  Future<void> seed() async {
    for (final s in ['', '-wal', '-shm', '-journal']) {
      await File(path + s).writeAsString('old$s');
    }
  }

  test(
    'Dart quarantine resumes every partially moved file set before a fresh ledger',
    () async {
      await seed();
      DatabaseFiles.faultForTest = (point, target) {
        if (point == 'rename' && target.endsWith('-wal.lost.42')) {
          throw const FileSystemException('killed after main move');
        }
      };
      await expectLater(
        DatabaseQuarantine.quarantine(
          path,
          timestamp: 42,
          owner: () async => true,
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(File(path).existsSync(), isFalse);
      expect(File('$path-wal').existsSync(), isTrue);
      expect(File('$path.lost.42').readAsStringSync(), 'old');
      DatabaseFiles.faultForTest = null;
      await DatabaseQuarantine.beforeOpen(path, owner: () async => true);
      await DatabaseQuarantine.beforeOpen(path, owner: () async => true);
      for (final s in ['', '-wal', '-shm', '-journal']) {
        expect(File(path + s).existsSync(), isFalse);
        expect(File('$path$s.lost.42').readAsStringSync(), 'old$s');
      }
      expect(
        root.listSync().where(
          (e) => e.path.endsWith('.manifest.json.complete'),
        ),
        hasLength(1),
      );
      File(path).writeAsStringSync('new ledger');
      await DatabaseQuarantine.beforeOpen(path, owner: () async => true);
      expect(File(path).readAsStringSync(), 'new ledger');
    },
  );
  test(
    'Dart first prepared new-only is evidence recovered, not silently initialized',
    () async {
      await seed();
      DatabaseFiles.faultForTest = (point, target) {
        if (point == 'rename' && target.endsWith('.manifest.json')) {
          throw const FileSystemException('first metadata commit');
        }
      };
      await expectLater(
        DatabaseQuarantine.quarantine(
          path,
          timestamp: 43,
          owner: () async => true,
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        root.listSync().where((e) => e.path.endsWith('.manifest.json.new')),
        hasLength(1),
      );
      expect(File(path).readAsStringSync(), 'old');
      DatabaseFiles.faultForTest = null;
      await DatabaseQuarantine.beforeOpen(path, owner: () async => true);
      expect(File('$path.lost.43').readAsStringSync(), 'old');
      expect(File(path).existsSync(), isFalse);
    },
  );
  test('owner loss and malformed metadata preserve every byte', () async {
    await seed();
    final metadata = File(
      '$path.quarantine-11111111-1111-4111-8111-111111111111.manifest.json.new',
    )..writeAsStringSync('half');
    final before = {
      for (final e in root.listSync().whereType<File>())
        e.path: e.readAsBytesSync(),
    };
    await expectLater(
      DatabaseQuarantine.beforeOpen(path, owner: () async => false),
      throwsStateError,
    );
    await expectLater(
      DatabaseQuarantine.beforeOpen(path, owner: () async => true),
      throwsA(isA<Exception>()),
    );
    for (final e in before.entries) {
      expect(File(e.key).readAsBytesSync(), e.value);
    }
    expect(metadata.existsSync(), isTrue);
  });
}
