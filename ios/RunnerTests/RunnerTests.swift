import Darwin
import Flutter
import UIKit
import XCTest
@testable import Runner

// Only compiled into the XCTest bundle. The product registers no test channel.
@MainActor
final class RunnerTests: XCTestCase {
  func testS6ScreensAndRealDeviceInfoChannel() async throws {
    let support = try FileManager.default.url(for: .applicationSupportDirectory,
      in: .userDomainMask, appropriateFor: nil, create: true)
    let complete = support.appendingPathComponent("s6-complete.json")
    let deadline = Date().addingTimeInterval(180)
    while !FileManager.default.fileExists(atPath: complete.path) && Date() < deadline {
      try await Task.sleep(nanoseconds: 200_000_000)
    }
    let data = try Data(contentsOf: complete)
    let result = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    XCTAssertEqual(result["errors"] as? [String], [])
    XCTAssertEqual(result["platform"] as? String, "iOS")
    XCTAssertEqual(result["os"] as? String, "iOS " + UIDevice.current.systemVersion)
    XCTAssertEqual(result["model"] as? String,
      ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"])
  }

  func testSupportDeviceInfoContainsOnlyOSAndSimulatedHardware() {
    let info = AppDelegate.supportDeviceInfo()
    XCTAssertEqual(info["release"], UIDevice.current.systemVersion)
    #if targetEnvironment(simulator)
    let model = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"]
    XCTAssertNotNil(model)
    XCTAssertEqual(info["model"], model)
    XCTAssertTrue(model!.hasPrefix("iPhone") || model!.hasPrefix("iPad"))
    #endif
    XCTAssertEqual(Set(info.keys), Set(["release", "model"]))
    XCTAssertNotEqual(info["model"], "x86_64")
    XCTAssertNotEqual(info["model"], "arm64")
  }

  func testCommunityCallbackAddressValidation() {
    XCTAssertTrue(AppDelegate.isCommunityAuthLink(URL(string: "com.fentanest.mysafetyreport://auth/callback?code=synthetic-code")!))
    for link in [
      "other://auth/callback?code=synthetic-code",
      "com.fentanest.mysafetyreport://auth/other",
      "com.fentanest.mysafetyreport://user@auth/callback",
      "com.fentanest.mysafetyreport://auth:123/callback",
      "com.fentanest.mysafetyreport://auth/callback?code=" + String(repeating: "a", count: 4096)
    ] {
      XCTAssertFalse(AppDelegate.isCommunityAuthLink(URL(string: link)!))
    }
  }

  private final class Harness {
    var engine: FlutterEngine?
    let channel: FlutterMethodChannel
    init(_ engine: FlutterEngine, _ channel: FlutterMethodChannel) {
      self.engine = engine; self.channel = channel
    }
    func destroy() {
      channel.setMethodCallHandler(nil)
      engine?.destroyContext()
      engine = nil
    }
  }

  private func start(_ name: String) async throws -> Harness {
    let engine = FlutterEngine(name: name, project: nil, allowHeadlessExecution: true)
    XCTAssertTrue(engine.run(withEntrypoint: "iosOwnerEngineMain"))
    GeneratedPluginRegistrant.register(with: engine)
    let channel = FlutterMethodChannel(name: "sr.storage.engine-test", binaryMessenger: engine.binaryMessenger)
    let ready = expectation(description: "\(name) helper/owner ready")
    var failure: String?
    channel.setMethodCallHandler { call, result in
      if call.method == "ready" { ready.fulfill(); result(nil) }
      else if call.method == "failed" { failure = "\(call.arguments ?? "unknown")"; ready.fulfill(); result(nil) }
      else { result(FlutterMethodNotImplemented) }
    }
    await fulfillment(of: [ready], timeout: 30)
    if let failure { throw NSError(domain: failure, code: 1) }
    return Harness(engine, channel)
  }

  private func call(_ host: Harness, _ method: String, _ args: [String: Any] = [:]) async throws -> Any? {
    try await withCheckedThrowingContinuation { continuation in
      host.channel.invokeMethod(method, arguments: args) { reply in
        if let error = reply as? FlutterError {
          continuation.resume(throwing: NSError(domain: "\(error.code): \(error.message ?? "") \(error.details ?? "")", code: 1))
        } else { continuation.resume(returning: reply) }
      }
    }
  }

  private struct Inode: Hashable { let device: Int32; let inode: UInt64 }
  private func familyInodes(_ path: String) -> Set<Inode> {
    var result = Set<Inode>()
    for suffix in ["", "-wal", "-shm", "-journal"] {
      var info = stat()
      if stat(path + suffix, &info) == 0 { result.insert(Inode(device: info.st_dev, inode: info.st_ino)) }
    }
    return result
  }
  private func openFamilyFDs(_ inodes: Set<Inode>) -> [Int32] {
    // Independent fstat scan, including unlinked descriptors. Registry claims
    // and F_GETPATH failures are never treated as proof that an FD is closed.
    var found = [Int32]()
    for fd in 0..<getdtablesize() {
      var info = stat()
      if fstat(fd, &info) == 0 && inodes.contains(Inode(device: info.st_dev, inode: info.st_ino)) { found.append(fd) }
    }
    return found
  }

  func testRealTwoEngineDetachReclaimsTxnCursorAndRawOnlyAfterClose() async throws {
    let a = try await start("ios-s1-owner-A")
    let b = try await start("ios-s1-owner-B")
    defer { a.destroy(); b.destroy() }
    let directoryReply = try await call(b, "temporary")
    let directory = try XCTUnwrap(directoryReply as? String)
    let path = directory + "/contract.db"
    let openedReply = try await call(a, "open", ["path": path])
    let opened = try XCTUnwrap(openedReply as? [String: Any])
    XCTAssertNotNil(opened["owner"])
    _ = try await call(a, "hold")
    let inodes = familyInodes(path)
    XCTAssertFalse(inodes.isEmpty)
    XCTAssertFalse(openFamilyFDs(inodes).isEmpty, "observer must see real SQLite FDs before destruction")
    a.destroy()
    defer { FileManager.default.createFile(atPath: path + ".raw-release", contents: Data()) }
    let partialReply = try await call(b, "partial", ["path": path])
    let partial = try XCTUnwrap(partialReply as? [String: Any])
    XCTAssertEqual(partial["busy"] as? Bool, true, "running raw worker has no close receipt")
    XCTAssertFalse(openFamilyFDs(inodes).isEmpty, "raw worker really still owns an open family FD")
    _ = try await call(b, "releaseRaw", ["path": path])
    let recoveredReply = try await call(b, "recover", ["path": path])
    let recovered = try XCTUnwrap(recoveredReply as? [String: Any])
    XCTAssertEqual(recovered["reclaimed"] as? Bool, true)
    XCTAssertEqual((recovered["detached"] as? [Any])?.count, 0)
    XCTAssertEqual(openFamilyFDs(inodes), [], "helper receipt must correspond to actual closed family FDs")
    try FileManager.default.removeItem(atPath: directory)
  }

  func testRealTwoEngineBorrowedExchangeAdoptAfterCloseReceipt() async throws {
    let a = try await start("ios-s1-exchange-A")
    let b = try await start("ios-s1-exchange-B")
    defer { a.destroy(); b.destroy() }
    let directoryReply = try await call(b, "temporary")
    let directory = try XCTUnwrap(directoryReply as? String)
    let path = directory + "/exchange.db"
    _ = try await call(a, "open", ["path": path])
    let heldReply = try await call(a, "holdExchange")
    let held = try XCTUnwrap(heldReply as? [String: Any])
    let inodes = familyInodes(path)
    XCTAssertFalse(openFamilyFDs(inodes).isEmpty, "borrowed transaction has actual live SQLite descriptors")
    XCTAssertTrue(FileManager.default.fileExists(atPath: path + ".exchange.json"))
    a.destroy()
    let recoveredReply = try await call(b, "recoverExchange", ["path": path])
    let recovered = try XCTUnwrap(recoveredReply as? [String: Any])
    XCTAssertEqual(recovered["adopted"] as? Bool, true)
    XCTAssertEqual(recovered["dataset"] as? String, held["next_dataset"] as? String)
    XCTAssertEqual((recovered["detached"] as? [Any])?.count, 0)
    XCTAssertEqual(openFamilyFDs(inodes), [], "exchange transfer follows actual borrowed SQLite closure")
    try FileManager.default.removeItem(atPath: directory)
  }

}

@MainActor
final class IOSAuthControlTests: XCTestCase {
  private var engines: [FlutterEngine] = []
  private func start(_ name: String) async throws -> FlutterMethodChannel {
    let engine = FlutterEngine(name:name,project:nil,allowHeadlessExecution:true)
    XCTAssertTrue(engine.run(withEntrypoint:"iosAuthEngineMain"))
    GeneratedPluginRegistrant.register(with:engine)
    engines.append(engine)
    let channel = FlutterMethodChannel(name:"sr.auth.engine-test",binaryMessenger:engine.binaryMessenger)
    let ready = expectation(description:"\(name) ready")
    channel.setMethodCallHandler { call,result in
      if call.method == "ready" { ready.fulfill(); result(nil) } else { result(FlutterMethodNotImplemented) }
    }
    await fulfillment(of:[ready],timeout:30)
    return channel
  }
  private func invoke(_ c: FlutterMethodChannel,_ method: String,_ a: [String:Any] = [:]) async throws -> Any? {
    try await withCheckedThrowingContinuation { continuation in
      c.invokeMethod(method,arguments:a) { r in
        if let error = r as? FlutterError { continuation.resume(throwing:NSError(domain:error.code,code:(error.details as? NSNumber)?.intValue ?? 1,userInfo:[NSLocalizedDescriptionKey:error.message ?? error.code])) }
        else { continuation.resume(returning:r) }
      }
    }
  }
  private func control(_ ch: FlutterMethodChannel,_ method: String,_ args: [String:Any]) async throws -> [String:Any] {
    let r = try await invoke(ch,"control",["method":method,"args":args]); return try XCTUnwrap(r as? [String:Any])
  }
  func testControlTwoEnginesAndDetachRetainsProtectedPermit() async throws {
    defer { for engine in engines { engine.destroyContext() } }
    let a = try await start("s2-auth-A"), b = try await start("s2-auth-B")
    let support = try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:false).appendingPathComponent("community-control")
    func snapshot() throws -> [String:Data] {
      guard FileManager.default.fileExists(atPath:support.path) else { return [:] }
      var r: [String:Data] = [:]
      for url in try FileManager.default.contentsOfDirectory(at:support,includingPropertiesForKeys:nil) { r[url.lastPathComponent] = try Data(contentsOf:url) }
      return r
    }
    let beforeInvalid = try snapshot()
    do { _ = try await control(b,"status",["protocol":2]); XCTFail("invalid protocol accepted") }
    catch { XCTAssertEqual((error as NSError).domain,"Invalid") }
    XCTAssertEqual(try snapshot(),beforeInvalid,"G0 must not mutate or initialize native files")
    let common = try await invoke(b,"contract")
    XCTAssertEqual(common as? Bool,true,"shared Android/iOS contract on product native")
    let aid = UUID().uuidString.lowercased(), bid = UUID().uuidString.lowercased()
    let first = try await invoke(a,"latchAcquire",["id":aid])
    XCTAssertEqual(first as? Bool,true)
    let blocked = try await invoke(b,"latchAcquire",["id":bid])
    XCTAssertEqual(blocked as? Bool,false)
    _ = try await invoke(b,"latchRelease",["id":bid])
    let stillBlocked = try await invoke(b,"latchAcquire",["id":bid])
    XCTAssertEqual(stillBlocked as? Bool,false)
    _ = try await invoke(a,"latchRelease",["id":aid])
    let next = try await invoke(b,"latchAcquire",["id":bid])
    XCTAssertEqual(next as? Bool,true)
    _ = try await invoke(b,"latchRelease",["id":bid])
    let st = try await control(a,"status",["protocol":1])
    let sb = try await control(b,"status",["protocol":1])
    XCTAssertEqual(st["processEpoch"] as? String,sb["processEpoch"] as? String)
    XCTAssertNotEqual(st["engineId"] as? String,sb["engineId"] as? String)
    func args(_ values: [String:Any] = [:], bootstrap: Bool = false) -> [String:Any] {
      var a: [String:Any] = ["protocol":1,"requestId":UUID().uuidString.lowercased()]
      if !bootstrap { a["ledgerEpoch"] = st["ledgerEpoch"]; a["processEpoch"] = st["processEpoch"] }
      a.merge(values) { _,new in new }; return a
    }
    let db = st["boundDbUuid"] as? String ?? UUID().uuidString.lowercased()
    if st["code"] as? String == "Recovering" {
      let boot = try await control(a,"beginBootstrap",args(bootstrap:true))
      let verified = try await control(a,"bootstrapDbVerified",args(["capability":boot["capability"]!,"dbUuid":db]))
      XCTAssertEqual(verified["code"] as? String,"Ready")
    }
    let stop = try await control(a,"acquireStop",args(["ownerId":"s2-xctest","ttlMs":1000]))
    let begin = try await control(a,"beginProtected",args(["barrierId":stop["barrierId"]!,"ownerId":"s2-xctest","generation":stop["generation"]!,"dbUuid":db,"kind":"personal_destructive"]))
    let request = args(["permitId":begin["permitId"]!])
    let entered = try await control(a,"enterProtected",request)
    XCTAssertEqual(entered["grant"] as? Bool,true)
    let replay = try await control(a,"enterProtected",request)
    XCTAssertEqual(replay["grant"] as? Bool,false); XCTAssertEqual(replay["replayed"] as? Bool,true)
    engines.removeFirst().destroyContext()
    try await Task.sleep(nanoseconds:1_100_000_000)
    let takeover = try await control(b,"acquireStop",args(["ownerId":"s2-B","ttlMs":30000]))
    XCTAssertEqual(takeover["code"] as? String,"Busy","engine destruction/TTL cannot close actual callback obligation")

  }
  func testKeychainOriginalLifecycle() async throws {
    defer { for engine in engines { engine.destroyContext() } }
    let b = try await start("s2-keychain")
    let value = try await invoke(b,"keychain")
    XCTAssertEqual(value as? Bool,true)
  }
  func testWriterActualKeychainCallbackLifetimeAndDetach() async throws {
    defer { for engine in engines { engine.destroyContext() } }
    let a = try await start("s2-writer-A"), b = try await start("s2-writer-B")
    let id = UUID().uuidString.lowercased()
    _ = try await invoke(a,"holdWriter")
    let held = try await invoke(b,"latchAcquire",["id":id])
    XCTAssertEqual(held as? Bool,false,"observer returned, actual callback still holds writer")
    _ = try await invoke(a,"releaseWriter")
    let next = try await invoke(b,"latchAcquire",["id":id])
    XCTAssertEqual(next as? Bool,true,"actual callback completion releases writer")
    _ = try await invoke(b,"latchRelease",["id":id])
    _ = try await invoke(a,"holdWriter")
    engines.removeFirst().destroyContext()
    let detached = try await invoke(b,"latchAcquire",["id":id])
    XCTAssertEqual(detached as? Bool,false,"detach cannot release callback's non-expiring fence")
    _ = try await invoke(b,"cleanupWriterProbe")
  }

}
