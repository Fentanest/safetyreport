import 'dart:convert';
import 'package:crypto/crypto.dart';
import '../community_store.dart';
import '../auth/auth_commit_fence.dart' show AuthCommitFence, AuthPhase;
import '../auth/authorized_sql.dart' show AuthSessionReader;
import '../auth/product_auth_fence.dart' show ProductAuthSessionReader;

String ownershipUploadKey(String dbNamespace, String owner) =>
    'ownership_upload:${sha256.convert(utf8.encode('$dbNamespace|$owner'))}';

class AccountUploadControl {
  AccountUploadControl._(
    this.blocked,
    this.revision,
    this.inquiryId,
    this.blockedAt,
  );
  final bool blocked;
  final BigInt revision;
  final String? inquiryId;
  final DateTime? blockedAt;
  static final inquiryPattern = RegExp(r'^OB1-[A-Z2-7]{26}$');
  static AccountUploadControl parse(Object? raw) {
    if (raw is! Map ||
        raw.length != 5 ||
        raw.keys.any(
          (k) => !const {
            'state',
            'reason',
            'inquiry_id',
            'revision',
            'blocked_at',
          }.contains(k),
        )) {
      throw const FormatException('ownership_control_invalid');
    }
    final revision = raw['revision'];
    if (revision is! String ||
        !RegExp(r'^(0|[1-9][0-9]{0,19})$').hasMatch(revision)) {
      throw const FormatException('ownership_control_invalid');
    }
    if (raw['state'] == 'allowed' &&
        raw['reason'] == null &&
        raw['inquiry_id'] == null &&
        raw['blocked_at'] == null) {
      return AccountUploadControl._(false, BigInt.parse(revision), null, null);
    }
    final id = raw['inquiry_id'], at = raw['blocked_at'];
    final date =
        at is String &&
            RegExp(
              r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,6})?Z$',
            ).hasMatch(at)
        ? DateTime.tryParse(at)
        : null;
    if (raw['state'] != 'blocked' ||
        raw['reason'] != 'ownership_conflict' ||
        id is! String ||
        !inquiryPattern.hasMatch(id) ||
        date == null ||
        date.toIso8601String().substring(0, 19) !=
            (at as String).substring(0, 19)) {
      throw const FormatException('ownership_control_invalid');
    }
    return AccountUploadControl._(
      true,
      BigInt.parse(revision),
      id,
      date.toUtc(),
    );
  }

  Map<String, Object?> toJson() => {
    'state': blocked ? 'blocked' : 'allowed',
    'reason': blocked ? 'ownership_conflict' : null,
    'inquiry_id': inquiryId,
    'revision': '$revision',
    'blocked_at': blockedAt?.toIso8601String(),
  };
}

enum OwnershipAdmissionReason {
  allowed,
  ownershipBlocked,
  statusUnknown,
  controlInvalid,
  authUnavailable,
  dbUnavailable,
  scopeChanged,
  storageUnavailable,
}

class OwnershipAdmissionDecision {
  const OwnershipAdmissionDecision(this.reason);
  final OwnershipAdmissionReason reason;
  bool get mayEnter => reason == OwnershipAdmissionReason.allowed;
}

/// READ-ONLY additional admission for upload/evidence SERVER MUTATION units.
/// D83 also consumes confirmed ownershipBlocked for official sync admission.
/// Status/receipts reads and local-only viewing/cleanup remain independent.
/// Opens no store, starts no HTTP/driver, mints no ticket, writes no SQL.
/// A cached allowed decision is NOT upload authority: all existing auth, pause,
/// proof and before-next-batch authenticated status checks still apply.
Future<OwnershipAdmissionDecision> ownershipUploadAdmission({
  required CommunityStore store,
  AuthSessionReader? sessions,
}) async {
  const unavailable = OwnershipAdmissionDecision(
    OwnershipAdmissionReason.authUnavailable,
  );
  final reader = sessions ?? ProductAuthSessionReader();
  try {
    final before = await reader.readIdentity();
    if (before == null || !before.usable) return unavailable;
    final db = await store.meta('db_incarnation');
    if (db == null || db.isEmpty) {
      return const OwnershipAdmissionDecision(
        OwnershipAdmissionReason.dbUnavailable,
      );
    }
    final authority = AuthCommitFence(store: store, dbUuid: db);
    final fixed = await authority.readAuthority();
    if (fixed == null ||
        fixed.phase != AuthPhase.stable ||
        fixed.dbUuid != db ||
        fixed.ownerId != before.owner ||
        fixed.loginInstance != before.loginInstance) {
      return unavailable;
    }
    final cached = await store.meta(ownershipUploadKey(db, before.owner));
    final after = await reader.readIdentity();
    final live = await authority.readAuthority();
    if (after == null ||
        !after.usable ||
        after.owner != before.owner ||
        after.loginInstance != before.loginInstance ||
        live?.stamp != fixed.stamp ||
        await store.meta('db_incarnation') != db) {
      return const OwnershipAdmissionDecision(
        OwnershipAdmissionReason.scopeChanged,
      );
    }
    if (cached == null) {
      return const OwnershipAdmissionDecision(
        OwnershipAdmissionReason.statusUnknown,
      );
    }
    try {
      final control = AccountUploadControl.parse(jsonDecode(cached));
      return OwnershipAdmissionDecision(
        control.blocked
            ? OwnershipAdmissionReason.ownershipBlocked
            : OwnershipAdmissionReason.allowed,
      );
    } on FormatException {
      return const OwnershipAdmissionDecision(
        OwnershipAdmissionReason.controlInvalid,
      );
    }
  } catch (_) {
    return const OwnershipAdmissionDecision(
      OwnershipAdmissionReason.storageUnavailable,
    );
  }
}
