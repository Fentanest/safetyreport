import '../auth/fence_facts.dart';
import 'dart:async';
import 'dart:convert';
import 'admission.dart';
import 'applied_view.dart';
import 'send_coordinator.dart' show PublicationFence;
import 'common_status.dart';
import '../v3/wire.dart' show v3SourceKey;
export 'applied_view.dart';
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

class OwnershipLocalRules {
  const OwnershipLocalRules(this.excluded, this.owed);
  final Set<String> excluded;

  /// THE single exclusion test (drain, lane inputs/events, HTTP send). Callers
  /// never re-implement the key derivation.
  bool holds(Object? sourceReportId) =>
      excluded.isNotEmpty && excluded.contains(v3SourceKey('$sourceReportId'));

  /// True when any event of a request body is excluded.
  bool holdsAny(Object? events) =>
      excluded.isNotEmpty &&
      events is List &&
      events.any((e) => e is Map && holds(e['source_report_id']));

  /// source_report_key -> owed re-read (award_to_b without server-held raw).
  final Map<String, OwnershipOwedReupload> owed;
}

enum OwnershipControlSource { status, receipts, denial }

class OwnershipUploadHold implements Exception {
  const OwnershipUploadHold();
  @override
  String toString() => '공유가 보류됐어요. 상태를 다시 확인해 주세요.';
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
    OwnershipSql? sqlRead,
    required this.current,
    this.currentInTx,
    this.renewInTx,
    this.currentForSend,
    DateTime Function()? clock,
    this.snapshotRefresh = const Duration(minutes: 5),
  }) : clock = clock ?? DateTime.now,
       sqlRead = sqlRead ?? sql;

  /// How long an applied snapshot is trusted while the account stays allowed
  /// and its control revision does not move (OWN-P2-A). A changed control
  /// revision refreshes at once.
  final Duration snapshotRefresh;
  final DateTime Function() clock;
  final String owner, loginInstance, dbNamespace;
  final Future<auth.AuthSessionIdentity?> Function() readIdentity;
  final OwnershipSql sql;

  /// S5: SQL for reads that write nothing (a read-only fence transaction).
  /// Defaults to [sql].
  final OwnershipSql sqlRead;
  final Future<bool> Function() current;
  final Future<bool> Function(DatabaseExecutor)? currentInTx;

  /// S2′: the upload lease renewal the send readiness runs inside its write
  /// transaction. Null keeps [readiness] for sends (no separate lease).
  final Future<bool> Function(DatabaseExecutor)? renewInTx;

  /// The send window's [current]: it throws (stops every request) when the
  /// attempt no longer owns the upload lease. Null keeps [current].
  final Future<bool> Function()? currentForSend;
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
    DateTime Function()? clock,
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
      clock: clock,
      sql: <T>(action) => store.transaction<T>((tx) => action(tx)),
      currentInTx: (tx) => FenceFacts.window(tx, () async {
        if ((await authority.readAuthority(tx))?.stamp != stamp.stamp ||
            await store.meta('db_incarnation', tx) != incarnation ||
            await store.meta('local_dataset_id', tx) != local ||
            await store.meta('work_generation', tx) != generation) {
          return false;
        }
        final rows = await FenceFacts.contextRows(tx);
        return mapEquals(fixed, rows.isEmpty ? null : rows.single);
      }),
    );
  }

  Future<bool> _outside() async {
    if (!await current()) return false;
    return await _identityMatches() && await current();
  }

  Future<bool> _identityMatches() async {
    final identity = await readIdentity();
    return identity != null &&
        identity.usable &&
        identity.owner == owner &&
        identity.loginInstance == loginInstance;
  }

  Future<bool> _inside(DatabaseExecutor tx) async =>
      (await FenceFacts.metaRows(
        tx,
        'db_incarnation',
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
      await _outside() && await sqlRead((tx) => _inside(tx));
  Future<AccountUploadControl?> read() async {
    if (!await _outside()) return null;
    return sqlRead((tx) async => await _inside(tx) ? await _read(tx) : null);
  }

  /// Absence/unknown/server error is never an unlock. Only higher authenticated
  /// status allowed can clear a cached block; receipt/403 allowed is ignored.
  Future<bool> accept(Map response, OwnershipControlSource source) =>
      _published(() => _accept(response, source));

  /// Snapshot/control PUBLICATION and the final submit share one fence (D95
  /// §3.3): a view is never published between a sender's last check and its
  /// raw submit.
  Future<T> _published<T>(Future<T> Function() f) =>
      PublicationFence.forDb(dbNamespace).exclusive(f);

  Future<bool> _accept(Map response, OwnershipControlSource source) async {
    if (!response.containsKey('account_upload')) return false;
    if (response.containsKey('ownership_block_version') &&
        response['ownership_block_version'] != 1) {
      throw const FormatException('ownership_control_invalid');
    }
    final control = AccountUploadControl.parse(response['account_upload']);
    if (!control.blocked && source != OwnershipControlSource.status) {
      // An allowed control from a denial/receipt body is never a signing value
      // nor an unlock, but it IS an observed lower bound (720-P2-B): no
      // snapshot below it may restore Ready.
      await _recordFloor(control.revision);
      return false;
    }
    if (!await _outside()) return false;
    // Q4 read-first: a stored revision only moves forward, so a control at or
    // below it can never be applied. Decide in a read transaction and open a
    // write only for a control that can actually change the stored value; the
    // same check runs again inside the write (TOCTOU).
    final seen = await sqlRead<({bool inside, AccountUploadControl? before})>(
      (tx) async => (inside: await _inside(tx), before: await _read(tx)),
    );
    if (!seen.inside) return false;
    final seenBefore = seen.before;
    if (seenBefore != null && control.revision <= seenBefore.revision) {
      return false;
    }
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

  /// Single status entry for EVERY caller that holds an authenticated status
  /// body (uploader, background, gate, V3 client, both UI entrances).
  ///  * RELEASE (allowed over a cached block) needs a higher allowed revision
  ///    AND the COMPLETE own snapshot applied atomically with the control; no
  ///    snapshot / failure / incomplete / older => the block stays. A blocked
  ///    control seen on a later page wins (it carries the higher revision).
  ///  * An allowed account refreshes its exclusion/reupload snapshot when none
  ///    is applied, its control revision moved, or [snapshotRefresh] elapsed
  ///    (exclusions apply to every account, not only previously blocked ones).
  ///    A failed refresh there keeps the previous state (never unlocks).
  ///  * Everything else goes through [accept].
  Future<bool> acceptStatus(
    Map response,
    Future<OwnershipSnapshot?> Function() fetchSnapshot, {
    bool refreshWhileAllowed = true,
  }) async {
    if (!response.containsKey('account_upload')) return false;
    final control = AccountUploadControl.parse(response['account_upload']);
    final before = await read();
    final releasing = !control.blocked && before?.blocked == true;
    if (releasing && control.revision <= before!.revision) return false;
    final due =
        !control.blocked &&
        (releasing || (refreshWhileAllowed && await _snapshotDue(control)));
    if (!due) return accept(response, OwnershipControlSource.status);
    OwnershipSnapshot? snapshot;
    final epoch = await refreshEpoch(); // the fetch STARTS here (EM-P2-B)
    try {
      snapshot = await fetchSnapshot();
    } catch (_) {
      snapshot = null; // unknown is never an unlock
    }
    if (snapshot != null) {
      final live = AccountUploadControl.parse(snapshot.accountUpload);
      if (live.revision >= control.revision &&
          await acceptSnapshot(snapshot, fetchEpoch: epoch)) {
        return true;
      }
    }
    if (releasing) return false;
    return accept(response, OwnershipControlSource.status);
  }

  /// Cold entrances (a Worker/wake-started campaign unit has no foreground
  /// status before it): fetch + apply the own snapshot when none is applied or
  /// it is stale. Same guarded path as every other entrance ([acceptSnapshot]);
  /// failure keeps the previous state.
  Future<void> refreshSnapshotIfDue(
    Future<OwnershipSnapshot?> Function() fetchSnapshot,
  ) async {
    final current = await read();
    final probe = current ?? AccountUploadControl.parse(allowedZero);
    if (!await _snapshotDue(probe)) return;
    OwnershipSnapshot? snapshot;
    final epoch = await refreshEpoch(); // the fetch STARTS here (EM-P2-B)
    try {
      snapshot = await fetchSnapshot();
    } catch (_) {
      return;
    }
    if (snapshot != null) await acceptSnapshot(snapshot, fetchEpoch: epoch);
  }

  static const allowedZero = {
    'state': 'allowed',
    'reason': null,
    'inquiry_id': null,
    'revision': '0',
    'blocked_at': null,
  };

  String get _refreshKey => '$key:needs_refresh';

  /// How long one applied view may be used for NEW mutations without a newer
  /// complete snapshot (D95 `validityDeadline`).
  static const viewValidity = Duration(hours: 1);

  /// D95 §2: the readiness of NEW mutations, read in one short guarded tx.
  /// [OwnershipReady] exists only for a COMPLETE applied snapshot whose control
  /// is not older than the last authenticated control, with no refresh pending.
  Future<OwnershipReadiness> readiness() async {
    if (!await _outside()) return const OwnershipUnknown('identity');
    return sqlRead<OwnershipReadiness>(_readinessIn);
  }

  /// The LAST check before bytes leave ([OwnershipEgress.submit], S2′): the
  /// order of [readiness] — current, identity — and then ONE native-permitted
  /// write that renews the upload lease and reads the readiness. 0 rows is
  /// the same `OwnershipUnknown('identity')` the second current() gave.
  Future<OwnershipReadiness> sendReadiness() async {
    final renew = renewInTx;
    if (renew == null) return readiness();
    final check = currentForSend ?? current;
    if (!await check() || !await _identityMatches()) {
      return const OwnershipUnknown('identity');
    }
    return sql<OwnershipReadiness>((tx) async {
      if (!await renew(tx)) return const OwnershipUnknown('identity');
      return _readinessIn(tx);
    });
  }

  Future<OwnershipReadiness> _readinessIn(DatabaseExecutor tx) async {
    if (!await _inside(tx)) return const OwnershipUnknown('scope');
    final control = await _read(tx);
    if (control?.blocked == true) return const OwnershipBlockedReadiness();
    if ((await tx.query(
      'meta',
      columns: ['value'],
      where: 'key=?',
      whereArgs: [_refreshKey],
    )).isNotEmpty) {
      return const OwnershipRefreshRequired('refresh_required');
    }
    final meta = await tx.query(
      'meta',
      columns: ['value'],
      where: 'key=?',
      whereArgs: [_metaKey],
    );
    final snap = await _snapshotIn(tx);
    if (meta.isEmpty || snap == null) {
      return const OwnershipUnknown('no_snapshot');
    }
    try {
      final m = jsonDecode(meta.single['value'] as String) as Map;
      final seen = BigInt.parse(m['control'] as String);
      final at = m['at_ms'] as int;
      final deadline = DateTime.fromMillisecondsSinceEpoch(
        at,
        isUtc: true,
      ).add(viewValidity);
      if (!clock().toUtc().isBefore(deadline)) {
        return const OwnershipRefreshRequired('expired');
      }
      if (await _floorIn(tx) > seen) {
        return const OwnershipRefreshRequired('control_floor');
      }
      if (control != null && control.revision > seen) {
        return const OwnershipRefreshRequired('control_moved');
      }
      final owed = <String, OwnershipOwedReupload>{};
      for (final r in snap.reuploads) {
        final v = BigInt.parse(r.contentRevision);
        final k = r.ref.sourceReportKey;
        if (owed[k] == null || owed[k]!.floor < v) {
          owed[k] = OwnershipOwedReupload(v, '${r.id}:${r.revision}');
        }
      }
      return OwnershipReady(
        AppliedView.issue(
          owner: owner,
          dbIncarnation: dbNamespace,
          loginInstance: loginInstance,
          accountControlRevision: '$seen',
          snapshotRevision: snap.revision,
          excluded: snap.excludedKeys,
          owed: owed,
          validityDeadline: DateTime.fromMillisecondsSinceEpoch(
            at,
            isUtc: true,
          ).add(viewValidity),
        ),
      );
    } catch (_) {
      return const OwnershipUnknown('corrupt');
    }
  }

  /// The applied view a NEW mutation may be prepared from, or null = hold.
  Future<AppliedView?> appliedView() async {
    final r = await readiness();
    return r is OwnershipReady ? r.view : null;
  }

  /// D90 `account_control_revision` for a NEW signed mutation (null = hold):
  /// only the applied complete snapshot's control; see [readiness].
  Future<String?> signingRevision() async =>
      (await appliedView())?.accountControlRevision;

  static OwnershipReceivedPin? _parsePin(String raw) {
    try {
      final m = jsonDecode(raw) as Map;
      if (m['retired'] == true) return const OwnershipReceivedPin.retired();
      if (m['unprepared'] == true) {
        return const OwnershipReceivedPin.unprepared();
      }
      if (m['legacy'] == true) return const OwnershipReceivedPin.legacy();
      return OwnershipReceivedPin(m['acr'] as String);
    } catch (_) {
      return null;
    }
  }

  String _receivedKey(String requestId) => '$key:received:$requestId';

  /// D90 challenge `received` body pin: a durable request ID keeps the exact
  /// body (the ACR it was first built with) so every unknown-outcome retry
  /// replays identical bytes. Returns null when nothing is pinned; a pin with
  /// [OwnershipReceivedPin.legacy] is the pre-D90 three-field shape.
  Future<OwnershipReceivedPin?> receivedPin(String requestId) async {
    if (!await _outside()) return null;
    return sqlRead<OwnershipReceivedPin?>((tx) async {
      if (!await _inside(tx)) return null;
      final rows = await tx.query(
        'meta',
        columns: ['value'],
        where: 'key=?',
        whereArgs: [_receivedKey(requestId)],
      );
      if (rows.isEmpty) return null;
      return _parsePin(rows.single['value'] as String);
    });
  }

  /// Pins [pin] for [requestId] unless one exists; returns the effective pin
  /// (null when the owner/DB/login guard rejects). Insert-only: a stored pin is
  /// never overwritten, so a body is never re-derived for the same ID.
  Future<OwnershipReceivedPin?> pinReceived(
    String requestId,
    OwnershipReceivedPin pin,
  ) async {
    if (!await _outside()) return null;
    return sql<OwnershipReceivedPin?>((tx) async {
      if (!await _inside(tx)) return null;
      final rows = await tx.query(
        'meta',
        columns: ['value'],
        where: 'key=?',
        whereArgs: [_receivedKey(requestId)],
      );
      if (rows.isNotEmpty) {
        final stored = _parsePin(rows.single['value'] as String);
        // Insert-only — except that an UNPREPARED marker (nothing built, nothing
        // sent) is replaced by the body pin made from a Ready view.
        if (stored != null && !stored.unprepared) return stored;
      }
      await tx.insert('meta', {
        'key': _receivedKey(requestId),
        'value': jsonEncode(
          pin.unprepared
              ? {'unprepared': true}
              : pin.legacyShape
              ? {'legacy': true}
              : {'acr': pin.acr},
        ),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      return pin;
    });
  }

  /// The server refused this request before any write
  /// (`ownership_refresh_required`): the ID is retired for good — never sent
  /// again, never re-bodied; the caller continues with a NEW ID.
  Future<void> retireReceivedPin(String requestId) async {
    if (!await _outside()) return;
    await sql<void>((tx) async {
      if (!await _inside(tx)) return;
      await tx.insert('meta', {
        'key': _receivedKey(requestId),
        'value': jsonEncode({'retired': true}),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    });
  }

  /// A body pin made in the current call whose request was refused BEFORE the
  /// raw submission (nothing sent): back to the UNPREPARED marker.
  Future<void> unprepareReceivedPin(String requestId) async {
    if (!await _outside()) return;
    await sql<void>((tx) async {
      if (!await _inside(tx)) return;
      final rows = await tx.query(
        'meta',
        columns: ['value'],
        where: 'key=?',
        whereArgs: [_receivedKey(requestId)],
      );
      final stored = rows.isEmpty
          ? null
          : _parsePin(rows.single['value'] as String);
      if (stored == null || stored.retired || stored.legacyShape) return;
      await tx.insert('meta', {
        'key': _receivedKey(requestId),
        'value': jsonEncode({'unprepared': true}),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    });
  }

  /// The server acknowledged this request: its pin has done its job.
  Future<void> dropReceivedPin(String requestId) async {
    if (!await _outside()) return;
    await sql<void>((tx) async {
      if (!await _inside(tx)) return;
      await tx.delete(
        'meta',
        where: 'key=?',
        whereArgs: [_receivedKey(requestId)],
      );
    });
  }

  /// A server `ownership_refresh_required` says our revision/lists are stale:
  /// the next run re-reads the complete snapshot before building anything.
  Future<void> markRefreshNeeded() => _published(_markRefreshNeeded);

  Future<void> _markRefreshNeeded() async {
    if (!await _outside()) return;
    await sql<void>((tx) async {
      if (!await _inside(tx)) return;
      final next = await _epochIn(tx) + 1;
      await tx.insert('meta', {
        'key': _epochKey,
        'value': '$next',
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      await tx.insert('meta', {
        'key': _refreshKey,
        'value': '$next',
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    });
  }

  String get _epochKey => '$key:refresh_epoch';
  String get _floorKey => '$key:observed_floor';

  Future<BigInt> _floorIn(DatabaseExecutor tx) async {
    final rows = await tx.query(
      'meta',
      columns: ['value'],
      where: 'key=?',
      whereArgs: [_floorKey],
    );
    return rows.isEmpty
        ? BigInt.zero
        : BigInt.tryParse(rows.single['value'] as String) ?? BigInt.zero;
  }

  /// Highest control revision ever OBSERVED (any source). It only gates
  /// readiness; it is never used as a revision to sign.
  Future<void> _recordFloor(BigInt revision) async {
    if (!await _outside()) return;
    // Q4 read-first: receipts/submit allowed bodies always land here and only
    // an OBSERVED floor below them writes. Most responses repeat the stored
    // floor, so read it first and skip the write transaction entirely.
    final seen = await sqlRead<({bool inside, BigInt floor})>(
      (tx) async => (inside: await _inside(tx), floor: await _floorIn(tx)),
    );
    if (!seen.inside || revision <= seen.floor) return;
    await sql<void>((tx) async {
      if (!await _inside(tx)) return;
      if (revision > await _floorIn(tx)) {
        await tx.insert('meta', {
          'key': _floorKey,
          'value': '$revision',
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
    });
  }

  Future<int> _epochIn(DatabaseExecutor tx) async {
    final rows = await tx.query(
      'meta',
      columns: ['value'],
      where: 'key=?',
      whereArgs: [_epochKey],
    );
    return rows.isEmpty ? 0 : int.tryParse(rows.single['value'] as String) ?? 0;
  }

  /// Local invalidation counter (EM-P2-B). A snapshot fetch records the value
  /// when it STARTS; only a fetch that started at or after the latest
  /// `ownership_refresh_required` may lift the hold. An older, slower response
  /// is still applied as data but never restores Ready.
  Future<int> refreshEpoch() async {
    if (!await _outside()) return 0;
    return sqlRead<int>(
      (tx) async => await _inside(tx) ? await _epochIn(tx) : 0,
    );
  }

  String get _metaKey => '$key:snapshot_meta';

  Future<bool> _snapshotDue(
    AccountUploadControl control, {
    bool ignoreRevision = false,
  }) async {
    if (!await _outside()) return false;
    return sqlRead<bool>((tx) async {
      if (!await _inside(tx)) return false;
      if (await _snapshotIn(tx) == null) return true;
      if ((await tx.query(
        'meta',
        columns: ['value'],
        where: 'key=?',
        whereArgs: [_refreshKey],
      )).isNotEmpty) {
        return true;
      }
      final rows = await tx.query(
        'meta',
        columns: ['value'],
        where: 'key=?',
        whereArgs: [_metaKey],
      );
      if (rows.isEmpty) return true;
      try {
        final m = jsonDecode(rows.single['value'] as String) as Map;
        final at = m['at_ms'] as int;
        final seen = BigInt.parse(m['control'] as String);
        // An observed higher control (any source) makes the refresh due NOW —
        // the same condition that holds readiness (455-P2-A).
        if (await _floorIn(tx) > seen) return true;
        return (!ignoreRevision && control.revision > seen) ||
            clock().millisecondsSinceEpoch - at >=
                snapshotRefresh.inMilliseconds;
      } catch (_) {
        return true;
      }
    });
  }

  String get _snapKey => '$key:snapshot';

  /// Guarded atomic apply of a COMPLETE status snapshot (D88 §5): control and
  /// the exclusion/reupload lists commit in ONE transaction under the same
  /// owner/DB/login checks as [accept]. A blocked control is stored as-is; an
  /// allowed control releases only through here, so lists are never missing at
  /// release. Older snapshot or control revisions are ignored (no regression).
  /// ACK/receipt/queue bytes are not touched.
  Future<bool> acceptSnapshot(OwnershipSnapshot snapshot, {int? fetchEpoch}) =>
      _published(() => _acceptSnapshot(snapshot, fetchEpoch));

  Future<bool> _acceptSnapshot(
    OwnershipSnapshot snapshot,
    int? fetchEpoch,
  ) async {
    final control = AccountUploadControl.parse(snapshot.accountUpload);
    if (!await _outside()) return false;
    final applied = await sql<bool>((tx) async {
      if (!await _inside(tx)) return false;
      final before = await _read(tx);
      if (before != null &&
          (control.revision < before.revision ||
              (before.blocked &&
                  !control.blocked &&
                  control.revision == before.revision))) {
        return false;
      }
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
      // Only a fetch begun AFTER the latest invalidation lifts the hold.
      // ... and only a snapshot not below the highest observed control (720-P2-B).
      if ((fetchEpoch == null || fetchEpoch >= await _epochIn(tx)) &&
          control.revision >= await _floorIn(tx)) {
        await tx.delete('meta', where: 'key=?', whereArgs: [_refreshKey]);
      }
      await tx.insert('meta', {
        'key': _metaKey,
        'value': jsonEncode({
          'at_ms': clock().millisecondsSinceEpoch,
          'control': '${control.revision}',
        }),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      return true;
    });
    if (applied && await _outside()) notifyChanged();
    return applied;
  }

  /// Applied snapshot for THIS owner/DB only; null if none or corrupt.
  Future<OwnershipSnapshot?> readSnapshot() async {
    if (!await _outside()) return null;
    return sqlRead((tx) async {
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

  /// What the sender must apply locally from the applied snapshot: source keys
  /// never to send and the minimum source revision of owed re-reads. Null when
  /// no snapshot is applied for this owner/DB (nothing to filter).
  Future<OwnershipLocalRules?> localRules() async {
    final snap = await readSnapshot();
    if (snap == null) return null;
    final owed = <String, OwnershipOwedReupload>{};
    for (final r in snap.reuploads) {
      final v = BigInt.parse(r.contentRevision);
      final key = r.ref.sourceReportKey;
      if (owed[key] == null || owed[key]!.floor < v) {
        owed[key] = OwnershipOwedReupload(v, '${r.id}:${r.revision}');
      }
    }
    return OwnershipLocalRules(snap.excludedKeys, owed);
  }

  String get _doneKey => '$key:reupload_done';

  /// Owed re-reads not yet queued at their current requirement revision.
  /// Also forgets bookkeeping for requirements the server no longer lists
  /// (re-accepted), so a later NEW requirement is queued again.
  Future<List<OwnershipReupload>> pendingReuploads() async {
    if (!await _outside()) return const [];
    // Q4 read-first: only forgetting bookkeeping for requirements the server
    // no longer lists is a write; when nothing is pruned the pending list is a
    // pure read. The write path re-reads and re-checks inside its transaction.
    final seen = await sqlRead(_pendingIn);
    if (!seen.inside || seen.snap == null) return const [];
    if (seen.pruned.length == seen.done.length) return seen.pending;
    return sql((tx) async {
      final current = await _pendingIn(tx);
      if (!current.inside || current.snap == null) {
        return const <OwnershipReupload>[];
      }
      if (current.pruned.length != current.done.length) {
        await _writeDone(tx, current.pruned);
      }
      return current.pending;
    });
  }

  Future<
    ({
      bool inside,
      OwnershipSnapshot? snap,
      Map<String, String> done,
      Map<String, String> pruned,
      List<OwnershipReupload> pending,
    })
  >
  _pendingIn(DatabaseExecutor tx) async {
    if (!await _inside(tx)) {
      return (
        inside: false,
        snap: null,
        done: const <String, String>{},
        pruned: const <String, String>{},
        pending: const <OwnershipReupload>[],
      );
    }
    final snap = await _snapshotIn(tx);
    if (snap == null) {
      return (
        inside: true,
        snap: null,
        done: const <String, String>{},
        pruned: const <String, String>{},
        pending: const <OwnershipReupload>[],
      );
    }
    final done = await _doneIn(tx);
    final listed = {for (final r in snap.reuploads) r.id};
    final pruned = {
      for (final e in done.entries)
        if (listed.contains(e.key)) e.key: e.value,
    };
    return (
      inside: true,
      snap: snap,
      done: done,
      pruned: pruned,
      pending: [
        for (final r in snap.reuploads)
          if (pruned[r.id] != r.revision) r,
      ],
    );
  }

  /// Record that [r] was queued at its revision, in the caller's transaction
  /// (same one that inserts the queue row), so a retry never queues twice.
  Future<void> markReuploadQueued(
    DatabaseExecutor tx,
    OwnershipReupload r,
  ) async {
    final done = await _doneIn(tx);
    done[r.id] = r.revision;
    await _writeDone(tx, done);
  }

  Future<OwnershipSnapshot?> _snapshotIn(DatabaseExecutor tx) async {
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
  }

  Future<Map<String, String>> _doneIn(DatabaseExecutor tx) async {
    final rows = await tx.query(
      'meta',
      columns: ['value'],
      where: 'key=?',
      whereArgs: [_doneKey],
    );
    if (rows.isEmpty) return {};
    return (jsonDecode(rows.single['value'] as String) as Map)
        .cast<String, String>();
  }

  Future<void> _writeDone(DatabaseExecutor tx, Map<String, String> done) =>
      tx.insert('meta', {
        'key': _doneKey,
        'value': jsonEncode(done),
      }, conflictAlgorithm: ConflictAlgorithm.replace);

  /// Automatic blocked probes are bounded across foreground/Worker restarts.
  /// Allowed accounts still query authenticated status before every batch.
  Future<bool> beginStatusProbe({DateTime? now}) async {
    if (!await _outside()) {
      throw const auth.AuthStale('ownership_scope_changed');
    }
    final at = (now ?? DateTime.now()).millisecondsSinceEpoch;
    // Q4 read-first: an allowed account (or one outside this DB scope) writes
    // nothing here; only a blocked probe that is due updates the timestamp.
    final seen = await sqlRead<({bool inside, bool blocked, int? last})>(
      (tx) async {
        if (!await _inside(tx)) {
          return (inside: false, blocked: false, last: null);
        }
        if ((await _read(tx))?.blocked != true) {
          return (inside: true, blocked: false, last: null);
        }
        final rows = await tx.query(
          'meta',
          columns: ['value'],
          where: 'key=?',
          whereArgs: ['$key:probe'],
        );
        return (
          inside: true,
          blocked: true,
          last: rows.isEmpty
              ? null
              : int.tryParse(rows.single['value'] as String),
        );
      },
    );
    if (!seen.inside) return false;
    if (!seen.blocked) return true;
    final seenLast = seen.last;
    if (seenLast != null && at - seenLast < 60000) return false;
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

/// Exact body shape of one durable `received` request ID (D90).
class OwnershipReceivedPin {
  const OwnershipReceivedPin(String this.acr)
    : legacyShape = false,
      retired = false,
      unprepared = false;
  const OwnershipReceivedPin.legacy()
    : acr = null,
      legacyShape = true,
      retired = false,
      unprepared = false;
  const OwnershipReceivedPin.retired()
    : acr = null,
      legacyShape = false,
      retired = true,
      unprepared = false;

  /// A NEW local request ID whose body was never built nor sent (455-P2-B):
  /// durable proof that it is safe to prepare it from any Ready view later.
  const OwnershipReceivedPin.unprepared()
    : acr = null,
      legacyShape = false,
      retired = false,
      unprepared = true;
  final String? acr;
  final bool legacyShape, retired, unprepared;
}
