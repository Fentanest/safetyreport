import 'dart:async';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/cache_hygiene.dart';

void main() {
  late Directory root;
  setUp(() {
    root = Directory.systemTemp.createTempSync('stream-storage-');
  });
  tearDown(() {
    root.deleteSync(recursive: true);
  });

  test(
    'stream errors and validation failures preserve the previous file and clean transfers',
    () async {
      final target = File('${root.path}/ready.db')
        ..writeAsStringSync('previous');
      for (final invalidLength in [false, true]) {
        final stream = invalidLength
            ? Stream<List<int>>.value([1, 2])
            : Stream<List<int>>.multi((sink) {
                sink.add([1, 2]);
                sink.addError(StateError('broken stream'));
                sink.close();
              });
        await expectLater(
          PrivateFiles.writeStream(
            target,
            stream,
            validate: (_, count) async {
              if (count != 3) throw StateError('invalid length');
            },
          ),
          throwsStateError,
        );
        expect(target.readAsStringSync(), 'previous');
        final bookkeeping = Directory('${root.path}/.app-file-storage');
        expect(bookkeeping.listSync().whereType<Directory>(), isEmpty);
      }
    },
  );

  test(
    'GC preserves a live transfer and removes an abandoned transfer after its scope ends',
    () async {
      await PrivateFiles.withStagingFile(root, (stage) async {
        await stage.writeStream(Stream.value([1, 2, 3]));
        final future = DateTime.now().add(const Duration(days: 30));
        final report = await CacheHygiene.run(
          roots: [root],
          now: future,
          aggressive: true,
        );
        expect(report.deletedEntries, 0);
        expect(stage.file.readAsBytesSync(), [1, 2, 3]);
        return 0;
      });
      final abandoned = Directory(
        '${root.path}/.app-file-storage/transfer-abandoned',
      )..createSync();
      File('${abandoned.path}/content.part').writeAsBytesSync([4, 5]);
      final report = await CacheHygiene.run(
        roots: [root],
        now: DateTime.now().add(const Duration(days: 30)),
        aggressive: true,
      );
      expect(report.deletedEntries, 1);
      expect(abandoned.existsSync(), isFalse);
    },
  );

  test(
    'bounded streaming publishes only after validation and reports chunks',
    () async {
      final target = File('${root.path}/ready.db');
      var chunks = 0;
      var checked = false;
      final count = await PrivateFiles.writeStream(
        target,
        Stream.fromIterable(
          List.generate(100, (_) => List<int>.filled(8192, 7)),
        ),
        onChunk: (_) => chunks++,
        validate: (file, size) async {
          expect(target.existsSync(), isFalse);
          expect(file.lengthSync(), size);
          checked = true;
        },
      );
      expect(count, 819200);
      expect(chunks, 100);
      expect(checked, isTrue);
      expect(target.lengthSync(), count);
    },
  );
  test(
    'a GC activity keeps an old target until the operation releases it',
    () async {
      final file = File('${root.path}/backup_data_old.db')
        ..writeAsStringSync('previous');
      final future = DateTime.now().add(const Duration(days: 30));
      await PrivateFiles.withActivity(file, () async {
        final report = await CacheHygiene.run(
          roots: [root],
          now: future,
          aggressive: true,
        );
        expect(report.deletedEntries, 0);
        expect(file.readAsStringSync(), 'previous');
      });
      final report = await CacheHygiene.run(
        roots: [root],
        now: future,
        aggressive: true,
      );
      expect(report.deletedEntries, 1);
      expect(file.existsSync(), isFalse);
    },
  );
}
