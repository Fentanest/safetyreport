/// D95 §2: what "ownership is ready" means for a NEW mutation.
///
/// [Ready] carries an immutable [AppliedView] issued only by the gate after a
/// COMPLETE own snapshot (control + both lists + meta) committed in one guarded
/// transaction. Nothing else (a status number, a 403 number, a default '0', a
/// caller's `isReady: true`) can create one: the constructor is library
/// private and only [AppliedView.issue] — used by the gate's publisher — builds
/// it.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../v3/wire.dart' show v3SourceKey;

/// One owed re-read: a FRESH event (new event_id) with source_revision >=
/// [floor] (server contract 91207879). [token] names requirement id+revision
/// so the fresh event is made once per requirement revision.
class OwnershipOwedReupload {
  const OwnershipOwedReupload(this.floor, this.token);
  final BigInt floor;
  final String token;
}

/// The value a preparer gets for ONE issued [AppliedView]: the revision to sign
/// and the pin (`publicationStamp`) that must travel with the very packet that
/// is built from it (EM-P2-F). It is not a server value.
class AppliedPin {
  const AppliedPin(this.acr, this.stamp);
  final String acr, stamp;
}

/// Immutable, owner/DB bound view of ONE published complete snapshot.
class AppliedView {
  AppliedView._({
    required this.owner,
    required this.dbIncarnation,
    required this.loginInstance,
    required this.accountControlRevision,
    required this.snapshotRevision,
    required this.listsDigest,
    required this.publicationStamp,
    required this.validityDeadline,
    required Set<String> excluded,
    required Map<String, OwnershipOwedReupload> owed,
  }) : excluded = Set.unmodifiable(excluded),
       owed = Map.unmodifiable(owed);

  /// Only the gate's publisher calls this (after the guarded SQL commit).
  /// [publicationStamp] is a LOCAL concurrency marker: owner/DB/control/lists
  /// combined; it is not a server revision or authority.
  factory AppliedView.issue({
    required String owner,
    required String dbIncarnation,
    required String loginInstance,
    required String accountControlRevision,
    required String snapshotRevision,
    required Set<String> excluded,
    required Map<String, OwnershipOwedReupload> owed,
    required DateTime validityDeadline,
  }) {
    final sortedEx = excluded.toList()..sort();
    final sortedOwed = owed.keys.toList()..sort();
    final digest = sha256
        .convert(
          utf8.encode(
            jsonEncode({
              'x': sortedEx,
              'o': [
                for (final k in sortedOwed)
                  [k, '${owed[k]!.floor}', owed[k]!.token],
              ],
            }),
          ),
        )
        .toString();
    final stamp = sha256
        .convert(
          utf8.encode(
            jsonEncode([
              owner,
              dbIncarnation,
              loginInstance,
              accountControlRevision,
              snapshotRevision,
              digest,
            ]),
          ),
        )
        .toString();
    return AppliedView._(
      owner: owner,
      dbIncarnation: dbIncarnation,
      loginInstance: loginInstance,
      accountControlRevision: accountControlRevision,
      snapshotRevision: snapshotRevision,
      listsDigest: digest,
      publicationStamp: stamp,
      validityDeadline: validityDeadline,
      excluded: excluded,
      owed: owed,
    );
  }

  final String owner, dbIncarnation, loginInstance;

  /// Decimal string of the applied snapshot's `account_upload.revision`.
  final String accountControlRevision;
  final String snapshotRevision, listsDigest, publicationStamp;
  final DateTime validityDeadline;

  /// `v3SourceKey(source_report_id)` values of the own exclusion list.
  final Set<String> excluded;
  final Map<String, OwnershipOwedReupload> owed;

  /// THE single exclusion test (drain, lane inputs/events, final submit).
  /// Callers never re-implement the key derivation. An unusable source id is
  /// held, never hashed as the string 'null'.
  bool holds(Object? sourceReportId) {
    if (excluded.isEmpty) return false;
    if (sourceReportId is! String || sourceReportId.isEmpty) return true;
    return excluded.contains(v3SourceKey(sourceReportId));
  }

  bool holdsAnyEvent(Object? events) =>
      events is List &&
      events.any((e) => e is Map && holds(e['source_report_id']));
}

sealed class OwnershipReadiness {
  const OwnershipReadiness();
}

/// Nothing applied / unreadable / other owner / DB: new mutations hold.
class OwnershipUnknown extends OwnershipReadiness {
  const OwnershipUnknown(this.reason);
  final String reason;
}

/// `ownership_refresh_required` seen, a higher control was observed, or the
/// snapshot expired: a NEW complete snapshot must be applied first.
class OwnershipRefreshRequired extends OwnershipReadiness {
  const OwnershipRefreshRequired(this.reason);
  final String reason;
}

class OwnershipBlockedReadiness extends OwnershipReadiness {
  const OwnershipBlockedReadiness();
}

class OwnershipReady extends OwnershipReadiness {
  const OwnershipReady(this.view);
  final AppliedView view;
}
