import Flutter
import Foundation

public final class CommunityAttestationPlugin: NSObject, FlutterPlugin {
  // Shared serial boundary; method results are always delivered on main.
  private static let io = DispatchQueue(label: "com.fentanest.community-auth-session")
  private let engineId = ccUUID()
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
    let campaign = FlutterMethodChannel(name: "com.fentanest.mysafetyreport/campaign_control_v1", binaryMessenger: registrar.messenger())
    campaign.setMethodCallHandler { [instance] call, result in
      guard CampaignLedger.fields[call.method] != nil else { result(FlutterError(code:"Unsupported",message:nil,details:nil)); return }
      guard let args = call.arguments as? [String: Any] else { result(FlutterError(code:"Invalid", message:nil, details:nil)); return }
      let input = Row(dictionary:args)
      // G0 precedes privateRoot, singleton, lock, and file access.
      do { try CampaignLedger.validate(call.method,input) }
      catch { Self.reply(error,result); return }
      Self.io.async {
        do {
          let value = try Self.control().call(call.method,input,engine:instance.engineId)
          DispatchQueue.main.async { result(value) }
        } catch { DispatchQueue.main.async { Self.reply(error,result) } }
      }
    }
  }
  private static func reply(_ error: Error, _ result: FlutterResult) {
    let code: String
    if case CampaignFailure.code(let c) = error { code = c } else { code = "Fault" }
    result(FlutterError(code:code,message:code,details:nil))
  }
  public func detachFromEngine(for registrar: FlutterPluginRegistrar) {
    let id = engineId
    Self.io.async { do { try Self.ledger?.detached(id) } catch { Self.bootFailure = "Fault" } }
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
