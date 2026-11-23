import AVFoundation
import Flutter
import Foundation
import Security
import UIKit
import XCTest
@testable import Runner

private final class OfficialFixtureProtocol: URLProtocol {
  private var work: DispatchWorkItem?
  override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "fixture.invalid" }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    let block = DispatchWorkItem { [weak self] in
      guard let self else { return }
      if self.request.url?.path == "/flood" {
        let response = HTTPURLResponse(url: self.request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
        self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        // URLProtocol can deliver data already obtained before suspend took effect.
        self.client?.urlProtocol(self, didLoad: Data(repeating: 7, count: 512 * 1024))
        self.client?.urlProtocolDidFinishLoading(self)
        return
      }
      let response = HTTPURLResponse(url: self.request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "3"])!
      self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      self.client?.urlProtocol(self, didLoad: Data([1, 2, 3]))
      self.client?.urlProtocolDidFinishLoading(self)
    }
    work = block
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: block)
  }
  override func stopLoading() { work?.cancel() }
}

@MainActor
final class OfficialIosConnectionTests: XCTestCase {
  private func worker(_ name: String) async throws -> (FlutterEngine, FlutterMethodChannel) {
    let engine = FlutterEngine(name: name, project: nil, allowHeadlessExecution: true)
    XCTAssertTrue(engine.run(withEntrypoint: "iosAuthEngineMain"))
    GeneratedPluginRegistrant.register(with: engine)
    let channel = FlutterMethodChannel(name: "sr.auth.engine-test", binaryMessenger: engine.binaryMessenger)
    let ready = expectation(description: "fixture engine ready")
    channel.setMethodCallHandler { call, result in
      if call.method == "ready" { ready.fulfill(); result(nil) }
      else { result(FlutterMethodNotImplemented) }
    }
    await fulfillment(of: [ready], timeout: 15)
    return (engine, channel)
  }
  private func invoke(_ channel: FlutterMethodChannel, _ method: String) async throws -> Any? {
    try await withCheckedThrowingContinuation { continuation in
      channel.invokeMethod(method, arguments: nil) { value in
        if value is FlutterError { continuation.resume(throwing: NSError(domain: "fixture_channel", code: 1)) }
        else { continuation.resume(returning: value) }
      }
    }
  }
  func testActualSecureStorageDeleteAllPreservesDedicatedUUID() async throws {
    let before = try OfficialIosConnectionPlugin.deviceID()
    let (engine, channel) = try await worker("official-delete-all")
    defer { channel.setMethodCallHandler(nil); engine.destroyContext() }
    let deleted = try await invoke(channel, "deleteAllCredentials")
    XCTAssertEqual(deleted as? Bool, true)
    XCTAssertTrue(try OfficialIosConnectionPlugin.deviceID() == before)
    // The stored item itself: this-device-only after first unlock, never synchronized.
    let attrs: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: OfficialIosConnectionPlugin.deviceService,
      kSecAttrAccount as String: OfficialIosConnectionPlugin.deviceAccount,
      kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
      kSecReturnAttributes as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
    var found: CFTypeRef?
    XCTAssertEqual(SecItemCopyMatching(attrs as CFDictionary, &found), errSecSuccess)
    let item = found as? [String: Any]
    XCTAssertEqual(item?[kSecAttrAccessible as String] as? String,
      kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
    let sync = item?[kSecAttrSynchronizable as String]
    XCTAssertTrue(sync == nil || (sync as? NSNumber)?.boolValue == false)
  }
  func testActualEngineDetachCompletesPendingTaskAndPortalMultiCookies() async throws {
    var engine: FlutterEngine?
    var channel: FlutterMethodChannel?
    do { let pair = try await worker("official-detach"); engine = pair.0; channel = pair.1 }
    let unavailable = try await invoke(channel!, "connectionUnavailable")
    XCTAssertEqual(unavailable as? String, "engine_unavailable")
    let registrar = engine!.registrar(forPlugin: "OfficialFixture")!
    OfficialIosConnectionPlugin.register(with: registrar)
    let cookies = try await invoke(channel!, "portalCookieFixture") as! [String: Any]
    XCTAssertEqual((cookies["names"] as? [String])?.sorted(), ["WMONID", "safepeople.accessToken", "safepeople.refreshToken"].sorted())
    XCTAssertEqual(cookies["access_fresh"] as? Bool, true)
    XCTAssertEqual(cookies["refresh_deleted"] as? Bool, true)
    let plugin = engine!.valuePublished(byPlugin: "OfficialFixture") as! OfficialIosConnectionPlugin
    let finished = expectation(description: "actual engine detach task completion")
    _ = plugin.onCancel(withArguments: nil)
    _ = plugin.onListen(withArguments: nil) { value in
      if let e = value as? [String: Any], e["event"] as? String == "done" {
        XCTAssertEqual(e["code"] as? String, "engine_unavailable"); finished.fulfill()
      }
    }
    // Real delayed loopback response, no URLProtocol replacement.
    plugin.handle(FlutterMethodCall(methodName: "start", arguments: ["id": Int64(11),
      "url": "https://127.0.0.1:18443/slow-header", "method": "GET", "headers": [String: String](), "limit": 8192])) { value in XCTAssertNil(value) }
    channel?.setMethodCallHandler(nil); channel = nil
    engine?.destroyContext(); engine = nil
    await fulfillment(of: [finished], timeout: 5)
    XCTAssertTrue(plugin.engineDetachedForTest)
  }

  func testClassificationNeverTreatsCancellationTLSOrUnknownAsNetwork() {
    for (native, expected) in [(NSURLErrorCancelled, "cancelled"), (NSURLErrorTimedOut, "timeout"),
      (NSURLErrorServerCertificateUntrusted, "tls"), (NSURLErrorNotConnectedToInternet, "network"),
      (-987654, "unclassified")] {
      XCTAssertEqual(OfficialIosConnectionPlugin.classify(NSError(domain: NSURLErrorDomain, code: native)), expected)
    }
    XCTAssertEqual(OfficialIosConnectionPlugin.classify(NSError(domain: "fixture", code: 1)), "unclassified")
  }

  func testKeychainUUIDHasSeparateServiceAndSurvivesCredentialServiceDeleteAll() throws {
    let before = try OfficialIosConnectionPlugin.deviceID()
    XCTAssertEqual(UUID(uuidString: before)?.uuidString, before)
    // flutter_secure_storage_darwin default service is flutter_secure_storage_service.
    // Delete only the test app's credential service, never the dedicated device service.
    let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "flutter_secure_storage_service", kSecAttrSynchronizable as String: false]
    let status = SecItemDelete(q as CFDictionary)
    XCTAssertTrue(status == errSecSuccess || status == errSecItemNotFound)
    XCTAssertTrue(try OfficialIosConnectionPlugin.deviceID() == before)
  }

  func testConcurrentHeadersDataDoneAreRoutedByTaskID() async throws {
    let plugin = OfficialIosConnectionPlugin()
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [OfficialFixtureProtocol.self]
    plugin.configurationForTest = config
    var events: [Int64: [String]] = [:]
    let finished = expectation(description: "two task completions")
    finished.expectedFulfillmentCount = 2
    _ = plugin.onListen(withArguments: nil) { value in
      guard let e = value as? [String: Any], let id = e["id"] as? Int64, let kind = e["event"] as? String else { return }
      events[id, default: []].append(kind)
      if kind == "data" {
        XCTAssertEqual((e["data"] as? FlutterStandardTypedData)?.data, Data([1, 2, 3]))
        plugin.handle(FlutterMethodCall(methodName: "ack", arguments: ["id": id])) { _ in }
      }
      if kind == "done" { XCTAssertEqual(e["code"] as? String, "ok"); finished.fulfill() }
    }
    for id: Int64 in [1, 2] {
      plugin.handle(FlutterMethodCall(methodName: "start", arguments: ["id": id,
        "url": "https://fixture.invalid/data", "method": "GET", "headers": ["Cookie": "WMONID=selected"], "limit": 100])) { result in
        XCTAssertNil(result)
      }
    }
    await fulfillment(of: [finished], timeout: 5)
    XCTAssertEqual(events[1], ["headers", "data", "done"])
    XCTAssertEqual(events[2], ["headers", "data", "done"])
    _ = plugin.onCancel(withArguments: nil)
  }

  func testQueuedDataAboveBoundCancelsWithoutWaitingForConsumerAck() async {
    let plugin = OfficialIosConnectionPlugin()
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [OfficialFixtureProtocol.self]
    plugin.configurationForTest = config
    let finished = expectation(description: "bounded pending data terminated")
    var codes: [String] = []
    _ = plugin.onListen(withArguments: nil) { value in
      guard let event = value as? [String: Any] else { return }
      if event["event"] as? String == "done" {
        codes.append(event["code"] as! String)
        finished.fulfill()
      }
      // Intentionally no chunk ACK: a slow/paused consumer cannot cause unbounded memory.
    }
    plugin.handle(FlutterMethodCall(methodName: "start", arguments: ["id": Int64(100),
      "url": "https://fixture.invalid/flood", "method": "GET", "headers": [String: String](), "limit": 1024 * 1024])) { result in XCTAssertNil(result) }
    await fulfillment(of: [finished], timeout: 5)
    XCTAssertEqual(codes, ["buffer_limit"])
    _ = plugin.onCancel(withArguments: nil)
  }

  func testRealFoundationCompressionAndRedirectsOnTrustedLoopbackHTTPS() async throws {
    let plugin = OfficialIosConnectionPlugin()
    let expected = String(repeating: "합성 첨부\n", count: 100).data(using: .utf8)!
    let systemCookie = HTTPCookie(properties: [.name: "WMONID", .value: "system-fixture", .domain: "127.0.0.1", .path: "/", .secure: "TRUE"])!
    HTTPCookieStorage.shared.setCookie(systemCookie)
    defer { HTTPCookieStorage.shared.deleteCookie(systemCookie) }
    var bodies: [Int64: Data] = [:]
    var lengths: [Int64: Int64] = [:]
    var statuses: [Int64: Int] = [:]
    let finished = expectation(description: "compressed and redirect fixtures")
    let paths = ["/compression/plain", "/compression/gzip", "/compression/deflate", "/compression/br", "/redirect/301", "/redirect/302", "/redirect/307", "/redirect/308", "/json", "/video?token=synthetic"]
    finished.expectedFulfillmentCount = paths.count
    _ = plugin.onListen(withArguments: nil) { value in
      guard let e = value as? [String: Any], let id = e["id"] as? Int64, let kind = e["event"] as? String else { return }
      if kind == "headers" { lengths[id] = e["length"] as? Int64; statuses[id] = e["status"] as? Int }
      if kind == "data" {
        bodies[id, default: Data()].append((e["data"] as! FlutterStandardTypedData).data)
        plugin.handle(FlutterMethodCall(methodName: "ack", arguments: ["id": id])) { _ in }
      }
      if kind == "done" { XCTAssertEqual(e["code"] as? String, "ok"); finished.fulfill() }
    }
    for (index, path) in paths.enumerated() {
      plugin.handle(FlutterMethodCall(methodName: "start", arguments: ["id": Int64(index),
        "url": "https://127.0.0.1:18443" + path, "method": path == "/json" ? "POST" : "GET",
        "headers": path == "/json" ? ["User-Agent": "MobileClient/2.1.5.5 CFNetwork/fixture Darwin/fixture", "Accept": "application/json", "Content-Type": "application/json; charset=utf-8", "Accept-Encoding": "gzip, deflate, br", "Accept-Language": "ko-KR,ko;q=0.9", "Cookie": "WMONID=selected"] : ["User-Agent": "MobileClient/2.1.5.5 CFNetwork/fixture Darwin/fixture", "Accept": "*/*", "Accept-Encoding": "gzip, deflate, br", "Accept-Language": "ko-KR,ko;q=0.9", "Cookie": "WMONID=selected"],
        "body": path == "/json" ? FlutterStandardTypedData(bytes: Data("{\"fixture\":true}".utf8)) : FlutterStandardTypedData(bytes: Data()),
        "limit": 8192])) { result in XCTAssertNil(result) }
    }
    await fulfillment(of: [finished], timeout: 15)
    for id: Int64 in [0, 1, 2, 3] {
      XCTAssertEqual(bodies[id], expected)
      XCTAssertEqual(statuses[id], 200)
      XCTAssertEqual(lengths[id], id == 0 ? Int64(expected.count) : -1)
    }
    for (index, status) in [301, 302, 307, 308].enumerated() { XCTAssertEqual(statuses[Int64(index + 4)], status) }
    _ = plugin.onCancel(withArguments: nil)
  }

  func testBackgroundNotificationCompletesWaitingTaskWithTypedInterruption() async {
    let plugin = OfficialIosConnectionPlugin()
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [OfficialFixtureProtocol.self]
    plugin.configurationForTest = config
    let finished = expectation(description: "background interruption")
    _ = plugin.onListen(withArguments: nil) { value in
      if let e = value as? [String: Any], e["event"] as? String == "done" {
        XCTAssertEqual(e["code"] as? String, "interrupted"); finished.fulfill()
      }
    }
    plugin.handle(FlutterMethodCall(methodName: "start", arguments: ["id": Int64(4),
      "url": "https://fixture.invalid/data", "method": "GET", "headers": [String: String](), "limit": 100])) { result in XCTAssertNil(result) }
    NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    await fulfillment(of: [finished], timeout: 5)
    _ = plugin.onCancel(withArguments: nil)
  }

  func testProfileUsesWKWebViewAndStableDeviceUUIDWithSinglePreparation() async {
    let plugin = OfficialIosConnectionPlugin()
    let finished = expectation(description: "two profile waiters")
    finished.expectedFulfillmentCount = 2
    var values: [[String: String]] = []
    for _ in 0..<2 {
      plugin.handle(FlutterMethodCall(methodName: "prepare", arguments: nil)) { result in
        guard let profile = result as? [String: String] else { XCTFail("profile unavailable"); finished.fulfill(); return }
        values.append(profile)
        XCTAssertTrue(profile["portalUA"]?.contains("AppleWebKit") == true)
        XCTAssertEqual(profile["deviceModel"], "iPhone")
        XCTAssertFalse(profile["cfNetwork"]?.isEmpty ?? true)
        XCTAssertFalse(profile["darwin"]?.isEmpty ?? true)
        finished.fulfill()
      }
    }
    await fulfillment(of: [finished], timeout: 15)
    XCTAssertEqual(values.count, 2)
    if values.count == 2 { XCTAssertEqual(values[0], values[1]) }
  }

  func testDecompressedLimitCancelsCompressedExpansion() async {
    let plugin = OfficialIosConnectionPlugin()
    let finished = expectation(description: "decoded size limit")
    _ = plugin.onListen(withArguments: nil) { value in
      if let e = value as? [String: Any], e["event"] as? String == "done" {
        XCTAssertEqual(e["code"] as? String, "body_limit"); finished.fulfill()
      }
    }
    plugin.handle(FlutterMethodCall(methodName: "start", arguments: ["id": Int64(5),
      "url": "https://127.0.0.1:18443/compression/gzip", "method": "GET",
      "headers": ["Accept-Encoding": "gzip, deflate, br", "Cookie": "WMONID=selected"], "limit": 100])) { result in XCTAssertNil(result) }
    await fulfillment(of: [finished], timeout: 5)
    _ = plugin.onCancel(withArguments: nil)
  }

  func testPartialReadCancelWaitsForCompletionBeforeNextTask() async {
    let plugin = OfficialIosConnectionPlugin()
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [OfficialFixtureProtocol.self]
    plugin.configurationForTest = config
    var completed = false
    let finished = expectation(description: "partial stream cancel ACK")
    _ = plugin.onListen(withArguments: nil) { value in
      guard let e = value as? [String: Any], let kind = e["event"] as? String else { return }
      if kind == "data" {
        plugin.handle(FlutterMethodCall(methodName: "cancel", arguments: ["id": Int64(6)])) { result in
          XCTAssertNil(result); XCTAssertTrue(completed); finished.fulfill()
        }
      }
      if kind == "done" { XCTAssertEqual(e["code"] as? String, "cancelled"); completed = true }
    }
    plugin.handle(FlutterMethodCall(methodName: "start", arguments: ["id": Int64(6),
      "url": "https://fixture.invalid/data", "method": "GET", "headers": [String: String](), "limit": 100])) { result in XCTAssertNil(result) }
    await fulfillment(of: [finished], timeout: 5)
    _ = plugin.onCancel(withArguments: nil)
  }

  func testLongChunkedAndTruncatedResponsesRemainDistinct() async {
    let plugin = OfficialIosConnectionPlugin()
    var count = 0
    let finished = expectation(description: "chunked and cut")
    finished.expectedFulfillmentCount = 2
    _ = plugin.onListen(withArguments: nil) { value in
      guard let e = value as? [String: Any], let id = e["id"] as? Int64, let kind = e["event"] as? String else { return }
      if kind == "data" {
        if id == 7 { count += (e["data"] as! FlutterStandardTypedData).data.count }
        plugin.handle(FlutterMethodCall(methodName: "ack", arguments: ["id": id])) { _ in }
      }
      if kind == "done" {
        if id == 7 { XCTAssertEqual(e["code"] as? String, "ok") }
        else { XCTAssertTrue(["network", "protocol_error"].contains(e["code"] as? String ?? "")) }
        finished.fulfill()
      }
    }
    for (id, path): (Int64, String) in [(7, "/chunked"), (8, "/cut")] {
      plugin.handle(FlutterMethodCall(methodName: "start", arguments: ["id": id,
        "url": "https://127.0.0.1:18443" + path, "method": "GET", "headers": [String: String](), "limit": 2 * 1024 * 1024])) { result in XCTAssertNil(result) }
    }
    await fulfillment(of: [finished], timeout: 10)
    XCTAssertEqual(count, 819200)
    _ = plugin.onCancel(withArguments: nil)
  }

  func testAVPlayerCrossHostRedirectObservationUsesOnlyLocalFixture() async {
    let asset = AVURLAsset(url: URL(string: "https://127.0.0.1:18443/avredirect?token=synthetic-av")!, options: ["AVURLAssetHTTPHeaderFieldsKey": ["Cookie": "WMONID=av-canary", "User-Agent": "MobileClient/fixture"]])
    do { _ = try await asset.load(.isPlayable) }
    catch { /* The fixture is intentionally not a playable media file. Wire records are checked separately. */ }
  }

  func testCancelAckFollowsTaskCompletion() async throws {
    let plugin = OfficialIosConnectionPlugin()
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [OfficialFixtureProtocol.self]
    plugin.configurationForTest = config
    var completed = false
    let ack = expectation(description: "cancel and wait ACK")
    _ = plugin.onListen(withArguments: nil) { value in
      if let e = value as? [String: Any], e["event"] as? String == "done" {
        XCTAssertEqual(e["code"] as? String, "cancelled"); completed = true
      }
    }
    plugin.handle(FlutterMethodCall(methodName: "start", arguments: ["id": Int64(3),
      "url": "https://fixture.invalid/data", "method": "GET", "headers": [String: String](), "limit": 100])) { result in XCTAssertNil(result) }
    plugin.handle(FlutterMethodCall(methodName: "cancel", arguments: ["id": Int64(3)])) { result in
      XCTAssertNil(result); XCTAssertTrue(completed); ack.fulfill()
    }
    await fulfillment(of: [ack], timeout: 5)
    _ = plugin.onCancel(withArguments: nil)
  }
}

@MainActor
final class OfficialIosIPadTests: XCTestCase {
  func testIPadProfileAndDirectTransportBothRejectBeforeTransmission() {
    XCTAssertEqual(UIDevice.current.userInterfaceIdiom, .pad)
    let plugin = OfficialIosConnectionPlugin()
    _ = plugin.onListen(withArguments: nil) { _ in }
    plugin.handle(FlutterMethodCall(methodName: "prepare", arguments: nil)) { value in
      XCTAssertEqual((value as? FlutterError)?.code, "ipad_pending")
    }
    plugin.handle(FlutterMethodCall(methodName: "start", arguments: ["id": Int64(9),
      "url": "https://127.0.0.1:18443/forbidden", "method": "GET", "headers": [String: String](), "limit": 100])) { value in
      XCTAssertEqual((value as? FlutterError)?.code, "ipad_pending")
    }
    _ = plugin.onCancel(withArguments: nil)
  }
}
