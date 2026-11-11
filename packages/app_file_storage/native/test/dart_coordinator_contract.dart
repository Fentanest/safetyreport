import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:app_file_storage/src/darwin_owner_barrier.dart';
import 'package:app_file_storage/src/darwin_file_io.dart';

void require(bool value, String message) {
  if (!value) throw StateError(message);
}

class CoordinatorProbe {
  CoordinatorProbe(String? path)
    : lib = path == null ? DynamicLibrary.process() : DynamicLibrary.open(path);
  final DynamicLibrary lib;
  late final register = lib
      .lookupFunction<
        Int32 Function(Pointer<Uint64>),
        int Function(Pointer<Uint64>)
      >('sr_owner_register');
  late final enter = lib
      .lookupFunction<
        Int32 Function(Uint64, Pointer<Uint64>),
        int Function(int, Pointer<Uint64>)
      >('sr_owner_enter');
  late final detach = lib
      .lookupFunction<Int32 Function(Uint64), int Function(int)>(
        'sr_owner_detach',
      );
  late final state = lib
      .lookupFunction<
        Int32 Function(Uint64, Pointer<Uint32>),
        int Function(int, Pointer<Uint32>)
      >('sr_owner_state');
  late final release = lib
      .lookupFunction<Int32 Function(Uint64, Uint64), int Function(int, int)>(
        'sr_lease_release',
      );
  int owner() {
    final out = calloc<Uint64>();
    try {
      require(register(out) == 0, 'owner registration');
      return out.value;
    } finally {
      calloc.free(out);
    }
  }
}

/// Synthetic owner across two Dart isolates using the *product-linked* singleton.
/// This is not the required two-Flutter-engine/helper/SQLite recovery test.
Future<void> coordinatorContract({String? hostLibraryPath}) async {
  final native = CoordinatorProbe(hostLibraryPath);
  final owner = native.owner();
  final ticket = await Isolate.run(() {
    final remote = CoordinatorProbe(hostLibraryPath);
    final out = calloc<Uint64>();
    try {
      require(remote.enter(owner, out) == 0, 'cross-isolate admission');
      return out.value;
    } finally {
      calloc.free(out);
    }
  });
  final state = calloc<Uint32>(), out = calloc<Uint64>();
  try {
    require(native.detach(owner) == 16, 'detach waits for admitted work');
    require(
      native.state(owner, state) == 0 && state.value == 1,
      'barrier pending',
    );
    require(
      native.enter(owner, out) == 16 && out.value == 0,
      'admission closed',
    );
    require(native.release(owner, ticket) == 0, 'worker completion');
    require(native.release(owner, ticket) == 0, 'completion is idempotent');
    require(
      native.state(owner, state) == 0 && state.value == 2,
      'barrier completed',
    );
    require(native.detach(owner) == 0, 'detach is idempotent');
  } finally {
    calloc.free(state);
    calloc.free(out);
  }
  final asyncOwner = native.owner();
  final barrier = DarwinOwnerBarrier(asyncOwner, library: native.lib);
  final complete = Completer<void>();
  final operation = barrier.run(() => complete.future);
  require(native.detach(asyncOwner) == 16, 'async operation holds barrier');
  var refused = false;
  try {
    await barrier.run(() async => throw StateError('must not run'));
  } on DarwinStorageException catch (e) {
    refused = e.operation == 'owner_enter' && e.errno == 16;
  }
  require(refused, 'async operation admission closed');
  complete.complete();
  await operation;
  final observed = calloc<Uint32>();
  try {
    require(
      native.state(asyncOwner, observed) == 0 && observed.value == 2,
      'async completion finishes detach',
    );
  } finally {
    calloc.free(observed);
  }
  final failingOwner = native.owner();
  try {
    await DarwinOwnerBarrier(
      failingOwner,
      library: native.lib,
    ).run<void>(() async => throw StateError('synthetic IO failure'));
    throw StateError('expected IO error');
  } on StateError catch (e) {
    require(e.message == 'synthetic IO failure', 'original error retained');
  }
  require(native.detach(failingOwner) == 0, 'failed IO releases ticket');
  stdout.writeln(
    'PASS product singleton owner admission / isolate ticket / detach barrier',
  );
}

Future<void> workerReceiptContract(
  Directory root, {
  String? hostLibraryPath,
}) async {
  final probe = CoordinatorProbe(hostLibraryPath);
  final dead = probe.owner(), next = probe.owner();
  final io = await DarwinFileIo.openRoot(
    root.path,
    hostLibraryPath: hostLibraryPath,
  );
  const host = 'abc0123456789def';
  const lock = 'worker-receipt.lock';
  Future<Object?> call(int owner, String method, Map<String, Object?> args) =>
      io.coordinate(owner, method, args);
  try {
    final pending = await call(dead, 'dbConnect', {
      'lock': lock,
      'role': 'pending',
      'hostId': host,
      'reservation': 42,
    });
    final write = await call(dead, 'dbWrite', {'token': pending});
    await call(dead, 'dbTag', {
      'token': pending,
      // The product omits role: the channel contract defaults to handle.
      'hostId': host,
      'sqliteId': 99,
    });
    final snapshot = (await call(next, 'snapshot', {}))! as Map;
    final rows = snapshot['rows']! as List;
    final row = (rows.singleWhere((dynamic r) => r['id'] == pending) as Map);
    final ownerName =
        ((dead >> 32) & 0xffffffff).toRadixString(16).padLeft(8, '0') +
        (dead & 0xffffffff).toRadixString(16).padLeft(8, '0');
    require(
      row['owner'] == ownerName &&
          row['path'] == lock &&
          row['host'] == host &&
          row['role'] == 1 &&
          row['resource'] == 99,
      'FFI snapshot ABI and uint64 owner bits',
    );
    require(
      rows.any((dynamic r) => r['id'] == write && r['parent'] == pending),
      'FFI write parent',
    );
    final claim = (await call(next, 'dbReclaimClaim', {'lock': lock}))! as Map;
    require(probe.detach(dead) == 0, 'receipt target detached');
    final released = await call(next, 'dbReclaimFinish', {
      'lock': lock,
      'claimId': claim['claimId'],
      'owner': ownerName,
      'hostId': host,
      'closedIds': [99],
    });
    require(released == 2, 'FFI receipt releases exact parent+write');
    await call(next, 'dbReclaimDone', {
      'claimId': claim['claimId'],
      'released': released,
    });
    final result =
        (await call(next, 'dbReclaimResult', {'lock': lock}))! as Map;
    require(
      result['revision'] == 1 &&
          result['releasedTotal'] == 2 &&
          result['operationId'] == claim['operationId'],
      'FFI claim/result ABI',
    );
    await io.unlink(lock);
  } finally {
    await io.dispose();
    probe.detach(next);
  }
  stdout.writeln(
    'PASS worker coordinator FFI / tagged reservation / snapshot ABI / receipt / result',
  );
}

Future<void> main(List<String> args) async {
  await coordinatorContract(hostLibraryPath: args.single);
  final root = await Directory.systemTemp.createTemp('sr-receipt-contract-');
  try {
    await workerReceiptContract(root, hostLibraryPath: args.single);
  } finally {
    await root.delete(recursive: true);
  }
}
