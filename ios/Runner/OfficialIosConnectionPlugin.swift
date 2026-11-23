import Flutter
import Foundation
import Security
import UIKit
import WebKit

/// Main-engine-only, foreground read transport. No URL/credentials enter diagnostics.
final class OfficialIosConnectionPlugin: NSObject, FlutterPlugin, FlutterStreamHandler, URLSessionDataDelegate {
  static let channelName = "com.fentanest.mysafetyreport/official_ios"
  static let deviceService = "com.fentanest.mysafetyreport.official-device"
  static let deviceAccount = "device-id-v1"
  private var sink: FlutterEventSink?
  private var webView: WKWebView?
  private var preparing = false
  private var profileWaiters: [FlutterResult] = []
  private var observer: NSObjectProtocol?
  private var detached = false
  #if DEBUG
  var configurationForTest: URLSessionConfiguration?
  var engineDetachedForTest: Bool { detached }
  #endif
  private lazy var session: URLSession = {
    #if DEBUG
    let c = configurationForTest ?? URLSessionConfiguration.ephemeral
    #else
    let c = URLSessionConfiguration.ephemeral
    #endif
    c.httpCookieStorage = nil
    c.httpShouldSetCookies = false
    c.urlCache = nil
    c.urlCredentialStorage = nil
    // Dart owns deadlines (10 seconds to 5 minutes). One day is a defensive OS ceiling,
    // not a competing product deadline; .timedOut maps to the same typed timeout.
    c.timeoutIntervalForRequest = 86400
    c.timeoutIntervalForResource = 86400
    return URLSession(configuration: c, delegate: self, delegateQueue: .main)
  }()
  private final class Pending {
    let id: Int64
    let task: URLSessionDataTask
    let limit: Int
    var received = 0
    var queue: [Data] = []
    var buffered = 0
    var inFlight = false
    var suspended = false
    var headers = false
    var completed = false
    var failure: String?
    var waiters: [FlutterResult] = []
    init(_ id: Int64, _ task: URLSessionDataTask, _ limit: Int) {
      self.id = id; self.task = task; self.limit = limit
    }
  }
  private var tasks: [Int64: Pending] = [:]
  private var byTask: [Int: Int64] = [:]
  private let bufferLimit = 256 * 1024

  static func register(with registrar: FlutterPluginRegistrar) {
    let plugin = OfficialIosConnectionPlugin()
    let channel = FlutterMethodChannel(name: channelName, binaryMessenger: registrar.messenger())
    registrar.addMethodCallDelegate(plugin, channel: channel)
    // Flutter delivers detachFromEngine only to published plugin instances.
    registrar.publish(plugin)
    FlutterEventChannel(name: channelName + "/events", binaryMessenger: registrar.messenger()).setStreamHandler(plugin)
  }

  override init() {
    super.init()
    observer = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
      self?.cancelAll("interrupted")
    }
  }

  func detachFromEngine(for registrar: FlutterPluginRegistrar) {
    detached = true
    cancelAll("engine_unavailable")
    session.invalidateAndCancel()
    if let observer { NotificationCenter.default.removeObserver(observer) }
    for waiter in profileWaiters { waiter(Self.error("engine_unavailable")) }
    profileWaiters.removeAll(); webView = nil
  }

  private static func error(_ code: String) -> FlutterError {
    FlutterError(code: code, message: nil, details: nil)
  }
  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    guard sink == nil, !detached else { return Self.error("engine_unavailable") }
    sink = events
    events(["event": "ready"])
    return nil
  }
  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    cancelAll("engine_unavailable")
    sink = nil
    return nil
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    #if !DEBUG
    result(Self.error("not_enabled"))
    return
    #else
    guard !detached else { result(Self.error("engine_unavailable")); return }
    let a = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "prepare": prepare(result)
    case "start":
      guard UIDevice.current.userInterfaceIdiom == .phone else { result(Self.error("ipad_pending")); return }
      guard sink != nil, UIApplication.shared.applicationState == .active else {
        result(Self.error("engine_unavailable")); return
      }
      guard let id = a["id"] as? Int64, tasks[id] == nil,
        let raw = a["url"] as? String, let url = URL(string: raw),
        url.scheme == "https", url.user == nil, url.password == nil,
        let method = a["method"] as? String, ["GET", "POST"].contains(method),
        let headers = a["headers"] as? [String: String], let limit = a["limit"] as? Int, limit > 0 else {
        result(Self.error("invalid_request")); return
      }
      var request = URLRequest(url: url)
      request.httpMethod = method
      request.httpShouldHandleCookies = false
      for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
      if let body = a["body"] as? FlutterStandardTypedData, !body.data.isEmpty { request.httpBody = body.data }
      let task = session.dataTask(with: request)
      let p = Pending(id, task, limit)
      tasks[id] = p; byTask[task.taskIdentifier] = id
      result(nil)
      task.resume()
    case "ack":
      if let id = a["id"] as? Int64, let p = tasks[id], p.inFlight {
        p.inFlight = false
        if !p.queue.isEmpty { p.buffered -= p.queue.removeFirst().count }
        pump(p)
      }
      result(nil)
    case "cancel":
      guard let id = a["id"] as? Int64, let p = tasks[id] else { result(nil); return }
      p.waiters.append(result)
      cancel(p, (a["reason"] as? String) == "timeout" ? "timeout" : "cancelled")
    default: result(FlutterMethodNotImplemented)
    }
    #endif
  }

  private func cancel(_ p: Pending, _ reason: String) {
    if p.failure == nil { p.failure = reason }
    p.queue.removeAll(); p.buffered = 0; p.inFlight = false
    p.task.cancel()
    // A suspended task must be balanced so didCompleteWithError can be delivered.
    if p.suspended { p.suspended = false; p.task.resume() }
    if p.completed { finish(p) }
  }
  private func cancelAll(_ reason: String) {
    for p in Array(tasks.values) { cancel(p, reason) }
  }
  private func pending(_ task: URLSessionTask) -> Pending? {
    guard let id = byTask[task.taskIdentifier] else { return nil }
    return tasks[id]
  }
  private func pump(_ p: Pending) {
    guard p.failure == nil else { if p.completed { finish(p) }; return }
    if !p.inFlight, let chunk = p.queue.first {
      p.inFlight = true
      sink?(["id": p.id, "event": "data", "data": FlutterStandardTypedData(bytes: chunk)])
    }
    if p.queue.isEmpty {
      if p.completed { finish(p) }
      else if p.suspended { p.suspended = false; p.task.resume() }
    }
  }
  private func finish(_ p: Pending) {
    guard tasks.removeValue(forKey: p.id) != nil else { return }
    byTask.removeValue(forKey: p.task.taskIdentifier)
    sink?(["id": p.id, "event": "done", "code": p.failure ?? "ok"])
    for waiter in p.waiters { waiter(nil) }
    p.waiters.removeAll()
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
    completionHandler(nil)
  }
  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
    guard let p = pending(dataTask), let response = response as? HTTPURLResponse, !p.headers, p.failure == nil else {
      completionHandler(.cancel); return
    }
    p.headers = true
    var headers: [String: String] = [:]
    for (key, value) in response.allHeaderFields { headers[String(describing: key).lowercased()] = String(describing: value) }
    let encoded = !(headers["content-encoding"] ?? "identity").lowercased().elementsEqual("identity")
    sink?(["id": p.id, "event": "headers", "status": response.statusCode,
      "headers": headers, "length": encoded ? -1 : response.expectedContentLength])
    completionHandler(.allow)
  }
  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    guard let p = pending(dataTask), p.failure == nil else { return }
    guard p.headers, p.received <= p.limit - data.count else { cancel(p, "body_limit"); return }
    p.received += data.count
    // Foundation may coalesce a large callback. Offer each bounded chunk before
    // admitting the next one: the bound is bytes still awaiting consumer ACK,
    // not all bytes in the OS callback before the consumer has had a chance.
    if !p.suspended { p.suspended = true; p.task.suspend() }
    for offset in stride(from: 0, to: data.count, by: 32768) {
      let chunk = data.subdata(in: offset..<min(offset + 32768, data.count))
      guard p.buffered <= bufferLimit - chunk.count else { cancel(p, "buffer_limit"); return }
      p.buffered += chunk.count
      p.queue.append(chunk)
      pump(p)
      if p.failure != nil { return }
    }
  }
  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    guard let p = pending(task) else { return }
    p.completed = true
    if p.failure == nil, let error { p.failure = Self.classify(error as NSError) }
    if p.failure == nil, !p.headers { p.failure = "protocol_error" }
    pump(p)
  }
  static func classify(_ error: NSError) -> String {
    guard error.domain == NSURLErrorDomain else { return "unclassified" }
    switch error.code {
    case NSURLErrorTimedOut: return "timeout"
    case NSURLErrorCancelled: return "cancelled"
    case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost,
         NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: return "network"
    case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted,
         NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateHasUnknownRoot,
         NSURLErrorServerCertificateNotYetValid, NSURLErrorClientCertificateRejected,
         NSURLErrorClientCertificateRequired: return "tls"
    case NSURLErrorCannotDecodeContentData, NSURLErrorCannotDecodeRawData,
         NSURLErrorBadServerResponse: return "protocol_error"
    default: return "unclassified"
    }
  }

  private struct NativeFailure: Error { let code: String }

  static func deviceID() throws -> String {
    let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: deviceService, kSecAttrAccount as String: deviceAccount,
      kSecAttrSynchronizable as String: false]
    func read() throws -> String? {
      var q = query; q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
      var value: CFTypeRef?
      let status = SecItemCopyMatching(q as CFDictionary, &value)
      if status == errSecItemNotFound { return nil }
      guard status == errSecSuccess, let bytes = value as? Data,
        let text = String(data: bytes, encoding: .utf8), UUID(uuidString: text)?.uuidString == text else {
        throw NativeFailure(code: status == errSecInteractionNotAllowed ? "locked" : "identity_storage")
      }
      return text
    }
    if let existing = try read() { return existing }
    let value = UUID().uuidString
    var add = query
    add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    add[kSecValueData as String] = value.data(using: .utf8)!
    let status = SecItemAdd(add as CFDictionary, nil)
    if status == errSecSuccess { return value }
    if status == errSecDuplicateItem, let winner = try read() { return winner }
    throw NativeFailure(code: "identity_storage")
  }
  private func prepare(_ result: @escaping FlutterResult) {
    guard UIDevice.current.userInterfaceIdiom == .phone else { result(Self.error("ipad_pending")); return }
    profileWaiters.append(result)
    if preparing { return }
    preparing = true
    let config = WKWebViewConfiguration(); config.websiteDataStore = .nonPersistent()
    let view = WKWebView(frame: .zero, configuration: config)
    webView = view
    view.evaluateJavaScript("navigator.userAgent") { [weak self] value, error in
      guard let self else { return }
      defer { self.preparing = false; self.webView = nil; self.profileWaiters.removeAll() }
      do {
        guard !self.detached, UIApplication.shared.applicationState == .active, error == nil, let ua = value as? String, !ua.isEmpty,
          let cf = Bundle(identifier: "com.apple.CFNetwork")?.infoDictionary?["CFBundleVersion"] as? String,
          !cf.isEmpty else { throw NativeFailure(code: "profile_unavailable") }
        var info = utsname(); guard uname(&info) == 0 else { throw NativeFailure(code: "profile_unavailable") }
        let releaseSize = MemoryLayout.size(ofValue: info.release)
        let darwin = withUnsafePointer(to: &info.release) {
          $0.withMemoryRebound(to: CChar.self, capacity: releaseSize) { String(cString: $0) }
        }
        let profile: [String: String] = ["portalUA": ua, "cfNetwork": cf, "darwin": darwin,
          "systemVersion": UIDevice.current.systemVersion, "deviceModel": "iPhone", "deviceID": try Self.deviceID()]
        for waiter in self.profileWaiters { waiter(profile) }
      } catch let failure as NativeFailure { for waiter in self.profileWaiters { waiter(Self.error(failure.code)) } }
      catch { for waiter in self.profileWaiters { waiter(Self.error("profile_unavailable")) } }
    }
  }
}
