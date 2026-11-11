import 'dart:convert';
import 'dart:io';

import 'package:app_file_storage/src/darwin_database_file_kernel.dart';
import 'package:app_file_storage/src/darwin_file_io.dart';

void require(bool condition) {
  if (!condition) throw StateError('kernel_contract_failed');
}

Future<void> refused(Future<void> Function() operation) async {
  var rejected = false;
  try {
    await operation();
  } catch (_) {
    rejected = true;
  }
  require(rejected);
}

/// Shared host/product test; dart:io here is an independent byte/path observer,
/// not the kernel implementation. The caller owns an isolated private fixture.
Future<void> kernelContract(
  Directory root,
  DarwinFileIo io, {
  String? hostLibraryPath,
}) async {
  final points = <String>[];
  final admissions = <String>[];
  String? fail;
  Future<void> Function(String point, String path)? action;
  final kernel = DarwinDatabaseFileKernel(
    root: root.path,
    files: io,
    admit: (path, {required read}) async {
      admissions.add('$read:$path');
    },
    fault: (point, path) async {
      points.add(point);
      if (point == fail) throw StateError('injected_$point');
      await action?.call(point, path);
    },
  );
  File file(String name) => File('${root.path}/$name');
  final bytes = utf8.encode('한글\nNULL≠빈 문자열\n${'0123456789' * 20000}');
  await kernel.writeBytes(file('source'), bytes);
  await kernel.copy(file('source'), file('nested/copy'));
  require(
    base64Encode(await file('nested/copy').readAsBytes()) ==
        base64Encode(bytes),
  );
  require(
    await kernel.hash(file('source')) == await kernel.hash(file('nested/copy')),
  );
  require(points.where((point) => point == 'copy_chunk').length > 1);
  require(
    points.contains('file_sync') &&
        points.contains('rename') &&
        points.contains('published'),
  );
  await kernel.sync(file('nested/copy'));
  await refused(
    () => kernel.copy(file('source'), file('nested/copy'), replace: false),
  );
  await kernel.writeBytes(file('source'), [1, 2, 3]);
  require((await file('source').readAsBytes()).join(',') == '1,2,3');
  await kernel.writeBytes(file('source'), bytes);
  require((await file('source').length()) == bytes.length);
  fail = 'file_sync';
  await refused(() => kernel.writeBytes(file('source'), [0]));
  fail = null;
  require(
    base64Encode(await file('source').readAsBytes()) == base64Encode(bytes),
  );
  require(await file('source.file-storage-write').exists());
  await refused(() => kernel.writeBytes(file('source'), [9]));
  require(
    base64Encode(await file('source').readAsBytes()) == base64Encode(bytes),
  );
  await kernel.remove(file('source.file-storage-write'));
  final journal = <String, Object?>{'version': 1, '한글': '\n', 'null': null};
  await kernel.writeJournal(file('exchange.json'), journal);
  require(await file('exchange.json').readAsString() == jsonEncode(journal));
  require(
    points.contains('journal_sync') && points.contains('journal_committed'),
  );
  await kernel.writeJournal(file('exchange.json'), {'version': 1});
  require(await file('exchange.json').readAsString() == '{"version":1}');

  fail = 'copy_chunk';
  await refused(() => kernel.copy(file('source'), file('failed')));
  require(!await file('failed.file-storage-part').exists());
  require(!await file('failed').exists());
  require(await file('source').length() == bytes.length);
  fail = null;
  // A stage from another/interrupted call is never truncated or retired.
  await file('failed.file-storage-part').writeAsBytes([1, 2, 3, 0, 255]);
  final partial = await file('failed.file-storage-part').readAsBytes();
  await refused(() => kernel.copy(file('source'), file('failed')));
  require(
    base64Encode(partial) ==
        base64Encode(await file('failed.file-storage-part').readAsBytes()),
  );
  fail = 'journal_sync';
  await refused(
    () => kernel.writeJournal(file('exchange.json'), {'version': 2}),
  );
  require(await file('exchange.json').readAsString() == '{"version":1}');
  require(await file('exchange.json.tmp').exists());
  fail = null;
  await refused(
    () => kernel.writeJournal(file('exchange.json'), {'version': 3}),
  );
  action = (point, path) async {
    if (point == 'file_sync' && path == file('swapped').path) {
      await file('source').rename(file('source.old').path);
      await file('source').writeAsBytes(bytes);
    }
  };
  // Equal bytes do not make a replacement inode the admitted source.
  await refused(() => kernel.copy(file('source'), file('swapped')));
  require(!await file('swapped').exists());
  require(await file('swapped.file-storage-part').exists());
  require(await file('swapped.file-storage-part').exists());
  action = null;
  fail = 'published';
  await refused(() => kernel.copy(file('source'), file('published-fault')));
  require(
    base64Encode(await file('published-fault').readAsBytes()) ==
        base64Encode(bytes),
  );
  require(!await file('published-fault.file-storage-part').exists());
  fail = null;
  await Link(file('alias').path).create(file('source').path);
  await refused(() => kernel.hash(file('alias')));
  await refused(() => kernel.hash(file('../escape')));
  await refused(() => kernel.hash(file('nested/../source')));
  await refused(() => kernel.remove(root, recursive: true));
  await kernel.remove(file('missing'));
  await kernel.remove(file('nested/copy'));
  require(!await file('nested/copy').exists());
  final sourceRoot = await Directory('${root.path}/independent-root').create();
  final sourceIo = await DarwinFileIo.openRoot(
    sourceRoot.path,
    hostLibraryPath: hostLibraryPath,
  );
  final sourceKernel = DarwinDatabaseFileKernel(
    root: sourceRoot.path,
    files: sourceIo,
    admit: (path, {required read}) async {
      admissions.add('$read:$path');
    },
    fault: (point, path) {},
  );
  try {
    final source = File('${sourceRoot.path}/same-name');
    await sourceKernel.writeBytes(source, bytes);
    await kernel.copyFrom(sourceKernel, source, file('same-name'));
    require(
      await sourceKernel.hash(source) == await kernel.hash(file('same-name')),
    );
    require(
      base64Encode(await file('same-name').readAsBytes()) ==
          base64Encode(bytes),
    );
    fail = 'copy_chunk';
    await refused(
      () => kernel.copyFrom(sourceKernel, source, file('cross-root-fault')),
    );
    fail = null;
    require(!await file('cross-root-fault.file-storage-part').exists());
    require(!await file('cross-root-fault').exists());
    require(base64Encode(await source.readAsBytes()) == base64Encode(bytes));
  } finally {
    await sourceIo.dispose();
  }
  require(admissions.isNotEmpty);
}

Future<void> main(List<String> args) async {
  final temporary = await Directory.systemTemp.createTemp('sr-kernel-');
  final root = Directory(await temporary.resolveSymbolicLinks());
  final io = await DarwinFileIo.openRoot(
    root.path,
    hostLibraryPath: args.single,
  );
  try {
    await kernelContract(root, io, hostLibraryPath: args.single);
    stdout.writeln(
      'PASS Darwin kernel: checked multichunk bytes/hash, v1 JSON, durable replace, faults retire only proven-owned duplicates; preserve unknown/source-changed stage/journal, no-follow, traversal, GC refusal',
    );
  } finally {
    await io.dispose();
    await root.delete(recursive: true);
  }
}
