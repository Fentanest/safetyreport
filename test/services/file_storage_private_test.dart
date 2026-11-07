import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/raw_detail.dart';

class _FaultFile implements File {
  _FaultFile(this.file, this.failure);
  final File file;
  final String failure;
  @override
  String get path => file.path;
  @override
  File get absolute => file.absolute;
  @override
  Directory get parent => file.parent;
  @override
  Future<bool> exists() => file.exists();
  @override
  Future<File> writeAsBytes(
    List<int> bytes, {
    FileMode mode = FileMode.write,
    bool flush = false,
  }) async {
    await file.writeAsBytes(
      failure == 'write' ? bytes.take(2).toList() : bytes,
      mode: mode,
      flush: flush,
    );
    if (failure == 'write') {
      throw const FileSystemException('synthetic partial write');
    }
    return this;
  }

  @override
  Future<File> rename(String path) async {
    if (failure == 'rename') {
      throw const FileSystemException('synthetic publish failure');
    }
    return file.rename(path);
  }

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      file.delete(recursive: recursive);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _FaultIO extends IOOverrides {
  _FaultIO(this.failure);
  final String failure;
  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return path.endsWith('.file-storage-part')
        ? _FaultFile(file, failure)
        : file;
  }
}

void main() {
  late Directory root;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('file-storage-');
  });
  tearDown(() async {
    await root.delete(recursive: true);
  });

  test(
    'raw write sanitizes, overwrites atomically and leaves no temp files',
    () async {
      for (var i = 0; i < 3; i++) {
        await writeRawDetailFile('report', {
          'result': {'C_NAME': 'secret', 'text': '한글 $i'},
        }, dir: root);
        final text = await File('${root.path}/report.json').readAsString();
        expect(text, isNot(contains('secret')));
        expect((jsonDecode(text)['result'] as Map)['text'], '한글 $i');
        expect(
          root.listSync().whereType<File>().map((f) => f.uri.pathSegments.last),
          ['report.json'],
        );
      }
    },
  );

  for (final failure in ['write', 'rename']) {
    test(
      '$failure failure preserves complete previous file and cleans partial data',
      () async {
        final target = File('${root.path}/report.json');
        await target.writeAsString('{"old":"한글"}');
        await expectLater(
          IOOverrides.runWithIOOverrides(
            () => writeRawDetailFile('report', {
              'result': {'value': 'next'},
            }, dir: root),
            _FaultIO(failure),
          ),
          throwsA(isA<FileSystemException>()),
        );
        expect(await target.readAsString(), '{"old":"한글"}');
        expect(
          await File('${target.path}.file-storage-part').exists(),
          isFalse,
        );
        expect(await File('${target.path}.tmp').exists(), isFalse);
        // Failed operations release the lock; a retry must make progress.
        await writeRawDetailFile('report', {
          'result': {'value': 'retry'},
        }, dir: root);
        expect(
          jsonDecode(await target.readAsString())['result']['value'],
          'retry',
        );
      },
    );
  }

  for (final original in <String?>[null, '{broken', '[]', '{}']) {
    test(
      'legacy tmp recovery is conditional on complete object: $original',
      () async {
        final target = File('${root.path}/report.json');
        final legacy = File('${target.path}.tmp');
        if (original != null) await target.writeAsString(original);
        await legacy.writeAsString('possible only recovery copy');
        await writeRawDetailFile('report', {
          'result': {'value': 'new'},
        }, dir: root);
        expect(await legacy.exists(), original != '{}');
        if (original != '{}') {
          expect(await legacy.readAsString(), 'possible only recovery copy');
        }
        expect(
          jsonDecode(await target.readAsString())['result']['value'],
          'new',
        );
      },
    );
  }

  test(
    'killed child leaves incomplete stage; restart recovers without corrupting final',
    () async {
      final target = File('${root.path}/report.json');
      await target.writeAsString('{"complete":true}');
      final child = await Process.start('python3', [
        '-u',
        'test/support/file_storage_interruption_child.py',
        target.path,
      ]);
      final ready = await child.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .first
          .timeout(const Duration(seconds: 30));
      expect(ready, 'stage-written');
      expect(child.kill(ProcessSignal.sigkill), isTrue);
      await child.exitCode.timeout(const Duration(seconds: 10));
      expect(await target.readAsString(), '{"complete":true}');
      expect(await File('${target.path}.file-storage-part').exists(), isTrue);
      await writeRawDetailFile('report', {
        'result': {'value': 'after restart'},
      }, dir: root);
      expect(await File('${target.path}.file-storage-part').exists(), isFalse);
      expect(
        jsonDecode(await target.readAsString())['result']['value'],
        'after restart',
      );
    },
  );

  test(
    'same-ID concurrent writers produce one complete JSON and no temp',
    () async {
      await Future.wait(
        List.generate(
          30,
          (n) => writeRawDetailFile('report', {
            'result': {'n': n, 'text': '한글' * 100},
          }, dir: root),
        ),
      );
      expect(
        jsonDecode(
          await File('${root.path}/report.json').readAsString(),
        )['result']['n'],
        29,
      );
      expect(
        root.listSync().whereType<File>().map((f) => f.uri.pathSegments.last),
        ['report.json'],
      );
    },
  );

  test(
    'serialization failure cannot touch old final or orphan recovery file',
    () async {
      final target = File('${root.path}/report.json');
      await target.writeAsString('{"old":true}');
      await File('${target.path}.tmp').writeAsString('preserve');
      await expectLater(
        writeRawDetailFile('report', {'invalid': Object()}, dir: root),
        throwsA(isA<JsonUnsupportedObjectError>()),
      );
      expect(await target.readAsString(), '{"old":true}');
      expect(await File('${target.path}.tmp').readAsString(), 'preserve');
    },
  );

  test(
    'public destinations and symbolic-link write targets are rejected',
    () async {
      await expectLater(
        PrivateFiles.writeText(File('/storage/emulated/0/Documents/x'), 'x'),
        throwsArgumentError,
      );
      final outside = File('${root.path}/outside');
      await outside.writeAsString('keep');
      final link = Link('${root.path}/report.json');
      await link.create(outside.path);
      await expectLater(
        writeRawDetailFile('report', {}, dir: root),
        throwsA(isA<FileSystemException>()),
      );
      expect(await outside.readAsString(), 'keep');
    },
  );
}
