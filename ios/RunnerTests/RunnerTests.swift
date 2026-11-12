import Darwin
import Flutter
import UIKit
import XCTest
@testable import Runner

// Only compiled into the XCTest bundle. The product registers no test channel.
@MainActor
final class RunnerTests: XCTestCase {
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
