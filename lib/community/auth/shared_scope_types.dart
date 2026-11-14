/// Local observations only. None of these values grant SQL, sharing, native
/// completion or personal-file authority. Sensitive fields never enter toString.
enum SharedSessionKind {
  absent,
  usable,
  expired,
  inactive,
  legacy,
  invalid,
  unreadable,
}

enum SharedScopeKind { provenAbsent, presentStable, pending, unavailable }

enum SharedOwnedActivity {
  none,
  ordinary,
  identityTransition,
  destructiveUnknown,
  unreadable,
}

enum PersonalChangeState { none, completed, pending, unreadable }

enum RemoteBindingDisposition { notApplicable, pending, confirmed }

final class SharedHistoryEvidence {
  const SharedHistoryEvidence({
    required this.accountFingerprint,
    this.localMemberId,
    this.grantId,
    this.datasetKey,
  });
  final String accountFingerprint;
  final String? localMemberId, grantId, datasetKey;
  Map<String, Object?> get values => {
    'account': accountFingerprint,
    'member': localMemberId,
    'grant': grantId,
    'dataset': datasetKey,
  };
  @override
  String toString() => 'SharedHistoryEvidence';
}

final class SharedSessionInspection {
  SharedSessionInspection({
    required this.kind,
    required this.sourceStamp,
    this.ownerId,
    this.loginInstance,
    this.kakaoMemberId,
    this.connectedAt,
    this.projectNamespace,
    this.identityPending = false,
    this.bindingPresent = false,
    this.reason,
    List<SharedHistoryEvidence> history = const [],
  }) : history = List.unmodifiable(history);
  final SharedSessionKind kind;

  /// Opaque source revision/hash, never a token or native permission.
  final String sourceStamp;
  final String? ownerId,
      loginInstance,
      kakaoMemberId,
      connectedAt,
      projectNamespace,
      reason;
  final bool identityPending, bindingPresent;
  final List<SharedHistoryEvidence> history;
  bool get hasSession =>
      kind != SharedSessionKind.absent &&
      kind != SharedSessionKind.unreadable &&
      kind != SharedSessionKind.invalid;
  Map<String, Object?> get values => {
    'kind': kind.name,
    'stamp': sourceStamp,
    'owner': ownerId,
    'login': loginInstance,
    'member': kakaoMemberId,
    'connected': connectedAt,
    'namespace': projectNamespace,
    'identity_pending': identityPending,
    'binding_present': bindingPresent,
    'reason': reason,
    'history': history.map((h) => h.values).toList(),
  };
  @override
  String toString() => 'SharedSessionInspection(${kind.name})';
}

abstract interface class SharedScopeSessionReader {
  /// Strict read: absent means key genuinely missing after a successful read.
  /// Includes related consent/preparation keys; never calls _safeRead/HTTP/load.
  Future<SharedSessionInspection> inspectSharedSessionStrict();
}

final class SharedLocalEvidence {
  const SharedLocalEvidence({
    required this.memberId,
    required this.ownerRevision,
    required this.databasePath,
    required this.databaseIdentity,
    required this.configurationRevision,
    required this.personalChangeState,
    this.personalChangeId,
    this.personalTargetDigest,
  });
  final String memberId, ownerRevision, databasePath, databaseIdentity;
  final int configurationRevision;
  final PersonalChangeState personalChangeState;
  final String? personalChangeId, personalTargetDigest;
  Map<String, Object?> get values => {
    'member': memberId,
    'owner_revision': ownerRevision,
    'db_path': databasePath,
    'db_identity': databaseIdentity,
    'configuration': configurationRevision,
    'personal_state': personalChangeState.name,
    'personal_change': personalChangeId,
    'personal_target': personalTargetDigest,
  };
  @override
  String toString() => 'SharedLocalEvidence';
}

final class SharedSelectionEvidence {
  const SharedSelectionEvidence({
    required this.mayQueryServer,
    required this.hadValidConsent,
  });
  final bool mayQueryServer, hadValidConsent;
  Map<String, Object?> get values => {
    'may_query': mayQueryServer,
    'prior_consent': hadValidConsent,
  };
}
