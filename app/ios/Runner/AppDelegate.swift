import AVFoundation
import Flutter
import UIKit
import WebKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private static let platformChannel = "dev.ovp/platform_adapter"
  private static let allowedSchemes: Set<String> = [
    "http", "https", "magnet", "ed2k", "rtsp", "rtmp",
  ]

  // Prevent ld64 dead-stripping of staticlib C ABI symbols looked up via
  // Dart `DynamicLibrary.process()`.
  nonisolated(unsafe) private static var retainedSymbols: [UnsafeRawPointer] = []

  @inline(never)
  private static func retainOvpFfiSymbols() -> [UnsafeRawPointer] {
    return [
      unsafeBitCast(
        ovp_ping as @convention(c) () -> UnsafeMutablePointer<CChar>?,
        to: UnsafeRawPointer.self
      ),
      unsafeBitCast(
        ovp_host_open as @convention(c) (UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?,
        to: UnsafeRawPointer.self
      ),
      unsafeBitCast(
        ovp_host_dispatch
          as @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?,
        to: UnsafeRawPointer.self
      ),
      unsafeBitCast(
        ovp_free_string as @convention(c) (UnsafeMutablePointer<CChar>?) -> Void,
        to: UnsafeRawPointer.self
      ),
    ]
  }

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    Self.retainedSymbols = Self.retainOvpFfiSymbols()
    configureAudioSession()
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  private func configureAudioSession() {
    do {
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(.playback, mode: .moviePlayback, options: [])
      try session.setActive(true)
    } catch {
      NSLog("[OVP] AVAudioSession config error: \(error)")
    }
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    guard let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "OvpPlatformAdapter") else {
      return
    }
    let channel = FlutterMethodChannel(
      name: Self.platformChannel,
      binaryMessenger: registrar.messenger()
    )
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handlePlatformCall(call, result: result)
    }
  }

  private func handlePlatformCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "isTvDevice":
      result(false)
    case "openExternalUrl":
      let args = call.arguments as? [String: Any]
      handleOpenExternalUrl(args?["url"] as? String, result: result)
    case "openIsolatedWebLogin":
      let args = call.arguments as? [String: Any]
      handleIsolatedWebLogin(
        url: args?["url"] as? String,
        title: args?["title"] as? String,
        urlPrefix: args?["urlPrefix"] as? String,
        cookieNames: (args?["cookieNames"] as? [String]) ?? [],
        result: result
      )
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func handleOpenExternalUrl(_ rawUrlArg: String?, result: @escaping FlutterResult) {
    let trimmed = rawUrlArg?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard
      let uri = URL(string: trimmed),
      let scheme = uri.scheme?.lowercased(),
      Self.allowedSchemes.contains(scheme)
    else {
      result(
        FlutterError(
          code: "INVALID_SCHEME",
          message: "Disallowed URL scheme",
          details: nil
        )
      )
      return
    }
    DispatchQueue.main.async {
      UIApplication.shared.open(uri, options: [:]) { ok in
        result(ok)
      }
    }
  }

  private func handleIsolatedWebLogin(
    url: String?,
    title: String?,
    urlPrefix: String?,
    cookieNames: [String],
    result: @escaping FlutterResult
  ) {
    let trimmed = url?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard
      let targetUrl = URL(string: trimmed),
      targetUrl.scheme?.lowercased() == "https"
    else {
      result(
        FlutterError(
          code: "INVALID_URL",
          message: "Web login requires an HTTPS URL",
          details: nil
        )
      )
      return
    }

    DispatchQueue.main.async {
      guard let presenter = Self.topViewController() else {
        result(
          FlutterError(
            code: "NO_VIEW_CONTROLLER",
            message: "Unable to locate root view controller",
            details: nil
          )
        )
        return
      }
      let loginVC = OvpIsolatedWebLoginViewController(
        initialUrl: targetUrl,
        pageTitle: title ?? "账号登录",
        urlPrefix: urlPrefix,
        cookieNames: Set(cookieNames.filter { !$0.isEmpty }),
        completion: result
      )
      let nav = UINavigationController(rootViewController: loginVC)
      nav.modalPresentationStyle = .pageSheet
      nav.isModalInPresentation = true
      presenter.present(nav, animated: true)
    }
  }

  private static func topViewController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let keyWindow = scenes.flatMap { $0.windows }.first(where: { $0.isKeyWindow })
      ?? scenes.flatMap { $0.windows }.first
    var top = keyWindow?.rootViewController
    while let presented = top?.presentedViewController {
      top = presented
    }
    return top
  }
}

private final class OvpIsolatedWebLoginViewController: UIViewController, WKNavigationDelegate {
  private let initialUrl: URL
  private let pageTitle: String
  private let urlPrefix: String?
  private let requiredCookieNames: Set<String>
  private let completion: FlutterResult
  private var webView: WKWebView!
  private var replied = false

  init(
    initialUrl: URL,
    pageTitle: String,
    urlPrefix: String?,
    cookieNames: Set<String>,
    completion: @escaping FlutterResult
  ) {
    self.initialUrl = initialUrl
    self.pageTitle = pageTitle
    self.urlPrefix = urlPrefix?.trimmingCharacters(in: .whitespacesAndNewlines)
    self.requiredCookieNames = cookieNames
    self.completion = completion
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    title = pageTitle
    view.backgroundColor = .systemBackground

    navigationItem.leftBarButtonItem = UIBarButtonItem(
      title: "取消",
      style: .plain,
      target: self,
      action: #selector(onCancel)
    )
    navigationItem.rightBarButtonItem = UIBarButtonItem(
      title: "完成",
      style: .done,
      target: self,
      action: #selector(onDone)
    )

    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    webView = WKWebView(frame: .zero, configuration: config)
    webView.navigationDelegate = self
    webView.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(webView)
    NSLayoutConstraint.activate([
      webView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
    ])
    webView.load(URLRequest(url: initialUrl))
  }

  @objc private func onCancel() {
    finishOnce(nil)
  }

  @objc private func onDone() {
    collectCookiesAndFinish()
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    guard let prefix = urlPrefix, !prefix.isEmpty else { return }
    let current = webView.url?.absoluteString ?? ""
    guard current.hasPrefix(prefix) else { return }
    if requiredCookieNames.isEmpty {
      collectCookiesAndFinish()
      return
    }
    webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
      guard let self else { return }
      let host = self.webView.url?.host?.lowercased() ?? ""
      let matchingNames = Set(
        cookies
          .filter { self.cookieMatchesHost($0, host: host) }
          .map { $0.name }
      )
      if self.requiredCookieNames.isSubset(of: matchingNames) {
        self.finishWithCookies(cookies, currentUrl: current)
      }
    }
  }

  private func collectCookiesAndFinish() {
    let current = webView.url?.absoluteString ?? initialUrl.absoluteString
    webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
      self?.finishWithCookies(cookies, currentUrl: current)
    }
  }

  private func finishWithCookies(_ cookies: [HTTPCookie], currentUrl: String) {
    let host = URL(string: currentUrl)?.host?.lowercased() ?? ""
    let mapped: [[String: Any]] = cookies
      .filter { cookieMatchesHost($0, host: host) }
      .map { cookie in
        var item: [String: Any] = [
          "name": cookie.name,
          "value": cookie.value,
          "domain": cookie.domain,
          "path": cookie.path,
          "secure": cookie.isSecure,
          "httpOnly": cookie.isHTTPOnly,
        ]
        if let exp = cookie.expiresDate {
          item["expiresAt"] = Int64(exp.timeIntervalSince1970 * 1000)
        }
        return item
      }
    finishOnce([
      "url": currentUrl,
      "cookies": mapped,
    ])
  }

  private func cookieMatchesHost(_ cookie: HTTPCookie, host: String) -> Bool {
    if host.isEmpty { return false }
    let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
    return host == domain || host.hasSuffix(".\(domain)")
  }

  private func finishOnce(_ payload: [String: Any]?) {
    if replied { return }
    replied = true
    webView.stopLoading()
    dismiss(animated: true) { [completion] in
      completion(payload)
    }
  }
}
