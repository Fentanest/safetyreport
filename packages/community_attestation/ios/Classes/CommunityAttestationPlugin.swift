import Flutter
import Foundation

public final class CommunityAttestationPlugin: NSObject, FlutterPlugin {
  // Shared serial boundary; method results are always delivered on main.
  private static let io = DispatchQueue(label: "com.fentanest.community-auth-session", autoreleaseFrequency: .workItem)
  private var attachment: CampaignControlV2Attachment?
  private var detached = false
  private static var ledger: CampaignLedger?
  private static var store: CampaignDurableStore?
  private static var bootFailure: String?
  private static func privateRoot() throws -> URL {
    var root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true).appendingPathComponent("community-control", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
    var values = URLResourceValues(); values.isExcludedFromBackup = true
    try root.setResourceValues(values)
    return root
  }
  private static func control() throws -> CampaignLedger {
    guard Bundle.main.bundleURL.pathExtension != "appex" else { try ccError("UnsupportedProcess") }
    if let failure = bootFailure { try ccError(failure) }
    if let ledger = ledger { return ledger }
    do {
      let store = try CampaignDurableStore(url: privateRoot()); Self.store = store
      let ledger = try CampaignLedger(saved: store.load(), elapsed: { ccElapsedMilliseconds() }, wall: { Int64(Date().timeIntervalSince1970 * 1000) }, ownerValid: { store.valid() }, persist: { try store.save($0) })
      Self.ledger = ledger; return ledger
    } catch {
      if case CampaignFailure.code(let code) = error { bootFailure = code } else { bootFailure = "Unavailable" }
      throw error
    }
  }
  public static func register(with registrar: FlutterPluginRegistrar) {
    let instance = CommunityAttestationPlugin()
    let channel = FlutterMethodChannel(name: "com.fentanest.mysafetyreport/attestation", binaryMessenger: registrar.messenger())
    registrar.addMethodCallDelegate(instance, channel: channel)
    let legacy = FlutterMethodChannel(name: "com.fentanest.mysafetyreport/campaign_control_v1", binaryMessenger: registrar.messenger())
    legacy.setMethodCallHandler { _, result in result(FlutterError(code:"Unsupported",message:nil,details:ccErrorEnvelope(CampaignFailure.code("Unsupported")))) }
    let campaign = FlutterMethodChannel(name: "com.fentanest.mysafetyreport/campaign_control_v2", binaryMessenger: registrar.messenger())
    campaign.setMethodCallHandler { [instance] call, result in
      guard let args = call.arguments as? [String: Any] else { result(FlutterError(code:"Invalid", message:nil, details:ccErrorEnvelope(CampaignFailure.code("Invalid")))); return }
      let raw = Row(dictionary:args)
      let input: Row
      // G0 precedes privateRoot, singleton, lock, and file access.
      do {
        // Validate the original NSNumber types before JSON deep-copying. A
        // floating 2.0 must not be normalized into an integer protocol value.
        try CampaignLedger.validate(call.method,raw)
        input = try ccCopy(raw)
      }
      catch { Self.reply(error,result); return }
      Self.io.async {
        do {
          guard !instance.detached else { try ccError("Foreign") }
          let ledger = try Self.control()
          if instance.attachment == nil { instance.attachment = try ledger.attach() }
          let value = try ledger.call(call.method,input,attachment:instance.attachment!)
          DispatchQueue.main.async { result(value) }
          // Foreground native maintenance is separate from the committed settle
          // transaction. It creates no timer/background/WorkManager registration.
          if let business = value.row("reply"), ["bootstrapDbVerified","requestEvaluation","finishDriverWithoutPlan","releaseStop"].contains(business.s("businessMethod")) {
            Self.io.async {
              do { try ledger.foregroundDrain() }
              catch {
                if case CampaignFailure.code("CapacityWait") = error {
                  // Demand remains uncompleted, not scheduled/done. ACK/space or
                  // the next supported foreground request retries maintenance.
                  return
                }
                // Unexpected maintenance/storage failure fails the process
                // control boundary; no successful wake/close is manufactured.
                Self.bootFailure = "Fault"
              }
            }
          }
        } catch { DispatchQueue.main.async { Self.reply(error,result) } }
      }
    }
  }
  private static func reply(_ error: Error, _ result: FlutterResult) {
    let envelope = ccErrorEnvelope(error)
    result(FlutterError(code:envelope.s("code"),message:envelope.s("code"),details:envelope))
  }

  public func detachFromEngine(for registrar: FlutterPluginRegistrar) {
    Self.io.async {
      self.detached = true
      self.attachment?.sealAdmission()
      if let attachment = self.attachment {
        do { try Self.ledger?.detached(attachment.id) } catch { Self.bootFailure = "Fault" }
      }
    }
    // SessionOperationFence is intentionally untouched.
  }
  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard ["authLockSessionAcquire", "authLockSessionRelease"].contains(call.method) else {
      result(FlutterError(code: "Unsupported", message: "이 기기에서는 아직 이 기능을 지원하지 않아요.", details: nil)); return
    }
    guard let args = call.arguments as? [String: Any], args.count == 1, let id = args["lease_id"] as? String else {
      result(FlutterError(code: "Invalid", message: nil, details: nil)); return
    }
    if call.method == "authLockSessionAcquire", !SessionOperationFence.validId(id) {
      result(FlutterError(code:"Invalid",message:nil,details:nil)); return
    }
    Self.io.async {
      do {
        let root = try Self.privateRoot()
        let value: Bool
        if call.method == "authLockSessionAcquire" { value = try SessionOperationFence.acquire(root: root, id: id) }
        else { try SessionOperationFence.release(root: root, id: id); value = true }
        DispatchQueue.main.async { result(value) }
      } catch {
        let code: String
        if case SessionOperationFence.Failure.invalid = error { code = "Invalid" } else { code = "Unavailable" }
        DispatchQueue.main.async { result(FlutterError(code: code, message: code, details: nil)) }
      }
    }
  }
}
