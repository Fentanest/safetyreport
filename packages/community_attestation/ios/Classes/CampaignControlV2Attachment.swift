import Foundation

/// Native object identity is the admission credential. Strings supplied by Dart
/// cannot attach/re-attach a root. Used only on the plugin's serial IO boundary.
final class CampaignControlV2Attachment {
  let id: String
  let generation: Int64 = 1
  private(set) var dartCapability = ccUUID() + ccUUID()
  private(set) var nativeCapability = ccUUID() + ccUUID()
  private(set) var admissionClosed = false
  private(set) var closed = false
  init(id: String = ccUUID()) { self.id = id }
#if CCV2_TESTING
  func testCapabilities(dart: String, native: String) { dartCapability = dart; nativeCapability = native }
#endif
  func sealAdmission() { admissionClosed = true }
  func finishClosure() { admissionClosed = true; closed = true }
  func capability(_ producer: String) -> String {
    producer == "dartRoot" ? dartCapability : nativeCapability
  }
}
