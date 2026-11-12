import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'darwin_file_io.dart';

/// Native admission tickets span the entire asynchronous file operation.
/// Only short registry calls run here; bulk IO stays in DarwinFileIo's worker.
/// Completing a ticket says nothing about SQLite handles or recovery receipts.
final class DarwinOwnerBarrier {
  DarwinOwnerBarrier(this.owner, {DynamicLibrary? library})
    : _library = library ?? DynamicLibrary.process();
  final int owner;
  final DynamicLibrary _library;
  late final _enter = _library
      .lookupFunction<
        Int32 Function(Uint64, Pointer<Uint64>),
        int Function(int, Pointer<Uint64>)
      >('sr_owner_enter');
  late final _release = _library
      .lookupFunction<Int32 Function(Uint64, Uint64), int Function(int, int)>(
        'sr_lease_release',
      );
  late final _kind = _library
      .lookupFunction<Uint32 Function(Int32), int Function(int)>(
        'sr_error_kind',
      );

  late final _health = _library
      .lookupFunction<Int32 Function(), int Function()>('sr_storage_health');

  Future<T> run<T>(Future<T> Function() body) async {
    final out = calloc<Uint64>();
    late final int ticket;
    try {
      final error = _enter(owner, out);
      if (error != 0) {
        throw DarwinStorageException('owner_enter', error, _kind(error));
      }
      ticket = out.value;
    } finally {
      calloc.free(out);
    }
    try {
      return await body();
    } finally {
      var error = _release(owner, ticket);
      if (error == 0) error = _health();
      if (error != 0) {
        throw DarwinStorageException('owner_complete', error, _kind(error));
      }
    }
  }
}
