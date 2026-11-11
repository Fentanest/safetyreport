import 'dart:convert';
import 'dart:ffi';
import 'package:ffi/ffi.dart';
import 'darwin_file_io.dart';

final class _Claim extends Struct {
  @Uint64()
  external int claim;
  @Uint64()
  external int operation;
  @Uint64()
  external int revision;
  @Uint64()
  external int total;
  @Int64()
  external int released;
  @Int64()
  external int at;
  @Uint32()
  external int takeover;
  @Uint32()
  external int reserved;
}

final class _Closed extends Struct {
  @Int64()
  external int id;
  @Uint32()
  external int role;
  @Uint32()
  external int reserved;
}

final class _Lease extends Struct {
  @Uint64()
  external int id;
  @Uint64()
  external int owner;
  @Uint64()
  external int parent;
  @Uint64()
  external int rootDevice;
  @Uint64()
  external int rootInode;
  @Uint64()
  external int lockDevice;
  @Uint64()
  external int lockInode;
  @Int64()
  external int resource;
  @Uint32()
  external int kind;
  @Uint32()
  external int role;
  @Uint32()
  external int state;
  @Uint32()
  external int reserved;
  @Array(65)
  external Array<Uint8> host;
  @Array(1024)
  external Array<Uint8> path;
}

/// Worker-only bindings. Every decision that releases/adopts leases is made by
/// the C singleton under its mutex. Dart snapshots only describe that state.
final class DarwinCoordinatorNative {
  DarwinCoordinatorNative(this.lib, this.root);
  final DynamicLibrary lib;
  final int root;
  late final _kind = lib
      .lookupFunction<Uint32 Function(Int32), int Function(int)>(
        'sr_error_kind',
      );
  late final _health = lib.lookupFunction<Int32 Function(), int Function()>(
    'sr_storage_health',
  );
  void check(int error) {
    if (error == 0) error = _health();
    if (error != 0) {
      throw DarwinStorageException('coordinator', error, _kind(error));
    }
  }

  T path<T>(String value, T Function(Pointer<Uint8>, int) body) {
    final bytes = utf8.encode(value), pointer = value.toNativeUtf8();
    try {
      return body(pointer.cast(), bytes.length);
    } finally {
      calloc.free(pointer);
    }
  }

  int token(Object? value) => int.parse(value! as String);
  int owner(Object? value) => int.parse('0x${value! as String}');
  String ownerName(int owner) =>
      ((owner >> 32) & 0xffffffff).toRadixString(16).padLeft(8, '0') +
      (owner & 0xffffffff).toRadixString(16).padLeft(8, '0');
  String arrayString(Array<Uint8> a, int max) {
    final bytes = <int>[];
    for (var i = 0; i < max && a[i] != 0; i++) {
      bytes.add(a[i]);
    }
    return utf8.decode(bytes);
  }

  Map<String, Object?> snapshot() {
    final count = calloc<Uint64>(),
        detaching = calloc<Uint64>(),
        claims = calloc<Uint64>();
    final call = lib
        .lookupFunction<
          Int32 Function(
            Pointer<_Lease>,
            Uint64,
            Pointer<Uint64>,
            Pointer<Uint64>,
            Pointer<Uint64>,
          ),
          int Function(
            Pointer<_Lease>,
            int,
            Pointer<Uint64>,
            Pointer<Uint64>,
            Pointer<Uint64>,
          )
        >('sr_registry_snapshot');
    try {
      var capacity = 32;
      while (true) {
        final rows = calloc<_Lease>(capacity);
        try {
          final error = call(rows, capacity, count, detaching, claims);
          if (error == 55) {
            capacity = count.value + 32;
            continue;
          } // ENOBUFS, no truncated success
          check(error);
          return {
            'detaching': detaching.value,
            'claims': claims.value,
            'rows': [
              for (var i = 0; i < count.value; i++)
                {
                  'id': rows[i].id.toString(),
                  'owner': ownerName(rows[i].owner),
                  'parent': rows[i].parent.toString(),
                  'kind': rows[i].kind,
                  'role': rows[i].role,
                  'resource': rows[i].resource,
                  'state': rows[i].state,
                  'rootDevice': rows[i].rootDevice,
                  'rootInode': rows[i].rootInode,
                  'lockDevice': rows[i].lockDevice,
                  'lockInode': rows[i].lockInode,
                  'host': arrayString(rows[i].host, 65),
                  'path': arrayString(rows[i].path, 1024),
                },
            ],
          };
        } finally {
          calloc.free(rows);
        }
      }
    } finally {
      calloc.free(count);
      calloc.free(detaching);
      calloc.free(claims);
    }
  }

  Object? call(int ownerId, String method, Map<String, Object?> args) {
    final out = calloc<Uint64>();
    final family = args['lock'] as String?;
    final parent = args['token'] == null ? 0 : token(args['token']);
    try {
      switch (method) {
        case 'snapshot':
          return snapshot();
        case 'dbConnect':
        case 'dbDrain':
        case 'dbExchange':
        case 'dbWrite':
        case 'dbBorrow':
          final kind = switch (method) {
            'dbConnect' => 1,
            'dbDrain' => 2,
            'dbExchange' => 3,
            'dbWrite' => args['exclusive'] == true ? 5 : 4,
            _ => 7,
          };
          final role = args['role'] == 'activity'
              ? (args['scopeReservation'] != null ? 4 : 3)
              : 2;
          path(family ?? 'unused', (p, n) {
            if (args['hostId'] != null && (kind == 1 || kind == 7)) {
              path(args['hostId']! as String, (h, hn) {
                check(
                  lib.lookupFunction<
                    Int32 Function(
                      Uint64,
                      Uint64,
                      Pointer<Uint8>,
                      Uint64,
                      Uint32,
                      Uint64,
                      Uint32,
                      Pointer<Uint8>,
                      Uint64,
                      Int64,
                      Pointer<Uint64>,
                    ),
                    int Function(
                      int,
                      int,
                      Pointer<Uint8>,
                      int,
                      int,
                      int,
                      int,
                      Pointer<Uint8>,
                      int,
                      int,
                      Pointer<Uint64>,
                    )
                  >('sr_lease_acquire_tagged')(
                    ownerId,
                    root,
                    p,
                    n,
                    kind,
                    parent,
                    role,
                    h,
                    hn,
                    (args[role == 4
                            ? 'scopeReservation'
                            : role == 3
                            ? 'workerId'
                            : 'reservation']
                        as int),
                    out,
                  ),
                );
              });
            } else {
              check(
                lib.lookupFunction<
                  Int32 Function(
                    Uint64,
                    Uint64,
                    Pointer<Uint8>,
                    Uint64,
                    Uint32,
                    Uint64,
                    Pointer<Uint64>,
                  ),
                  int Function(
                    int,
                    int,
                    Pointer<Uint8>,
                    int,
                    int,
                    int,
                    Pointer<Uint64>,
                  )
                >('sr_lease_acquire')(ownerId, root, p, n, kind, parent, out),
              );
            }
          });
          return out.value.toString();
        case 'dbCheck':
        case 'dbRelease':
          check(
            lib.lookupFunction<
              Int32 Function(Uint64, Uint64),
              int Function(int, int)
            >(method == 'dbCheck' ? 'sr_lease_check' : 'sr_lease_release')(
              ownerId,
              parent,
            ),
          );
          return null;
        case 'dbTag':
          path(args['hostId'] as String? ?? '', (p, n) {
            check(
              lib.lookupFunction<
                Int32 Function(
                  Uint64,
                  Uint64,
                  Uint32,
                  Pointer<Uint8>,
                  Uint64,
                  Int64,
                ),
                int Function(int, int, int, Pointer<Uint8>, int, int)
              >('sr_lease_tag')(
                ownerId,
                parent,
                (args['role'] ?? 'handle') == 'handle' ? 1 : 5,
                p,
                n,
                args['sqliteId'] as int? ?? 0,
              ),
            );
          });
          return null;
        case 'dbReclaimClaim':
        case 'dbReclaimResult':
          final info = calloc<_Claim>();
          try {
            path(family!, (p, n) {
              if (method == 'dbReclaimClaim') {
                check(
                  lib.lookupFunction<
                    Int32 Function(
                      Uint64,
                      Uint64,
                      Pointer<Uint8>,
                      Uint64,
                      Pointer<_Claim>,
                    ),
                    int Function(int, int, Pointer<Uint8>, int, Pointer<_Claim>)
                  >('sr_claim_begin')(ownerId, root, p, n, info),
                );
              } else {
                check(
                  lib.lookupFunction<
                    Int32 Function(
                      Uint64,
                      Pointer<Uint8>,
                      Uint64,
                      Pointer<_Claim>,
                    ),
                    int Function(int, Pointer<Uint8>, int, Pointer<_Claim>)
                  >('sr_claim_result')(root, p, n, info),
                );
              }
            });
            if (method == 'dbReclaimResult' && info.ref.revision == 0) {
              return null;
            }
            return {
              'claimId': info.ref.claim.toString(),
              'operationId': info.ref.operation.toString(),
              'takeover': info.ref.takeover != 0,
              'revision': info.ref.revision,
              'releasedTotal': info.ref.total,
              'released': info.ref.released,
              'at': info.ref.at,
            };
          } finally {
            calloc.free(info);
          }
        case 'dbReclaimDone':
          check(
            lib.lookupFunction<
              Int32 Function(Uint64, Uint64, Int64),
              int Function(int, int, int)
            >('sr_claim_done')(
              ownerId,
              token(args['claimId']),
              args['released']! as int,
            ),
          );
          return null;
        case 'dbReclaimFinish':
          final receipts = <({int id, int role})>[
            for (final id in (args['closedIds'] as List? ?? []))
              (id: id as int, role: 1),
            for (final id in (args['closedWorkers'] as List? ?? []))
              (id: id as int, role: 3),
            for (final id in (args['closedReservations'] as List? ?? []))
              (id: id as int, role: 2),
          ];
          final closed = calloc<_Closed>(
            receipts.isEmpty ? 1 : receipts.length,
          );
          try {
            for (var i = 0; i < receipts.length; i++) {
              closed[i].id = receipts[i].id;
              closed[i].role = receipts[i].role;
            }
            path(
              family!,
              (p, n) => path(args['hostId']! as String, (h, hn) {
                check(
                  lib.lookupFunction<
                    Int32 Function(
                      Uint64,
                      Uint64,
                      Uint64,
                      Uint64,
                      Pointer<Uint8>,
                      Uint64,
                      Pointer<Uint8>,
                      Uint64,
                      Pointer<_Closed>,
                      Uint64,
                      Pointer<Uint64>,
                    ),
                    int Function(
                      int,
                      int,
                      int,
                      int,
                      Pointer<Uint8>,
                      int,
                      Pointer<Uint8>,
                      int,
                      Pointer<_Closed>,
                      int,
                      Pointer<Uint64>,
                    )
                  >('sr_reclaim_finish')(
                    ownerId,
                    token(args['claimId']),
                    owner(args['owner']),
                    root,
                    p,
                    n,
                    h,
                    hn,
                    closed,
                    receipts.length,
                    out,
                  ),
                );
              }),
            );
            return out.value;
          } finally {
            calloc.free(closed);
          }
        case 'dbExchangeAdopt':
          final exchange = calloc<Uint64>();
          try {
            path(family!, (p, n) {
              check(
                lib.lookupFunction<
                  Int32 Function(
                    Uint64,
                    Uint64,
                    Uint64,
                    Uint64,
                    Pointer<Uint8>,
                    Uint64,
                    Pointer<Uint64>,
                    Pointer<Uint64>,
                  ),
                  int Function(
                    int,
                    int,
                    int,
                    int,
                    Pointer<Uint8>,
                    int,
                    Pointer<Uint64>,
                    Pointer<Uint64>,
                  )
                >('sr_exchange_adopt')(
                  ownerId,
                  token(args['claimId']),
                  owner(args['owner']),
                  root,
                  p,
                  n,
                  out,
                  exchange,
                ),
              );
            });
            return {
              'drain': out.value.toString(),
              'exchange': exchange.value.toString(),
            };
          } finally {
            calloc.free(exchange);
          }
        default:
          throw UnsupportedError('darwin_coordinator_method:$method');
      }
    } finally {
      calloc.free(out);
    }
  }
}
