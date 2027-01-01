import Cocoa
import FlutterMacOS

// shortcut: Flutter 3.47's macOS engine reads these Objective-C getters on its project; recheck when upgrading Flutter.
final class RendererProject: FlutterDartProject {
  private let impeller: Bool

  init(impeller: Bool) {
    self.impeller = impeller
    super.init(precompiledDartBundle: nil)
  }

  @objc func enableImpeller() -> Bool { impeller }

  // Flutter looks up ICU in the bundle of the project's runtime class. This subclass lives in Runner,
  // but the character boundaries needed to paint the caret and selection come from FlutterMacOS.
  @objc(ICUDataPath) func icuDataPath() -> String? {
    Bundle(for: FlutterDartProject.self).path(forResource: "icudtl", ofType: "dat")
  }
}

class MainFlutterWindow: NSWindow, NSWindowDelegate {
  private var channel: FlutterMethodChannel?
  private var dartHandlesClose = false
  private var requestingClose = false
  private let themes = ["blue", "green", "violet", "orange", "deepSea", "pink"]
  // The page's top bar is 44 pt; the traffic lights sit centered on it and the bar leaves them this much room.
  private static let titleBarHeight: CGFloat = 44, trafficLightsX: CGFloat = 13, trafficLightsInset: CGFloat = 76

  override func awakeFromNib() {
    let impeller = rendererPreference()
    let project = RendererProject(impeller: impeller)
    project.dartEntrypointArguments = Array(CommandLine.arguments.dropFirst())
      .filter { !$0.hasPrefix("--renderer=") } + [impeller ? "--renderer=impeller" : "--renderer=skia"]
    let controller = FlutterViewController(project: project)
    let windowFrame = frame
    contentViewController = controller
    setFrame(windowFrame, display: true)
    // AppKit restores the last frame under this name and saves every move or resize.
    setFrameAutosaveName("SshairyMainWindow")
    delegate = self
    // The page draws its own top bar under a transparent native title bar (docs/UI.md).
    styleMask.insert(.fullSizeContentView)
    titlebarAppearsTransparent = true
    titleVisibility = .hidden
    titlebarSeparatorStyle = .none
    layoutTrafficLights()

    RegisterGeneratedPlugins(registry: controller)
    let bridge = FlutterMethodChannel(name: "sshairy/window", binaryMessenger: controller.engine.binaryMessenger)
    channel = bridge
    bridge.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { result(FlutterMethodNotImplemented); return }
      self.handle(call, result: result)
    }
    super.awakeFromNib()
  }

  private func rendererPreference() -> Bool {
    if ProcessInfo.processInfo.environment["SSHAIRY_TEST_ISOLATED"] == "1" { return false }
    guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
          let identifier = Bundle.main.bundleIdentifier else { return false }
    let folder = support.appendingPathComponent(identifier)
    // A moved data folder leaves its renderer choice in the pointer file (docs/DATA_DIRECTORY.md §2).
    if let mirrored = renderer(at: folder.appendingPathComponent("data-location.json")) { return mirrored == "impeller" }
    // Skia unless the user chose Impeller (docs/DESIGN.md ADR-11).
    return renderer(at: folder.appendingPathComponent("settings.json")) == "impeller"
  }

  private func renderer(at path: URL) -> String? {
    guard let attributes = try? FileManager.default.attributesOfItem(atPath: path.path),
          let size = attributes[.size] as? NSNumber, size.intValue <= 1_048_576,
          let data = try? Data(contentsOf: path),
          let settings = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
    return settings["renderer"] as? String
  }

  private func windowState() -> [String: Any] {
    // The native traffic lights stay; the Dart bridge must not draw duplicate buttons, only leave room for them.
    // Full screen keeps the room too: the lights return there when the title bar slides in, and the layout holds still.
    return ["maximized": isZoomed, "active": isKeyWindow, "maximizeHovered": false, "customChrome": false,
            "leadingInset": Self.trafficLightsInset]
  }

  /// AppKit lays the buttons out for its own 28 pt title bar; grow their container to the page's bar and center them.
  private func layoutTrafficLights() {
    guard !styleMask.contains(.fullScreen),
          let close = standardWindowButton(.closeButton),
          let minimize = standardWindowButton(.miniaturizeButton),
          let zoom = standardWindowButton(.zoomButton),
          let container = close.superview?.superview else { return }
    let height = Self.titleBarHeight
    var bounds = container.frame
    bounds.size.height = height
    bounds.origin.y = frame.height - height
    container.frame = bounds
    let spacing = minimize.frame.minX - close.frame.minX
    for (index, button) in [close, minimize, zoom].enumerated() {
      button.setFrameOrigin(NSPoint(x: Self.trafficLightsX + CGFloat(index) * spacing,
                                    y: (height - button.frame.height) / 2))
    }
  }

  private func notifyState() {
    if dartHandlesClose { channel?.invokeMethod("state", arguments: windowState()) }
  }

  private var menuTitles: [String: String] = [:]

  private func updateMenuTitles(_ menu: NSMenu?) {
    guard let menu = menu else { return }
    for item in menu.items {
      if let id = item.identifier?.rawValue {
        let key = id == "macMenuEnterFullScreen" && styleMask.contains(.fullScreen)
          ? "macMenuExitFullScreen" : id
        if let title = menuTitles[key] {
          item.title = title
          item.submenu?.title = title
        }
      }
      // Traverse the untitled application root, but leave system services alone.
      if item.submenu !== NSApp.servicesMenu { updateMenuTitles(item.submenu) }
    }
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "initialize":
      dartHandlesClose = true
      result(windowState())
    case "menuTitles":
      if let titles = call.arguments as? [String: String] {
        menuTitles = titles
        updateMenuTitles(NSApp.mainMenu)
      }
      result(nil)
    case "fonts":
      let manager = NSFontManager.shared
      let families = Set(manager.availableFontFamilies).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
      result(families.map { family -> [Any] in
        let font = manager.font(withFamily: family, traits: [], weight: 5, size: 12)
        return [family, font?.fontDescriptor.symbolicTraits.contains(.monoSpace) ?? false]
      })
    case "clipboardFiles":
      clipboardFiles(result)
    case "brandIcon":
      guard let args = call.arguments as? [String: Any], let theme = args["theme"] as? String,
            let dark = args["dark"] as? Bool, themes.contains(theme) else {
        result(FlutterError(code: "invalid_icon", message: "Expected a known theme and a dark flag", details: nil))
        return
      }
      guard let icon = brandIcon(theme: theme, dark: dark) else {
        result(FlutterError(code: "icon_unavailable", message: "The window icon could not be loaded", details: nil))
        return
      }
      NSApp.applicationIconImage = icon
      miniwindowImage = icon
      result(nil)
    case "minimize":
      miniaturize(nil)
      result(nil)
    case "toggleMaximize":
      zoom(nil)
      result(nil)
    case "drag":
      if let event = NSApp.currentEvent, event.type == .leftMouseDown || event.type == .leftMouseDragged {
        performDrag(with: event)
      }
      result(nil)
    case "hide":
      orderOut(nil)
      result(nil)
    case "show":
      if isMiniaturized { deminiaturize(nil) }
      makeKeyAndOrderFront(nil)
      NSApp.activate(ignoringOtherApps: true)
      result(nil)
    case "alwaysOnTop":
      level = (call.arguments as? Bool) == true ? .floating : .normal
      result(nil)
    case "systemMenu":
      // Reuse the application's native Window menu rather than inventing a second set of window actions.
      if let menu = NSApp.windowsMenu, let view = contentView,
         let event = NSEvent.mouseEvent(with: .rightMouseDown, location: mouseLocationOutsideOfEventStream,
                                        modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0) {
        NSMenu.popUpContextMenu(menu, with: event, for: view)
      }
      result(nil)
    case "maximizeRect":
      result(nil) // Windows Snap hit testing has no equivalent in the native macOS frame.
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func clipboardFiles(_ result: FlutterResult) {
    let board = NSPasteboard.general
    let count = board.pasteboardItems?.filter { $0.types.contains(.fileURL) }.count ?? 0
    guard count <= 64 else {
      result(FlutterError(code: "attachmentTooMany", message: "Too many attachments", details: nil))
      return
    }
    let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    guard urls.count <= 64 else {
      result(FlutterError(code: "attachmentTooMany", message: "Too many attachments", details: nil))
      return
    }
    var files: [String] = []
    for url in urls {
      guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost",
            !url.path.isEmpty, url.path.utf16.count <= 32767, !url.path.contains("\0") else {
        result(FlutterError(code: "attachmentUnreadable", message: "Invalid file clipboard entry", details: nil))
        return
      }
      files.append(url.path)
    }
    result(files)
  }

  /// The theme's app icon from the asset catalog: Windows' artwork on Apple's icon grid (tool/import_brand.py).
  private func brandIcon(theme: String, dark: Bool) -> NSImage? {
    guard themes.contains(theme) else { return nil }
    return NSImage(named: "brand-\(theme)-\(dark ? "dark" : "light")")
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    guard dartHandlesClose, let channel = channel else { return true }
    if !requestingClose {
      requestingClose = true
      channel.invokeMethod("closeRequested", arguments: nil) { [weak self] _ in self?.requestingClose = false }
    }
    return false
  }

  func windowDidResize(_ notification: Notification) {
    layoutTrafficLights()
    notifyState()
  }
  func windowDidEnterFullScreen(_ notification: Notification) { updateMenuTitles(NSApp.mainMenu) }
  func windowDidExitFullScreen(_ notification: Notification) {
    layoutTrafficLights()
    updateMenuTitles(NSApp.mainMenu)
  }
  func windowDidBecomeKey(_ notification: Notification) {
    layoutTrafficLights()
    notifyState()
  }
  func windowDidResignKey(_ notification: Notification) { notifyState() }
  func windowDidMiniaturize(_ notification: Notification) { notifyState() }
  func windowDidDeminiaturize(_ notification: Notification) { notifyState() }
}
