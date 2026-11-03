import 'dart:async';
import 'dart:convert';
import 'admission.dart';
import 'common_status.dart';
export 'admission.dart'
    show
        AccountUploadControl,
        OwnershipAdmissionReason,
        OwnershipAdmissionDecision,
        ownershipUploadAdmission;

import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';

import '../community_store.dart';
import '../auth/authorized_sql.dart' as auth;
import '../auth/auth_commit_fence.dart'
    show AuthExecutionContext, AuthCommitFence, AuthPhase;
import '../auth/product_auth_fence.dart' show ProductAuthSessionReader;

enum OwnershipControlSource { status, receipts, denial }

class OwnershipUploadHold implements Exception {
  const OwnershipUploadHold();
  @override
  String toString() => '공유 업로드가 보류되었습니다. 상태를 다시 확인해 주세요.';
}

typedef OwnershipSql =
    Future<T> Function<T>(Future<T> Function(DatabaseExecutor) action);

/// One request's immutable principal/login/database binding. SQL uses the
/// ORIGINAL entered unit writer; no new driver, ticket, engine or End is minted.
class OwnershipUploadGate {
  OwnershipUploadGate({
    required this.owner,
    required this.loginInstance,
    required this.dbNamespace,
    required this.readIdentity,
    required this.sql,
    required this.current,
    this.currentInTx,
  });
  final String owner, loginInstance, dbNamespace;
  final Future<auth.AuthSessionIdentity?> Function() readIdentity;
  final OwnershipSql sql;
  final Future<bool> Function() current;
  final Future<bool> Function(DatabaseExecutor)? currentInTx;
  static final changed = ValueNotifier<int>(0);
  static void notifyChanged() => Zone.root.run(() => changed.value++);
  String get key => ownershipUploadKey(dbNamespace, owner);

  static OwnershipUploadGate? forCurrentUnit() {
    final unit = auth.UnitAuthSession.current;
    if (unit == null) return null;
    return OwnershipUploadGate(
      owner: unit.ticket.ownerId,
      loginInstance: unit.ticket.loginInstance,
      dbNamespace: unit.ticket.dbUuid,
      // The original unit already captured its external identity. SQL below
      // checks that SAME ticket/issuer; this DTO creates no new authority.
      readIdentity: () async => auth.AuthSessionIdentity(
        owner: unit.ticket.ownerId,
        loginInstance: unit.ticket.loginInstance,
      ),
      current: () async => identical(auth.UnitAuthSession.current, unit),
      sql: <T>(action) async {
        // A read/CAS miss is DATA, not the common writer's false-action
        // rollback signal. Explicit auth/domain denials still propagate.
        final boxed = await unit.write<({T value})>(
          (tx, wc) async => (value: await action(tx)),
        );
        return boxed.value;
      },
    );
  }

  static Future<OwnershipUploadGate?> forStore(
    CommunityStore store, {
    Future<auth.AuthSessionIdentity?> Function()? readIdentity,
    Future<bool> Function()? current,
  }) async {
    final unit = auth.UnitAuthSession.current;
    if (unit != null) {
      await unit.write<void>((tx, wc) async {
        if (!identical(tx.database, store.db)) {
          auth.AuthSqlInvocation.deny(
            const auth.AuthStale('ownership_foreign_database'),
          );
        }
      });
      return forCurrentUnit();
    }
    if (AuthExecutionContext.current != null) {
      throw const auth.AuthUnavailable('ownership_writer_unavailable');
    }
    final reader = readIdentity ?? ProductAuthSessionReader().readIdentity;
    auth.AuthSessionIdentity? identity;
    try {
      identity = await reader();
    } catch (_) {
      return null; // Uninitialised foreground auth is not upload authority.
    }
    final incarnation = await store.meta('db_incarnation');
    if (identity == null ||
        !identity.usable ||
        incarnation == null ||
        incarnation.isEmpty) {
      return null;
    }
    final authority = AuthCommitFence(store: store, dbUuid: incarnation);
    dynamic stamp;
    try {
      stamp = await authority.readAuthority();
    } catch (_) {
      return null;
    } // Bootstrap unknown never clears stored control.

    if (stamp == null ||
        stamp.phase != AuthPhase.stable ||
        stamp.dbUuid != incarnation ||
        stamp.ownerId != identity.owner ||
        stamp.loginInstance != identity.loginInstance) {
      return null;
    }
    final local = await store.localDatasetId();
    final generation = await store.meta('work_generation');
    final context = await store.db.query('context', where: 'id=1');
    final fixed = context.isEmpty ? null : context.single;
    return OwnershipUploadGate(
      owner: identity.owner,
      loginInstance: identity.loginInstance,
      dbNamespace: incarnation,
      readIdentity: reader,
      current: current ?? () async => true,
      sql: <T>(action) => store.transaction<T>((tx) => action(tx)),
      currentInTx: (tx) async {
        if ((await authority.readAuthority(tx))?.stamp != stamp.stamp ||
            await store.meta('db_incarnation', tx) != incarnation ||
            await store.meta('local_dataset_id', tx) != local ||
            await store.meta('work_generation', tx) != generation) {
          return false;
        }
        final rows = await tx.query('context', where: 'id=1');
        return mapEquals(fixed, rows.isEmpty ? null : rows.single);
      },
    );
  }

  Future<bool> _outside() async {
    if (!await current()) return false;
    final identity = await readIdentity();
    return identity != null &&
        identity.usable &&
        identity.owner == owner &&
        identity.loginInstance == loginInstance &&
        await current();
  }

  Future<bool> _inside(DatabaseExecutor tx) async =>
      (await tx.query(
        'meta',
        columns: ['value'],
        where: 'key=?',
        whereArgs: ['db_incarnation'],
      )).any((r) => r['value'] == dbNamespace) &&
      (currentInTx == null || await currentInTx!(tx));
  Future<AccountUploadControl?> _read(DatabaseExecutor tx) async {
    final rows = await tx.query(
      'meta',
      columns: ['value'],
      where: 'key=?',
      whereArgs: [key],
    );
    if (rows.isEmpty) return null;
    return AccountUploadControl.parse(
      jsonDecode(rows.single['value'] as String),
    );
  }

  Future<bool> isCurrent() async =>
      await _outside() && await sql((tx) => _inside(tx));
  Future<AccountUploadControl?> read() async {
    if (!await _outside()) return null;
    return sql((tx) async => await _inside(tx) ? await _read(tx) : null);
  }

  /// Absence/unknown/server error is never an unlock. Only higher authenticated
  /// status allowed can clear a cached block; receipt/403 allowed is ignored.
  Future<bool> accept(Map response, OwnershipControlSource source) async {
    if (!response.containsKey('account_upload')) return false;
    if (response.containsKey('ownership_block_version') &&
        response['ownership_block_version'] != 1) {
      throw const FormatException('ownership_control_invalid');
    }
    final control = AccountUploadControl.parse(response['account_upload']);
    if (!control.blocked && source != OwnershipControlSource.status) {
      return false;
    }
    if (!await _outside()) return false;
    final applied = await sql<bool>((tx) async {
      if (!await _inside(tx)) return false;
      final before = await _read(tx);
      if (before != null && control.revision <= before.revision) return false;
      await tx.insert('meta', {
        'key': key,
        'value': jsonEncode(control.toJson()),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      return true;
    });
    if (applied && await _outside()) notifyChanged();
    return applied;
  }

  String get _snapKey => '$key:snapshot';

  /// Guarded atomic apply of a COMPLETE status snapshot (D88 §5): control and
  /// the exclusion/reupload lists commit in ONE transaction under the same
  /// owner/DB/login checks as [accept]. A blocked control is stored as-is; an
  /// allowed control releases only through here, so lists are never missing at
  /// release. Older snapshot or control revisions are ignored (no regression).
  /// ACK/receipt/queue bytes are not touched.
  Future<bool> acceptSnapshot(OwnershipSnapshot snapshot) async {
    final control = AccountUploadControl.parse(snapshot.accountUpload);
    if (!await _outside()) return false;
    final applied = await sql<bool>((tx) async {
      if (!await _inside(tx)) return false;
      final before = await _read(tx);
      if (before != null && control.revision < before.revision) return false;
      final old = await tx.query(
        'meta',
        columns: ['value'],
        where: 'key=?',
        whereArgs: [_snapKey],
      );
      if (old.isNotEmpty) {
        final prev = BigInt.tryParse(
          (jsonDecode(old.single['value'] as String) as Map)['revision']
                  as String? ??
              '',
        );
        if (prev != null && prev > BigInt.parse(snapshot.revision)) {
          return false;
        }
      }
      await tx.insert('meta', {
        'key': key,
        'value': jsonEncode(control.toJson()),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      await tx.insert('meta', {
        'key': _snapKey,
        'value': snapshot.compact,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      return true;
    });
    if (applied && await _outside()) notifyChanged();
    return applied;
  }

  /// Applied snapshot for THIS owner/DB only; null if none or corrupt.
  Future<OwnershipSnapshot?> readSnapshot() async {
    if (!await _outside()) return null;
    return sql((tx) async {
      if (!await _inside(tx)) return null;
      final rows = await tx.query(
        'meta',
        columns: ['value'],
        where: 'key=?',
        whereArgs: [_snapKey],
      );
      if (rows.isEmpty) return null;
      try {
        return OwnershipSnapshot.fromStored(
          jsonDecode(rows.single['value'] as String),
          null,
        );
      } on FormatException {
        return null;
      }
    });
  }

  /// Exact source keys the sender must not (re)send. Unknown => empty set is
  /// NOT a safety statement; callers also keep the server's per-event refusal.
  Future<Set<String>> excludedSourceKeys() async =>
      (await readSnapshot())?.excludedKeys ?? const {};

  /// Automatic blocked probes are bounded across foreground/Worker restarts.
  /// Allowed accounts still query authenticated status before every batch.
  Future<bool> beginStatusProbe({DateTime? now}) async {
    if (!await _outside()) {
      throw const auth.AuthStale('ownership_scope_changed');
    }
    final at = (now ?? DateTime.now()).millisecondsSinceEpoch;
    return sql<bool>((tx) async {
      if (!await _inside(tx)) return false;
      if ((await _read(tx))?.blocked != true) return true;
      final rows = await tx.query(
        'meta',
        columns: ['value'],
        where: 'key=?',
        whereArgs: ['$key:probe'],
      );
      final last = rows.isEmpty
          ? null
          : int.tryParse(rows.single['value'] as String);
      if (last != null && at - last < 60000) return false;
      await tx.insert('meta', {
        'key': '$key:probe',
        'value': '$at',
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      return true;
    });
  }

  Future<void> requireAllowed() async {
    if (!await _outside()) {
      throw const auth.AuthStale('ownership_scope_changed');
    }
    if ((await read())?.blocked == true) throw const OwnershipUploadHold();
  }
}
