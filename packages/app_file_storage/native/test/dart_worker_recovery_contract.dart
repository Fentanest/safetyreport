import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'package:ffi/ffi.dart';
import 'package:app_file_storage/src/darwin_file_io.dart';
import 'package:app_file_storage/src/darwin_worker_observer.dart';
import 'package:app_file_storage/src/darwin_worker_names_host.dart';
import 'package:app_file_storage/src/darwin_tree_scope.dart';
import 'dart_coordinator_contract.dart' show CoordinatorProbe, require;

Future<void> _abruptWorker(List<Object?> args) async {
  final lib = DynamicLibrary.open(args[2]! as String), worker = args[3]! as int;
  final root = calloc<Uint64>(),
      handle = calloc<Uint64>(),
      name = (args[1]! as String).toNativeUtf8();
  final file = 'abrupt-orphan'.toNativeUtf8(), bytes = calloc<Uint8>(3);
  try {
    require(
      lib.lookupFunction<
            Int32 Function(Uint64, Pointer<Uint8>, Uint64, Pointer<Uint64>),
            int Function(int, Pointer<Uint8>, int, Pointer<Uint64>)
          >('sr_io_worker_root')(
            worker,
            name.cast(),
            (args[1]! as String).length,
            root,
          ) ==
          0,
      'abrupt worker root',
    );
    require(
      lib.lookupFunction<
            Int32 Function(
              Uint64,
              Uint64,
              Pointer<Uint8>,
              Uint64,
              Uint32,
              Pointer<Uint64>,
            ),
            int Function(int, int, Pointer<Uint8>, int, int, Pointer<Uint64>)
          >('sr_io_worker_open')(
            worker,
            root.value,
            file.cast(),
            13,
            DarwinFileIo.createExclusive,
            handle,
          ) ==
          0,
      'abrupt worker file',
    );
    bytes.asTypedList(3).setAll(0, [7, 8, 9]);
    require(
      lib.lookupFunction<
            Int32 Function(Uint64, Pointer<Uint8>, Uint64),
            int Function(int, Pointer<Uint8>, int)
          >('sr_write')(handle.value, bytes, 3) ==
          0,
      'abrupt worker write',
    );
    require(
      lib.lookupFunction<Int32 Function(Uint64), int Function(int)>('sr_sync')(
            handle.value,
          ) ==
          0,
      'abrupt worker sync',
    );
    (args[0]! as SendPort).send(true);
    await ReceivePort()
        .first; // parent kills this worker, bypassing close/finally
  } finally {
    calloc.free(root);
    calloc.free(handle);
    calloc.free(name);
    calloc.free(file);
    calloc.free(bytes);
  }
}

Future<void> _creator(List<Object?> args) async {
  final ready = args[0]! as SendPort,
      root = args[1]! as String,
      library = args[2]! as String;
  final native = CoordinatorProbe(library), owner = native.owner();
  final ticket = calloc<Uint64>();
  try {
    require(native.enter(owner, ticket) == 0, 'creator admission');
  } finally {
    calloc.free(ticket);
  }
  await DarwinFileWorkerObserver.watchOwner(owner, library: library);
  final worker = await DarwinFileWorkerObserver.registerWorker(
    owner,
    library: library,
  );
  final opened = ReceivePort();
  final abrupt = await Isolate.spawn(_abruptWorker, [
    opened.sendPort,
    root,
    library,
    worker,
  ], paused: true);
  await DarwinFileWorkerObserver.watchWorker(worker, abrupt, library: library);
  abrupt.resume(abrupt.pauseCapability!);
  require(await opened.first == true, 'actual worker opened');
  opened.close();
  ready.send(['abrupt', owner, abrupt, lookupWorkerObserver()]);
  await DarwinFileWorkerObserver.closed(worker, library: library);
  final io = await DarwinFileIo.openRoot(
    root,
    hostLibraryPath: library,
    owner: owner,
  );
  final tree =
      await io.coordinate(owner, 'treeCreate', {
            'parent': '',
            'prefix': 'ffi-tree-',
            'database': true,
          })
          as String;
  final permit =
      await io.coordinate(owner, 'treeBegin', {
            'path': '$tree/input.db',
            'mode': 1,
            'held': <int>[],
          })
          as int;
  require(permit != 0, 'native tree permit');
  try {
    await io.open('$tree/input.db', DarwinFileIo.createExclusive);
    throw StateError('tree allowed unpermitted IO');
  } on DarwinStorageException catch (e) {
    require(e.kind == 1, 'native gate reports Busy');
  }
  await withDarwinTreePermit(permit, () async {
    await io.coordinate(owner, 'treeCheck', {
      'path': '$tree/input.db',
      'held': darwinTreePermits,
      'private': false,
    });
    final staged = await io.open(
      '$tree/input.db',
      DarwinFileIo.createExclusive,
    );
    try {
      await io.write(staged, Uint8List.fromList([42, 0, 255]));
      await io.sync(staged);
    } finally {
      await io.close(staged);
    }
  });
  await io.coordinate(owner, 'treeEnd', {'permit': permit});
  final cleanup =
      await io.coordinate(owner, 'treeBegin', {
            'path': tree,
            'mode': 2,
            'held': <int>[],
          })
          as int;
  await io.coordinate(owner, 'treeRemove', {'path': tree, 'permit': cleanup});
  await io.coordinate(owner, 'treeEnd', {'permit': cleanup});
  require(!await Directory('$root/$tree').exists(), 'native tree removed');
  final h = await io.open('orphan', DarwinFileIo.createExclusive);
  await io.write(h, Uint8List.fromList([0, 255, 42]));
  await io.sync(h);
  ready.send(['creator', owner, lookupWorkerObserver()]);
  await ReceivePort().first; // killed without finally/close/ticket completion
}

Future<void> main(List<String> args) async {
  final root = await Directory.systemTemp.createTemp('sr-worker-exit-');
  final ready = ReceivePort();
  final inbox = StreamIterator<Object?>(ready);
  final native = CoordinatorProbe(args[0]);
  final probe = DynamicLibrary.open(args[1]);
  final device = calloc<Uint64>(),
      inode = calloc<Uint64>(),
      count = calloc<Uint64>(),
      state = calloc<Uint32>();
  final inodeCall = probe
      .lookupFunction<
        Int32 Function(Pointer<Utf8>, Pointer<Uint64>, Pointer<Uint64>),
        int Function(Pointer<Utf8>, Pointer<Uint64>, Pointer<Uint64>)
      >('sr_test_file_inode');
  final countCall = probe
      .lookupFunction<
        Int32 Function(Uint64, Uint64, Pointer<Uint64>),
        int Function(int, int, Pointer<Uint64>)
      >('sr_test_inode_fds');
  SendPort? observer;
  try {
    final creator = await Isolate.spawn(_creator, [
      ready.sendPort,
      root.path,
      args[0],
    ]);
    require(await inbox.moveNext(), 'abrupt worker ready');
    final first = inbox.current! as List;
    final owner = first[1] as int;
    observer = first[3] as SendPort;
    final crashPath = '${root.path}/abrupt-orphan'.toNativeUtf8();
    try {
      require(
        inodeCall(crashPath, device, inode) == 0,
        'abrupt independent inode',
      );
    } finally {
      calloc.free(crashPath);
    }
    require(
      countCall(device.value, inode.value, count) == 0 && count.value > 0,
      'abrupt independent open FD',
    );
    (first[2] as Isolate).kill(priority: Isolate.immediate);
    require(
      await inbox.moveNext(),
      'creator ready after actual worker close receipt',
    );
    final started = inbox.current! as List;
    require(
      started[0] == 'creator' && started[1] == owner,
      'creator receipt phase',
    );
    require(
      countCall(device.value, inode.value, count) == 0 && count.value == 0,
      'abrupt worker independent closed FD',
    );
    require(
      (await File('${root.path}/abrupt-orphan').readAsBytes()).join(',') ==
          '7,8,9',
      'abrupt worker bytes preserved',
    );
    final path = '${root.path}/orphan'.toNativeUtf8();
    try {
      require(inodeCall(path, device, inode) == 0, 'independent inode');
    } finally {
      calloc.free(path);
    }
    require(
      countCall(device.value, inode.value, count) == 0 && count.value > 0,
      'independent open FD before exit',
    );
    creator.kill(priority: Isolate.immediate);
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (true) {
      require(native.state(owner, state) == 0, 'owner observation');
      if (state.value == 2) break;
      if (DateTime.now().isAfter(deadline)) {
        throw StateError('file exit receipt not completed');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    require(
      countCall(device.value, inode.value, count) == 0 && count.value == 0,
      'independent FD close receipt',
    );
    require(
      (await File('${root.path}/orphan').readAsBytes()).join(',') == '0,255,42',
      'orphan bytes preserved',
    );
    stdout.writeln(
      'PASS actual creator kill / independent IO observer / orphan FD closure / barrier receipt / bytes preserved',
    );
  } catch (e, st) {
    stderr.writeln('PRIMARY FAILURE: $e\n$st');
    rethrow;
  } finally {
    await inbox.cancel();
    ready.close();
    if (observer != null) {
      final reply = ReceivePort();
      observer.send({'op': 'shutdownIfIdle', 'reply': reply.sendPort});
      try {
        final result = await reply.first;
        stderr.writeln('observer shutdown: $result');
        require(result == true, 'test observer idle shutdown');
      } finally {
        reply.close();
      }
    }
    calloc.free(device);
    calloc.free(inode);
    calloc.free(count);
    calloc.free(state);
    await root.delete(recursive: true);
  }
}
