/// D217: local private access is independent of sharing/server readiness.
/// This callback performs local owner/official-account/version checks only;
/// core still validates the original file/scope/lease/gaps. D220 permits
/// private work during an ownership hold; sharing alone remains blocked.
enum RebuildPersonalAccess {
  ready,
  loginRequired,
  ownerRequired,
  locked,
  scopeChanged,
  storageUnavailable,
}

typedef RebuildPersonalCheck = Future<RebuildPersonalAccess> Function();

enum RebuildPersonalOutcome { incomplete, completed, completedWithGaps }

enum RebuildSharingPhase { notSelected, pending, confirmed, blocked, unknown }

/// Local durable sharing view for this original run only. confirmed requires
/// the ordinary original receipt validator, never private fetched counts or a
/// successful staging merge. No HTTP/new job is started by reading this value.
class RebuildSharingProgress {
  const RebuildSharingProgress(this.phase, {this.reasonCode});
  final RebuildSharingPhase phase;
  final String? reasonCode;
  bool get confirmed => phase == RebuildSharingPhase.confirmed;
}

class RebuildResult {
  const RebuildResult({required this.personal, required this.sharing});
  final RebuildPersonalOutcome personal;
  final RebuildSharingProgress sharing;
  bool get personalComplete => personal != RebuildPersonalOutcome.incomplete;
}

/// Fire-and-forget wake on the existing pump. Core never awaits shared HTTP
/// or treats this notification as sharing success. No grant is synthesized.
typedef RebuildSharingWake = void Function(String originalRunId);
