/// The transfer methods of the `com.fentanest.app_file_storage/files` channel and the exact argument keys each
/// takes — the one place both callers (the app's TransferIntakeRunner and DatabaseStorage) build their arguments.
/// Mirrored by Kotlin `TransferQuarantine.argumentKeys`; `test/services/transfer_channel_contract_test.dart` keeps
/// the two tables equal. A method with no keys takes no arguments (an empty map is sent).
abstract final class TransferChannel {
  static const evidence = 'transferEvidence';
  static const quarantineBegin = 'transferQuarantineBegin';
  static const quarantineMove = 'transferQuarantineMove';
  static const quarantineRecordKeys = 'transferQuarantineRecordKeys';
  static const quarantineComplete = 'transferQuarantineComplete';
  static const fenceCommunity = 'transferFenceCommunity';
  static const awaitCommunityFence = 'transferAwaitCommunityFence';
  static const releaseCommunityFence = 'transferReleaseCommunityFence';
  static const communityOpenAllowed = 'transferCommunityOpenAllowed';
  static const manifestIncarnations = 'transferManifestIncarnations';

  /// D274 user-confirmed sharing restart (design §5.2 I0-4).
  static const restartEligibility = 'transferRestartEligibility';
  static const restartClaim = 'transferRestartClaim';
  static const restartConfirm = 'transferRestartConfirm';
  static const restartBegin = 'transferRestartBegin';
  static const restartInspectHistory = 'transferRestartInspectHistory';
  static const restartReleaseHistory = 'transferRestartReleaseHistory';
  static const restartConfirmHistory = 'transferRestartConfirmHistory';
  static const restartBeginHistory = 'transferRestartBeginHistory';
  static const restartResumeHistory = 'transferRestartResumeHistory';
  static const restartUpdateHistory = 'transferRestartUpdateHistory';

  /// Removes temporary community copies a dead process left (design v4.5); the local data wipe calls it.
  static const sweepTemporaryCopies = 'transferSweepTemporaryCopies';

  /// The typed error code of a refused [restartClaim]; `details` is the reason (`control_already_open`).
  static const restartClaimRefusedCode = 'RESTART_CLAIM_REFUSED';

  static const Map<String, Set<String>> argumentKeys = {
    restartEligibility: {},
    restartClaim: {},
    restartBegin: {'id', 'communityKey', 'sharedFiles'},
    sweepTemporaryCopies: {},
    evidence: {'sharedFiles'},
    quarantineBegin: {'id', 'route', 'content', 'sharedFiles'},
    quarantineMove: {'id'},
    quarantineRecordKeys: {'id', 'keys'},
    quarantineComplete: {'id'},
    fenceCommunity: {},
    awaitCommunityFence: {'ticket'},
    releaseCommunityFence: {'allowSharedWork'},
    communityOpenAllowed: {},
    manifestIncarnations: {},
  };

  /// D251 V4 has its own typed request and source capture protocol.
  static const Map<String, Set<String>> sharedHistoryArgumentKeys = {
    restartConfirm: {'request'},
    restartInspectHistory: {},
    restartReleaseHistory: {'captureId'},
    restartConfirmHistory: {'captureId', 'request'},
    restartBeginHistory: {'id', 'captureId'},
    restartResumeHistory: {'id'},
    restartUpdateHistory: {'request'},
  };

  /// The arguments for [method], checked against [argumentKeys]: an unknown method, a missing or an extra key is a
  /// programming error here, never a channel call the native side has to reject.
  static Map<String, Object?> arguments(
    String method, [
    Map<String, Object?> values = const {},
  ]) {
    final keys = argumentKeys[method] ?? sharedHistoryArgumentKeys[method];
    if (keys == null) throw ArgumentError.value(method, 'method');
    final given = values.keys.toSet();
    if (given.length != keys.length || !given.containsAll(keys)) {
      throw ArgumentError.value(given, method, 'expected $keys');
    }
    return values;
  }
}
