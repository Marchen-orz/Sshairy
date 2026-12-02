import Flutter
import LocalAuthentication
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "SshairyMobilePlatform") {
      MobilePlatformPlugin.register(with: registrar)
    }
  }
}

/// iOS side of `dev.sshairy.sshairy/mobile_platform` (docs/MOBILE.md §2). Update, shared storage and all-files
/// methods are Android only and answer not implemented here.
final class MobilePlatformPlugin: NSObject, FlutterPlugin {
  private var keepAlive = false
  private var backgroundTask = UIBackgroundTaskIdentifier.invalid

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(name: "dev.sshairy.sshairy/mobile_platform", binaryMessenger: registrar.messenger())
    let instance = MobilePlatformPlugin()
    registrar.addMethodCallDelegate(instance, channel: channel)
    let center = NotificationCenter.default
    center.addObserver(instance, selector: #selector(didEnterBackground),
                       name: UIApplication.didEnterBackgroundNotification, object: nil)
    center.addObserver(instance, selector: #selector(endBackgroundTask),
                       name: UIApplication.willEnterForegroundNotification, object: nil)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "openUrl":
      guard let text = args["url"] as? String, let url = URL(string: text),
            ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host?.isEmpty == false else {
        result(false)
        return
      }
      UIApplication.shared.open(url) { result($0) }
    case "setKeepScreenOn":
      UIApplication.shared.isIdleTimerDisabled = args["on"] as? Bool ?? false
      result(nil)
    case "startKeepAlive":
      keepAlive = true
      if UIApplication.shared.applicationState == .background { didEnterBackground() }
      result(true)
    case "stopKeepAlive":
      keepAlive = false
      endBackgroundTask()
      result(nil)
    case "requestNotificationPermission":
      // Keep-alive on iOS shows no notification, so there is nothing to ask for.
      result(true)
    case "canAuthenticateBiometric":
      result(LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil))
    case "authenticateBiometric":
      let title = args["title"] as? String ?? ""
      LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: title.isEmpty ? " " : title) { ok, _ in
        DispatchQueue.main.async { result(ok) }
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// iOS has no foreground service; the most it grants is a short, system-timed stretch after leaving the app.
  @objc private func didEnterBackground() {
    guard keepAlive, backgroundTask == .invalid else { return }
    backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "sshairy.sessions") { [weak self] in
      self?.endBackgroundTask()
    }
  }

  @objc private func endBackgroundTask() {
    guard backgroundTask != .invalid else { return }
    UIApplication.shared.endBackgroundTask(backgroundTask)
    backgroundTask = .invalid
  }
}
