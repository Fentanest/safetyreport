import 'dart:convert';
import 'dart:ffi';
import 'package:ffi/ffi.dart';
import 'darwin_file_io.dart';

/// Worker-only tree bindings. The C singleton authorizes ownership, children,
/// and GC boundaries; a Dart zone merely transports opaque native permits.
final class DarwinTreeNative {
  DarwinTreeNative(this.lib, this.root);
  final DynamicLibrary lib;
  final int root;
  late final _health = lib.lookupFunction<Int32 Function(), int Function()>(
    'sr_storage_health',
  );
  late final _kind = lib
      .lookupFunction<Uint32 Function(Int32), int Function(int)>(
        'sr_error_kind',
      );
  void check(int error) {
    if (error == 0) error = _health();
    if (error != 0) throw DarwinStorageException('tree', error, _kind(error));
  }

  T path<T>(String value, T Function(Pointer<Uint8>, int) body) {
    final bytes = utf8.encode(value), pointer = value.toNativeUtf8();
    try {
      return body(pointer.cast(), bytes.length);
    } finally {
      calloc.free(pointer);
    }
  }

  T permits<T>(List<int> values, T Function(Pointer<Uint64>, int) body) {
    final p = calloc<Uint64>(values.isEmpty ? 1 : values.length);
    try {
      for (var i = 0; i < values.length; i++) {
        p[i] = values[i];
      }
      return body(p, values.length);
    } finally {
      calloc.free(p);
    }
  }

  Object? call(int owner, String method, Map<String, Object?> args) {
    final out = calloc<Uint64>();
    try {
      switch (method) {
        case 'treeCreate':
          final bytes = calloc<Uint8>(1024);
          try {
            path(
              args['parent']! as String,
              (parent, pn) => path(args['prefix']! as String, (prefix, fn) {
                check(
                  lib.lookupFunction<
                    Int32 Function(
                      Uint64,
                      Uint64,
                      Pointer<Uint8>,
                      Uint64,
                      Pointer<Uint8>,
                      Uint64,
                      Uint32,
                      Pointer<Uint8>,
                      Uint64,
                      Pointer<Uint64>,
                    ),
                    int Function(
                      int,
                      int,
                      Pointer<Uint8>,
                      int,
                      Pointer<Uint8>,
                      int,
                      int,
                      Pointer<Uint8>,
                      int,
                      Pointer<Uint64>,
                    )
                  >('sr_tree_create')(
                    owner,
                    root,
                    parent,
                    pn,
                    prefix,
                    fn,
                    args['database'] == true ? 1 : 0,
                    bytes,
                    1024,
                    out,
                  ),
                );
              }),
            );
            return utf8.decode(bytes.asTypedList(out.value));
          } finally {
            calloc.free(bytes);
          }
        case 'treeBegin':
          path(
            args['path']! as String,
            (p, n) => permits((args['held'] as List? ?? []).cast<int>(), (
              ids,
              count,
            ) {
              check(
                lib.lookupFunction<
                  Int32 Function(
                    Uint64,
                    Uint64,
                    Pointer<Uint8>,
                    Uint64,
                    Uint32,
                    Pointer<Uint64>,
                    Uint64,
                    Pointer<Uint64>,
                  ),
                  int Function(
                    int,
                    int,
                    Pointer<Uint8>,
                    int,
                    int,
                    Pointer<Uint64>,
                    int,
                    Pointer<Uint64>,
                  )
                >('sr_tree_begin')(
                  owner,
                  root,
                  p,
                  n,
                  args['mode']! as int,
                  ids,
                  count,
                  out,
                ),
              );
            }),
          );
          return out.value;
        case 'treeEnd':
          check(
            lib.lookupFunction<
              Int32 Function(Uint64, Uint64, Uint64),
              int Function(int, int, int)
            >('sr_tree_end')(owner, root, args['permit']! as int),
          );
          return null;
        case 'treeCheck':
          path(
            args['path']! as String,
            (p, n) =>
                permits((args['held']! as List).cast<int>(), (ids, count) {
                  check(
                    lib.lookupFunction<
                      Int32 Function(
                        Uint64,
                        Uint64,
                        Pointer<Uint8>,
                        Uint64,
                        Pointer<Uint64>,
                        Uint64,
                        Uint32,
                      ),
                      int Function(
                        int,
                        int,
                        Pointer<Uint8>,
                        int,
                        Pointer<Uint64>,
                        int,
                        int,
                      )
                    >('sr_tree_check')(
                      owner,
                      root,
                      p,
                      n,
                      ids,
                      count,
                      args['private'] == true ? 1 : 0,
                    ),
                  );
                }),
          );
          return true;
        case 'treeRemove':
        case 'treeRemoveEmpty':
          path(args['path']! as String, (p, n) {
            check(
              lib.lookupFunction<
                Int32 Function(Uint64, Uint64, Pointer<Uint8>, Uint64, Uint64),
                int Function(int, int, Pointer<Uint8>, int, int)
              >(
                method == 'treeRemoveEmpty'
                    ? 'sr_tree_remove_empty'
                    : 'sr_tree_remove',
              )(owner, root, p, n, args['permit']! as int),
            );
          });
          return null;
        case 'activityBegin':
          path(args['path']! as String, (p, n) {
            check(
              lib.lookupFunction<
                Int32 Function(
                  Uint64,
                  Uint64,
                  Pointer<Uint8>,
                  Uint64,
                  Pointer<Uint64>,
                ),
                int Function(int, int, Pointer<Uint8>, int, Pointer<Uint64>)
              >('sr_private_activity_begin')(owner, root, p, n, out),
            );
          });
          return out.value;
        case 'activityEnd':
          check(
            lib.lookupFunction<
              Int32 Function(Uint64, Uint64),
              int Function(int, int)
            >('sr_private_activity_end')(owner, args['activity']! as int),
          );
          return null;
        default:
          throw UnsupportedError('native_tree_method:$method');
      }
    } finally {
      calloc.free(out);
    }
  }
}
