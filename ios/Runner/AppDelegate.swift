import AVFoundation
import Flutter
import GameController
import UIKit
import UniformTypeIdentifiers
import WebKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var gamepads: Gamepads?
  private var backupFiles: BackupFilesChannel?
  private var aidokuWebView: AidokuWebViewChannel?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // The player: a playback session (activated by the player when it starts),
    // and multichannel content so AirPods can offer Spatial Audio on 5.1/7.1.
    do {
      try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)  // same as upstream
      try AVAudioSession.sharedInstance().setSupportsMultichannelContent(true)
    } catch {
      MpvLog.error("Failed to configure the audio session: \(error)")
    }
    application.beginReceivingRemoteControlEvents()
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    // The mpv player (Runner/MpvPlayer): video + PiP, and two audio-only cores
    // (music, audiobooks).
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "MpvPlayerPlugin") {
      MpvPlayerPlugin.register(with: registrar)
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "MpvAudioPlayerPlugin") {
      MpvAudioPlayerPlugin.register(with: registrar)
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "MpvAudio2PlayerPlugin") {
      MpvAudioPlayerPlugin.registerSecondary(with: registrar)
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "MpvAudioListenerPlugin") {
      MpvAudioPlayerPlugin.registerListener(with: registrar)
    }
    // VyseTV: music and audiobooks on the lock screen and in Control Center (NowPlayingCenter)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "VyseNowPlaying") {
      NowPlayingCenter.register(with: registrar)
    }
    // VyseTV: game controllers (lib/dpad/gamepad.dart), read once the app turns them on
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "VyseGamepads") {
      gamepads = Gamepads(messenger: registrar.messenger())
    }
    // VyseTV: Mihon / Tachiyomi backup import & export through the iOS Files picker
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "VyseBackupFiles") {
      backupFiles = BackupFilesChannel(messenger: registrar.messenger())
    }
    // VyseTV: native WKWebView sheet for Aidoku extension verification / cookies
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "VyseAidokuWebView") {
      aidokuWebView = AidokuWebViewChannel(messenger: registrar.messenger())
    }
  }
}

/// Game controllers for lib/dpad/gamepad.dart, on the vyse/gamepad channel. Apple's GameController
/// reads every kind iOS knows (Xbox, PlayStation, Switch Pro and the made-for-iPhone ones), each
/// with the same named buttons where an Xbox controller has them. Only while Settings has
/// controllers on and the app is in front: when it stops being, the app lets go of everything held.
final class Gamepads {
  private let channel: FlutterMethodChannel
  private var on = false
  private var watching: [NSObjectProtocol] = []
  private var stickX: Float = 0
  private var stickY: Float = 0

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "vyse/gamepad", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "enable" else {
        result(FlutterMethodNotImplemented)
        return
      }
      self?.setOn(call.arguments as? Bool ?? false)
      result(nil)
    }
  }

  private func setOn(_ value: Bool) {
    guard value != on else { return }
    on = value
    let center = NotificationCenter.default
    if value {
      watching = [
        center.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] note in
          guard let self, let controller = note.object as? GCController else { return }
          self.bind(controller)
          self.reportConnected()
        },
        center.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] _ in
          // (whatever the gone controller held must not stay held)
          self?.letGo()
          self?.reportConnected()
        },
        center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
          self?.letGo()
        },
      ]
      GCController.controllers().forEach { bind($0) }
      reportConnected()
    } else {
      watching.forEach { center.removeObserver($0) }
      watching = []
      GCController.controllers().forEach { unbind($0) }
      stickX = 0
      stickY = 0
    }
  }

  private var inFront: Bool { UIApplication.shared.applicationState == .active }

  private func bind(_ controller: GCController) {
    guard let pad = controller.extendedGamepad else { return }
    func send(_ input: GCControllerButtonInput?, _ name: String) {
      input?.pressedChangedHandler = { [weak self] _, _, pressed in self?.button(name, pressed) }
    }
    send(pad.dpad.up, "up")
    send(pad.dpad.down, "down")
    send(pad.dpad.left, "left")
    send(pad.dpad.right, "right")
    send(pad.buttonA, "a")
    send(pad.buttonB, "b")
    send(pad.buttonX, "x")
    send(pad.buttonY, "y")
    send(pad.leftShoulder, "lb")
    send(pad.rightShoulder, "rb")
    send(pad.leftTrigger, "lt")
    send(pad.rightTrigger, "rt")
    send(pad.buttonMenu, "start")
    send(pad.buttonOptions, "select")
    pad.leftThumbstick.valueChangedHandler = { [weak self] _, x, y in self?.stick(x, y) }
  }

  private func unbind(_ controller: GCController) {
    guard let pad = controller.extendedGamepad else { return }
    let buttons: [GCControllerButtonInput?] = [
      pad.dpad.up, pad.dpad.down, pad.dpad.left, pad.dpad.right, pad.buttonA, pad.buttonB, pad.buttonX, pad.buttonY,
      pad.leftShoulder, pad.rightShoulder, pad.leftTrigger, pad.rightTrigger, pad.buttonMenu, pad.buttonOptions,
    ]
    buttons.forEach { $0?.pressedChangedHandler = nil }
    pad.leftThumbstick.valueChangedHandler = nil
  }

  private func button(_ name: String, _ down: Bool) {
    guard on, inFront else { return }
    channel.invokeMethod("button", arguments: ["name": name, "down": down])
  }

  // the stick once it has moved a little from where it was last sent (its y goes up, as the
  // app's does)
  private func stick(_ x: Float, _ y: Float) {
    guard on, inFront, abs(x - stickX) > 0.02 || abs(y - stickY) > 0.02 else { return }
    stickX = x
    stickY = y
    channel.invokeMethod("stick", arguments: ["x": Double(x), "y": Double(y)])
  }

  private func letGo() {
    stickX = 0
    stickY = 0
    channel.invokeMethod("reset", arguments: nil)
  }

  private func reportConnected() {
    let first = GCController.controllers().first { $0.extendedGamepad != nil }
    channel.invokeMethod("connected", arguments: first.map { $0.vendorName ?? "Game controller" })
  }
}

/// Picks and exports backup files via the iOS Files app (`vyse/files`).
final class BackupFilesChannel: NSObject, UIDocumentPickerDelegate {
  private let channel: FlutterMethodChannel
  private var pendingResult: FlutterResult?
  private var isSaving = false
  private var tempExportUrl: URL?

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "vyse/files", binaryMessenger: messenger)
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
  }

  private func topViewController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let keyWindow = scenes.flatMap { $0.windows }.first { $0.isKeyWindow }
    var top = keyWindow?.rootViewController
    while let presented = top?.presentedViewController {
      top = presented
    }
    return top
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard let presenter = topViewController() else {
      result(FlutterError(code: "UNAVAILABLE", message: "No active screen to present Files picker.", details: nil))
      return
    }
    switch call.method {
    case "pickFile":
      pendingResult?(nil)
      pendingResult = result
      isSaving = false
      let picker: UIDocumentPickerViewController
      if #available(iOS 14.0, *) {
        picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.item], asCopy: true)
      } else {
        picker = UIDocumentPickerViewController(documentTypes: ["public.item"], in: .import)
      }
      picker.delegate = self
      picker.allowsMultipleSelection = false
      presenter.present(picker, animated: true)

    case "saveFile":
      guard let args = call.arguments as? [String: Any],
            let name = args["name"] as? String,
            let typed = args["bytes"] as? FlutterStandardTypedData else {
        result(FlutterError(code: "BAD_ARGS", message: "Missing name or bytes.", details: nil))
        return
      }
      let tempUrl = FileManager.default.temporaryDirectory.appendingPathComponent(name)
      do {
        try typed.data.write(to: tempUrl, options: .atomic)
      } catch {
        result(FlutterError(code: "WRITE_FAILED", message: error.localizedDescription, details: nil))
        return
      }
      pendingResult?(nil)
      pendingResult = result
      isSaving = true
      tempExportUrl = tempUrl
      let picker: UIDocumentPickerViewController
      if #available(iOS 14.0, *) {
        picker = UIDocumentPickerViewController(forExporting: [tempUrl], asCopy: true)
      } else {
        picker = UIDocumentPickerViewController(url: tempUrl, in: .exportToService)
      }
      picker.delegate = self
      presenter.present(picker, animated: true)

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func cleanupTemp() {
    if let url = tempExportUrl {
      try? FileManager.default.removeItem(at: url)
      tempExportUrl = nil
    }
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    let reply = pendingResult
    pendingResult = nil
    cleanupTemp()
    reply?(nil)
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    let reply = pendingResult
    pendingResult = nil
    guard let url = urls.first else {
      cleanupTemp()
      reply?(nil)
      return
    }
    if isSaving {
      cleanupTemp()
      reply?(url.lastPathComponent)
      return
    }
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    do {
      let data = try Data(contentsOf: url)
      reply?(["name": url.lastPathComponent, "bytes": FlutterStandardTypedData(bytes: data)])
    } catch {
      reply?(FlutterError(code: "READ_FAILED", message: error.localizedDescription, details: nil))
    }
  }
}

/// Interactive WKWebView modal on the `vyse/webview` channel so the user can complete
/// Cloudflare browser checks or site logins and return the resulting cookies + User-Agent.
final class AidokuWebViewChannel: NSObject {
  private let channel: FlutterMethodChannel

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "vyse/webview", binaryMessenger: messenger)
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
  }

  private func topViewController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let window = scenes.flatMap { $0.windows }.first { $0.isKeyWindow } ?? scenes.first?.windows.first
    var vc = window?.rootViewController
    while let presented = vc?.presentedViewController {
      vc = presented
    }
    return vc
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard call.method == "openAndCapture",
          let args = call.arguments as? [String: Any],
          let urlStr = args["url"] as? String,
          let url = URL(string: urlStr) else {
      result(FlutterMethodNotImplemented)
      return
    }
    DispatchQueue.main.async {
      guard let presenter = self.topViewController() else {
        result(nil)
        return
      }
      let controller = AidokuWebViewController(url: url, onComplete: result)
      let nav = UINavigationController(rootViewController: controller)
      nav.modalPresentationStyle = .pageSheet
      presenter.present(nav, animated: true)
    }
  }
}

private final class AidokuWebViewController: UIViewController {
  private let initialUrl: URL
  private var onComplete: FlutterResult?
  private var webView: WKWebView!

  init(url: URL, onComplete: @escaping FlutterResult) {
    self.initialUrl = url
    self.onComplete = onComplete
    super.init(nibName: nil, bundle: nil)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func viewDidLoad() {
    super.viewDidLoad()
    title = initialUrl.host ?? "Verify"
    view.backgroundColor = .systemBackground

    let config = WKWebViewConfiguration()
    config.websiteDataStore = .default()
    webView = WKWebView(frame: view.bounds, configuration: config)
    webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    view.addSubview(webView)

    navigationItem.leftBarButtonItem = UIBarButtonItem(
      barButtonSystemItem: .cancel,
      target: self,
      action: #selector(didCancel)
    )
    navigationItem.rightBarButtonItem = UIBarButtonItem(
      title: "Done",
      style: .done,
      target: self,
      action: #selector(didFinish)
    )
    webView.load(URLRequest(url: initialUrl))
  }

  @objc private func didCancel() {
    let cb = onComplete
    onComplete = nil
    dismiss(animated: true) { cb?(nil) }
  }

  @objc private func didFinish() {
    let cb = onComplete
    onComplete = nil
    let currentUrl = webView.url ?? initialUrl
    let targetHost = (currentUrl.host ?? initialUrl.host ?? "").lowercased()
    webView.evaluateJavaScript("navigator.userAgent") { [weak self] uaVal, _ in
      let ua = (uaVal as? String) ?? ""
      WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
        let matched = cookies.filter { c in
          let dom = c.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
          return !dom.isEmpty && (targetHost == dom || targetHost.hasSuffix(".\(dom)"))
        }
        let cookieStr = matched.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
        DispatchQueue.main.async {
          self?.dismiss(animated: true) {
            cb?([
              "cookies": cookieStr,
              "userAgent": ua,
              "url": currentUrl.absoluteString,
            ])
          }
        }
      }
    }
  }
}
