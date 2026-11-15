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
  static const releaseCommunityFence = 'transferReleaseCommunityFence';
  static const communityOpenAllowed = 'transferCommunityOpenAllowed';
  static const manifestIncarnations = 'transferManifestIncarnations';

  static const Map<String, Set<String>> argumentKeys = {
    evidence: {'sharedFiles'},
    quarantineBegin: {'id', 'route', 'content', 'sharedFiles'},
    quarantineMove: {'id'},
    quarantineRecordKeys: {'id', 'keys'},
    quarantineComplete: {'id'},
    fenceCommunity: {},
    releaseCommunityFence: {},
    communityOpenAllowed: {},
    manifestIncarnations: {},
  };

  /// The arguments for [method], checked against [argumentKeys]: an unknown method, a missing or an extra key is a
  /// programming error here, never a channel call the native side has to reject.
  static Map<String, Object?> arguments(
    String method, [
    Map<String, Object?> values = const {},
  ]) {
    final keys = argumentKeys[method];
    if (keys == null) throw ArgumentError.value(method, 'method');
    final given = values.keys.toSet();
    if (given.length != keys.length || !given.containsAll(keys)) {
      throw ArgumentError.value(given, method, 'expected $keys');
    }
    return values;
  }
}
