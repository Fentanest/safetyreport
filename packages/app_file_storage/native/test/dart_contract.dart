import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:app_file_storage/src/darwin_file_io.dart';

void require(bool condition) {
  if (!condition) throw StateError('contract_failed');
}

Future<void> refused(Future<Object?> Function() operation) async {
  try {
    await operation();
  } on DarwinStorageException {
    return;
  }
  throw StateError('expected_storage_refusal');
}

Future<void> main(List<String> args) async {
  if (args.length != 1) throw ArgumentError('absolute dylib path required');
  final directory = await Directory.systemTemp.createTemp('sr-dart-contract-');
  final a = await DarwinFileIo.openRoot(
    directory.path,
    hostLibraryPath: args[0],
  );
  final b = await DarwinFileIo.openRoot(
    directory.path,
    hostLibraryPath: args[0],
  );
  try {
    await a.mkdir('family');
    await refused(
      () => a.open('bad\x00truncated', DarwinFileIo.createExclusive),
    );
    await refused(() => a.open('../escape', DarwinFileIo.createExclusive));
    final h = await a.open('family/db', DarwinFileIo.createExclusive);
    final bytes = Uint8List.fromList(utf8.encode('한글\nNULL≠빈 문자열\n'));
    await a.write(h, bytes);
    await a.sync(h);
    require((await a.identity(h)).size == bytes.length);
    await a.matches('family/db', h);
    await refused(a.dispose);
    await refused(() => b.close(h));
    await refused(() => b.identity(h));
    await refused(() => b.matches('family/db', h));
    await a.close(h);
    final reader = await a.open('family/db', DarwinFileIo.readOnly);
    final copy = await a.read(reader);
    require(base64Encode(copy) == base64Encode(bytes));
    require((await a.read(reader)).isEmpty);
    await a.close(reader);
    await a.rename('family/db', 'family/moved');
    await a.unlink('family/moved');
    final la = await a.open('family/lock', DarwinFileIo.lockFile);
    final lb = await b.open('family/lock', DarwinFileIo.lockFile);
    await a.range(la, 1, 1);
    await refused(() => b.range(lb, 1, 2));
    await a.close(la);
    await b.range(lb, 1, 2);
    await b.close(lb);
    await a.unlink('family/lock');
    stdout.writeln(
      'PASS Dart FFI worker / checked bytes / NUL / independent isolates / OFD / handle scope / refusal preserves worker',
    );
  } finally {
    await a.dispose();
    await b.dispose();
    await directory.delete(recursive: true);
  }
}
