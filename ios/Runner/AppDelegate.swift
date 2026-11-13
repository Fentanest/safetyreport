import Flutter
import UIKit
import Darwin

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private static let communityAuthChannel = "com.fentanest.mysafetyreport/community_auth"
  private static let communityAuthScheme = "com.fentanest.mysafetyreport"
  private static let communityAuthHost = "auth"
  private static let communityAuthPath = "/callback"

  /// Dart 가 `takePendingLink`·`getInitialLink` 를 부르기 전에 도착한 링크 보관함.
  private var pendingCommunityAuthLink: String?
  private var communityAuthChannelRef: FlutterMethodChannel?
  private var permissionsChannelRef: FlutterMethodChannel?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // 콜드 스타트 딥링크: Android 의 보관함과 같은 역할. Dart 가 준비되면 `getInitialLink` 로 가져간다.
    if let url = launchOptions?[.url] as? URL, Self.isCommunityAuthLink(url) {
      pendingCommunityAuthLink = url.absoluteString
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "OfficialIosConnectionPlugin") {
      OfficialIosConnectionPlugin.register(with: registrar)
    }
    let messenger = engineBridge.applicationRegistrar.messenger()
    let permissions = FlutterMethodChannel(
      name: "com.fentanest.mysafetyreport/permissions", binaryMessenger: messenger)
    permissionsChannelRef = permissions
    permissions.setMethodCallHandler { call, result in
      if call.method == "getDeviceModel" {
        result(Self.supportDeviceInfo())
      } else {
        result(FlutterMethodNotImplemented)
      }
    }

    let channel = FlutterMethodChannel(
      name: Self.communityAuthChannel,
      binaryMessenger: messenger
    )
    communityAuthChannelRef = channel
    channel.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "takePendingLink", "getInitialLink":
        let link = self?.pendingCommunityAuthLink
        self?.pendingCommunityAuthLink = nil
        result(link)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  override func application(
    _ app: UIApplication,
    open url: URL,
    options: [UIApplication.OpenURLOptionsKey: Any] = [:]
  ) -> Bool {
    // Android `MainActivity.captureCommunityAuthLink` 와 같은 판정: scheme/host/path 정확히 일치만 받는다.
    if captureCommunityAuthLink(url) { return true }
    return super.application(app, open: url, options: options)
  }

  /// Scene and application lifecycle share one destructive-read inbox.
  @discardableResult
  func captureCommunityAuthLink(_ url: URL) -> Bool {
    guard Self.isCommunityAuthLink(url) else { return false }
    pendingCommunityAuthLink = url.absoluteString
    communityAuthChannelRef?.invokeMethod("onCommunityAuthLink", arguments: nil)
    return true
  }

  /// Public support forms receive OS version and hardware model only.
  /// Never query the user's device name or any device/account identifier.
  static func supportDeviceInfo() -> [String: String] {
    var info = ["release": UIDevice.current.systemVersion]
    #if targetEnvironment(simulator)
    // uname on Simulator describes the Mac CPU, not the simulated iPhone/iPad.
    if let model = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"],
       model.hasPrefix("iPhone") || model.hasPrefix("iPad") {
      info["model"] = model
    }
    #else
    var hardware = utsname()
    if uname(&hardware) == 0 {
      let model = withUnsafeBytes(of: &hardware.machine) { raw in
        String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
      }
      if !model.isEmpty { info["model"] = model }
    }
    #endif
    return info
  }

  static func isCommunityAuthLink(_ url: URL) -> Bool {
    return url.absoluteString.utf8.count <= 4096
      && url.user == nil && url.password == nil && url.port == nil
      && url.scheme == communityAuthScheme
      && url.host == communityAuthHost
      && url.path == communityAuthPath
  }
}
