import Cocoa
import FlutterMacOS
import WebKit

class MainFlutterWindow: NSWindow {
  private static let platformChannel = "dev.ovp/platform_adapter"
  private static let allowedSchemes: Set<String> = [
    "http", "https", "magnet", "ed2k", "rtsp", "rtmp",
  ]
  private var loginWindowController: OvpMacIsolatedWebLoginWindowController?

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    self.contentViewController = flutterViewController
    self.title = "LuminaPlay"
    self.minSize = NSSize(width: 840, height: 600)
    self.setContentSize(NSSize(width: 1280, height: 800))
    self.center()

    RegisterGeneratedPlugins(registry: flutterViewController)
    registerPlatformAdapter(flutterViewController)

    super.awakeFromNib()
  }

  private func registerPlatformAdapter(_ controller: FlutterViewController) {
    let channel = FlutterMethodChannel(
      name: Self.platformChannel,
      binaryMessenger: controller.engine.binaryMessenger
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
      result(NSWorkspace.shared.open(uri))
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

    DispatchQueue.main.async { [weak self] in
      guard let self else {
        result(nil)
        return
      }
      let wc = OvpMacIsolatedWebLoginWindowController(
        initialUrl: targetUrl,
        pageTitle: title ?? "账号登录",
        urlPrefix: urlPrefix,
        cookieNames: Set(cookieNames.filter { !$0.isEmpty })
      ) { [weak self] payload in
        self?.loginWindowController = nil
        result(payload)
      }
      self.loginWindowController = wc
      if let win = wc.window {
        self.beginSheet(win)
      } else {
        self.loginWindowController = nil
        result(nil)
      }
    }
  }
}

private final class OvpMacIsolatedWebLoginWindowController: NSWindowController,
  WKNavigationDelegate, NSWindowDelegate
{
  private let initialUrl: URL
  private let pageTitle: String
  private let urlPrefix: String?
  private let requiredCookieNames: Set<String>
  private let completion: ([String: Any]?) -> Void
  private var webView: WKWebView!
  private var replied = false

  init(
    initialUrl: URL,
    pageTitle: String,
    urlPrefix: String?,
    cookieNames: Set<String>,
    completion: @escaping ([String: Any]?) -> Void
  ) {
    self.initialUrl = initialUrl
    self.pageTitle = pageTitle
    self.urlPrefix = urlPrefix?.trimmingCharacters(in: .whitespacesAndNewlines)
    self.requiredCookieNames = cookieNames
    self.completion = completion

    let panel = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: 520, height: 680),
      styleMask: [.titled, .closable, .resizable],
      backing: .buffered,
      defer: false
    )
    panel.title = pageTitle
    super.init(window: panel)
    panel.delegate = self
    buildContent(in: panel)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  private func buildContent(in panel: NSWindow) {
    let container = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 680))
    let header = NSStackView()
    header.orientation = .horizontal
    header.spacing = 12
    header.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
    header.translatesAutoresizingMaskIntoConstraints = false

    let titleLabel = NSTextField(labelWithString: pageTitle)
    titleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
    titleLabel.lineBreakMode = .byTruncatingTail
    let spacer = NSView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
    let cancelBtn = NSButton(title: "取消", target: self, action: #selector(onCancel))
    let doneBtn = NSButton(title: "完成", target: self, action: #selector(onDone))
    doneBtn.keyEquivalent = "\r"

    header.addArrangedSubview(titleLabel)
    header.addArrangedSubview(spacer)
    header.addArrangedSubview(cancelBtn)
    header.addArrangedSubview(doneBtn)

    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    webView = WKWebView(frame: .zero, configuration: config)
    webView.navigationDelegate = self
    webView.translatesAutoresizingMaskIntoConstraints = false

    container.addSubview(header)
    container.addSubview(webView)
    NSLayoutConstraint.activate([
      header.topAnchor.constraint(equalTo: container.topAnchor),
      header.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      header.trailingAnchor.constraint(equalTo: container.trailingAnchor),
      webView.topAnchor.constraint(equalTo: header.bottomAnchor),
      webView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      webView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
      webView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
    ])

    panel.contentView = container
    webView.load(URLRequest(url: initialUrl))
  }

  @objc private func onCancel() {
    finishOnce(nil)
  }

  @objc private func onDone() {
    collectCookiesAndFinish()
  }

  func windowWillClose(_ notification: Notification) {
    finishOnce(nil)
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
    if let win = window, let parent = win.sheetParent {
      parent.endSheet(win)
    }
    window?.close()
    completion(payload)
  }
}
