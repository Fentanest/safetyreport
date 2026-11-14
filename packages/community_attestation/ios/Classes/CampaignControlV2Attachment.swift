import Foundation

/// Native object identity is the admission credential. Strings supplied by Dart
/// cannot attach/re-attach a root. Used only on the plugin's serial IO boundary.
final class CampaignControlV2Attachment {
  let session: CampaignControlV2Session
  let id: String
  let generation: Int64 = 1
  private(set) weak var owner: CampaignLedger?
  private(set) var dartCapability = ccUUID() + ccUUID()
  private(set) var nativeCapability = ccUUID() + ccUUID()
  private(set) var admissionClosed = false
  private(set) var closed = false
  init(session: CampaignControlV2Session = CampaignControlV2Session()) { self.session = session; id = ccUUID() }
#if CCV2_TESTING
  init(testId: String) { session = CampaignControlV2Session(); id = testId; dartCapability = "synthetic-producer-capability"; nativeCapability = "synthetic-native-capability" }
#endif
  func bind(to ledger: CampaignLedger) throws {
    guard owner == nil else { try ccError("Foreign") }; owner = ledger
  }
  func sealAdmission() { admissionClosed = true }
  func finishClosure() { admissionClosed = true; closed = true }
  func capability(_ producer: String) -> String {
    producer == "dartRoot" ? dartCapability : nativeCapability
  }
}
