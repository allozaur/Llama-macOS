import AppKit
import WebKit
import os.log

/// The WebUI in a Llama window. Always loaded from loopback, so the chat history
/// (IndexedDB, keyed by origin) doesn't split when network access is toggled.
@MainActor
final class ChatWindowController: NSObject, NSWindowDelegate {
  static let shared = ChatWindowController()

  private nonisolated static let logger = Logger(subsystem: Logging.subsystem, category: "ChatWindow")

  private var window: NSWindow?
  private var webView: ChatWebView?
  private var titleObservation: NSKeyValueObservation?
  private var urlObservation: NSKeyValueObservation?
  private var buttonLayout: WindowButtonLayout?
  private var downloadDestinations: [ObjectIdentifier: URL] = [:]
  /// The next Open chat reloads a page that failed to load.
  private var needsReload = false
  private var microphone: ChatMicrophone?
  private var popups: [ChatPopupWindow] = []
  private var isPageBusy = false
  /// The window is closed, but its page runs on hidden until the chat is idle.
  private var isKeptForRun = false

  private static let host = "localhost"

  private static let frameName = "ChatWindow"

  /// Fills a new window until its page draws, instead of a white flash.
  private static let pageBackgroundKey = "chatWindowPageBackground"
  private static var lastPageBackground: NSColor {
    guard let rgb = UserDefaults.standard.array(forKey: pageBackgroundKey) as? [Double], rgb.count == 3
    else { return .windowBackgroundColor }
    return NSColor(srgbRed: rgb[0] / 255, green: rgb[1] / 255, blue: rgb[2] / 255, alpha: 1)
  }

  /// The window buttons follow the window's appearance, so it matches the page's.
  private static func applyPageBackground(to window: NSWindow) {
    let color = lastPageBackground
    window.backgroundColor = color
    guard let rgb = color.usingColorSpace(.sRGB) else { return }
    let luminance = 0.2126 * rgb.redComponent + 0.7152 * rgb.greenComponent + 0.0722 * rgb.blueComponent
    window.appearance = NSAppearance(named: luminance > 0.5 ? .aqua : .darkAqua)
  }

  private static let lastRouteKey = "chatWindowLastRoute"

  private static let titlebarOverlaidKey = "chatWindowTitlebarOverlaid"
  private static var lastPageOverlaid: Bool {
    get { UserDefaults.standard.bool(forKey: titlebarOverlaidKey) }
    set { UserDefaults.standard.set(newValue, forKey: titlebarOverlaidKey) }
  }

  /// A bare origin brings an open window forward as it is; a link with a query navigates.
  func open(_ url: URL) {
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
    components.host = Self.host
    guard let target = components.url else { return }

    if let webView, window != nil {
      isKeptForRun = false
      if components.query != nil || needsReload {
        webView.load(URLRequest(url: target))
      }
    } else {
      makeWindow().load(URLRequest(url: Self.restoringLastRoute(target)))
    }

    DockIcon.show(for: .chat)
    window?.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  private func makeWindow() -> WKWebView {
    // First, as the title bar script needs its metrics.
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1100, height: 760),
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered,
      defer: false
    )
    window.title = "Chat"
    window.contentMinSize = NSSize(width: 480, height: 400)
    window.isReleasedWhenClosed = false
    window.delegate = self
    let buttonLayout = WindowButtonLayout(window: window)
    buttonLayout?.isOverlaid = Self.lastPageOverlaid
    self.buttonLayout = buttonLayout

    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .default()
    configuration.preferences.isElementFullscreenEnabled = true
    // The microphone's audio context starts after the click has passed.
    configuration.mediaTypesRequiringUserActionForPlayback = []
    let contentController = configuration.userContentController
    contentController.addUserScript(WKUserScript(
      source: ChatTitlebar.script(
        metrics: buttonLayout?.metrics ?? ChatTitlebar.Metrics(x: 0, height: 0, isOverlaid: false)),
      injectionTime: .atDocumentStart,
      forMainFrameOnly: true
    ))
    contentController.addUserScript(WKUserScript(
      source: ChatMicrophone.script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    contentController.addUserScript(WKUserScript(
      source: Self.activityScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    contentController.add(self, name: ChatTitlebar.messageHandlerName)

    let webView = ChatWebView(frame: .zero, configuration: configuration)
    let microphone = ChatMicrophone(webView: webView)
    contentController.addScriptMessageHandler(
      microphone, contentWorld: .page, name: ChatMicrophone.messageHandlerName)
    self.microphone = microphone
    webView.navigationDelegate = self
    webView.uiDelegate = self
    webView.allowsBackForwardNavigationGestures = true
    #if DEBUG
      webView.isInspectable = true
    #endif

    webView.setValue(false, forKey: "drawsBackground")
    Self.applyPageBackground(to: window)
    window.contentView = webView
    window.center()

    // Hidden with the page's title bar, but still shown in the Window menu and the Dock.
    titleObservation = webView.observe(\.title, options: [.new]) { [weak window] webView, _ in
      MainActor.assumeIsolated {
        let title = webView.title ?? ""
        window?.title = title.isEmpty ? "Chat" : title
      }
    }

    urlObservation = webView.observe(\.url, options: [.new]) { webView, _ in
      MainActor.assumeIsolated {
        guard let url = webView.url, Self.isWebUI(url),
          let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return }
        UserDefaults.standard.set(
          ["path": components.path, "fragment": components.fragment].compactMapValues { $0 },
          forKey: Self.lastRouteKey)
      }
    }

    self.webView = webView
    self.window = window
    setTitlebarOverlaid(Self.lastPageOverlaid)
    // Last, once the title bar style is settled.
    window.setFrameUsingName(Self.frameName)
    window.setFrameAutosaveName(Self.frameName)
    return webView
  }

  private static func restoringLastRoute(_ url: URL) -> URL {
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
      components.query == nil, components.fragment == nil, ["", "/"].contains(components.path),
      let route = UserDefaults.standard.dictionary(forKey: lastRouteKey) as? [String: String]
    else { return url }
    components.path = route["path"] ?? ""
    components.fragment = route["fragment"]
    return components.url ?? url
  }

  /// The WebUI sets `data-chat-running` on <html> while any conversation runs, tool calls and
  /// permission prompts included. An older WebUI only shows the form's Stop button for the open one.
  private static let activityScript = """
    (() => {
      const handler = window.webkit?.messageHandlers?.\(ChatTitlebar.messageHandlerName);
      if (!handler) return;
      const ATTRIBUTE = 'data-chat-running';
      let hasAttribute = false;
      const isRunning = () => {
        if (document.documentElement.hasAttribute(ATTRIBUTE)) return (hasAttribute = true);
        return !hasAttribute &&
          [...document.querySelectorAll('button .sr-only')].some((label) => label.textContent === 'Stop');
      };
      let busy = false;
      const update = () => {
        if (isRunning() === busy) return;
        busy = !busy;
        handler.postMessage({ type: 'busy', busy });
      };
      new MutationObserver(update)
        .observe(document.documentElement, { attributes: true, attributeFilter: [ATTRIBUTE] });
      setInterval(update, 1000);
    })();
    """

  private func setPageBusy(_ busy: Bool) {
    isPageBusy = busy
    if !busy, isKeptForRun {
      window?.close()
    }
  }

  /// Autosave can miss the last change, such as a zoom. A full screen frame isn't saved.
  private func saveFrame() {
    if let window, !window.styleMask.contains(.fullScreen) {
      window.saveFrame(usingName: Self.frameName)
    }
  }

  private func setTitlebarOverlaid(_ overlaid: Bool) {
    guard let window, let webView else { return }
    if overlaid {
      window.styleMask.insert(.fullSizeContentView)
    } else {
      window.styleMask.remove(.fullSizeContentView)
    }
    window.titlebarAppearsTransparent = overlaid
    window.titleVisibility = overlaid ? .hidden : .visible
    webView.isTitlebarOverlaid = overlaid
    buttonLayout?.isOverlaid = overlaid
    updateTitlebarMetrics()
  }

  private func updateTitlebarMetrics() {
    guard let webView, let metrics = buttonLayout?.metrics else { return }
    webView.evaluateJavaScript("window.__llamaChatWindow?.setTitlebar(\(metrics.javaScriptArguments))")
  }

  private static func isWebUI(_ url: URL) -> Bool {
    guard url.scheme == "http", let host = url.host?.lowercased() else { return false }
    return ["localhost", "127.0.0.1", "::1"].contains(host) && url.port == LlamaServer.port
  }

  /// Other schemes (`file`, `smb`, app links) could launch or mount something from a link in model output.
  static func isExternalScheme(_ url: URL) -> Bool {
    ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "")
  }

  private static func openExternally(_ url: URL) {
    // Async, as a cold browser start would block the main thread.
    NSWorkspace.shared.open(url, configuration: NSWorkspace.OpenConfiguration())
  }

  // MARK: - NSWindowDelegate

  func windowWillEnterFullScreen(_ notification: Notification) {
    buttonLayout?.isFullScreen = true
    updateTitlebarMetrics()
  }

  // Not in `windowWillExitFullScreen`: the toolbar added there leaves the buttons misplaced.
  func windowDidExitFullScreen(_ notification: Notification) {
    buttonLayout?.isFullScreen = false
    updateTitlebarMetrics()
    DispatchQueue.main.async { [weak self] in self?.updateTitlebarMetrics() }
  }

  func windowDidFailToEnterFullScreen(_ window: NSWindow) {
    buttonLayout?.isFullScreen = false
    updateTitlebarMetrics()
  }

  func windowDidFailToExitFullScreen(_ window: NSWindow) {
    buttonLayout?.isFullScreen = true
    updateTitlebarMetrics()
  }

  /// A busy page is only hidden: the agent loop that runs its tool calls lives in the page.
  func windowShouldClose(_ sender: NSWindow) -> Bool {
    guard isPageBusy else { return true }
    saveFrame()
    microphone?.end()
    sender.orderOut(nil)
    isKeptForRun = true
    DockIcon.hide(for: .chat)
    return false
  }

  func windowWillClose(_ notification: Notification) {
    saveFrame()
    titleObservation = nil
    urlObservation = nil
    webView?.configuration.userContentController.removeScriptMessageHandler(
      forName: ChatTitlebar.messageHandlerName)
    webView?.configuration.userContentController.removeScriptMessageHandler(
      forName: ChatMicrophone.messageHandlerName, contentWorld: .page)
    microphone?.stop()
    microphone = nil
    popups.forEach { $0.close() }
    webView?.navigationDelegate = nil
    webView?.uiDelegate = nil
    webView = nil
    window = nil
    buttonLayout = nil
    needsReload = false
    isPageBusy = false
    isKeptForRun = false
    DockIcon.hide(for: .chat)
  }
}

// MARK: - WKScriptMessageHandler

extension ChatWindowController: WKScriptMessageHandler {
  func userContentController(
    _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
  ) {
    guard message.frameInfo.isMainFrame, message.webView === webView,
      let body = message.body as? [String: Any], let type = body["type"] as? String
    else { return }
    switch type {
    case "overlay":
      guard let supported = body["supported"] as? Bool else { return }
      Self.lastPageOverlaid = supported
      if supported != webView?.isTitlebarOverlaid {
        setTitlebarOverlaid(supported)
      }
    case "busy":
      setPageBusy(body["busy"] as? Bool ?? false)
    case "drag":
      webView?.isOverDragArea = body["draggable"] as? Bool ?? false
    case "background":
      guard let rgb = body["rgb"] as? [Double], rgb.count == 3 else { return }
      UserDefaults.standard.set(rgb, forKey: Self.pageBackgroundKey)
      if let window { Self.applyPageBackground(to: window) }
    default:
      break
    }
  }
}

// MARK: - WKNavigationDelegate

extension ChatWindowController: WKNavigationDelegate {
  func webView(
    _ webView: WKWebView,
    decidePolicyFor navigationAction: WKNavigationAction,
    decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
  ) {
    if navigationAction.shouldPerformDownload {
      decisionHandler(.download)
      return
    }
    guard let url = navigationAction.request.url else {
      decisionHandler(.allow)
      return
    }
    // Links out of the WebUI open in the browser; frames and in-page schemes load in place.
    let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
    let isPageScheme = ["blob", "data", "about"].contains(url.scheme ?? "")
    if isMainFrame, !isPageScheme, !Self.isWebUI(url) {
      if Self.isExternalScheme(url) { Self.openExternally(url) }
      decisionHandler(.cancel)
      return
    }
    decisionHandler(.allow)
  }

  func webView(
    _ webView: WKWebView,
    decidePolicyFor navigationResponse: WKNavigationResponse,
    decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void
  ) {
    decisionHandler(navigationResponse.canShowMIMEType ? .allow : .download)
  }

  func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
    download.delegate = self
  }

  func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
    download.delegate = self
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    needsReload = false
    // The script's metrics were taken before the title bar was laid out.
    updateTitlebarMetrics()
  }

  func webView(
    _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error
  ) {
    pageDidFail(error)
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    pageDidFail(error)
  }

  /// WebKit's error page gets the standard title bar. Navigations cut short on purpose don't count.
  private func pageDidFail(_ error: Error) {
    let error = error as NSError
    let isCancelled = error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled
    let isPolicyChange = error.domain == WKError.errorDomain && error.code == 102  // frame load interrupted
    guard !isCancelled, !isPolicyChange else { return }
    Self.logger.error("Chat page failed to load: \(error.localizedDescription, privacy: .public)")
    needsReload = true
    setTitlebarOverlaid(false)
  }

  func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
    self.webView?.isOverDragArea = false
    microphone?.stop()
    setPageBusy(false)
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    microphone?.stop()
    guard !isKeptForRun else { return setPageBusy(false) }
    Self.logger.error("Chat web content process terminated; reloading")
    webView.reload()
  }
}

// MARK: - WKUIDelegate

extension ChatWindowController: WKUIDelegate {
  /// The WebUI's own microphone needs no WebKit prompt on top of macOS's.
  func webView(
    _ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
    initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
    decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void
  ) {
    let isOwnOrigin = origin.host == Self.host && origin.port == LlamaServer.port
    decisionHandler(isOwnOrigin && type == .microphone ? .grant : .prompt)
  }

  /// New windows go to the browser, except a sized popup (a sign-in), which needs the page's session.
  func webView(
    _ webView: WKWebView,
    createWebViewWith configuration: WKWebViewConfiguration,
    for navigationAction: WKNavigationAction,
    windowFeatures: WKWindowFeatures
  ) -> WKWebView? {
    if windowFeatures.width != nil || windowFeatures.height != nil {
      // Sign-in pages are other sites: none of the chat window's scripts or message handlers.
      configuration.userContentController = WKUserContentController()
      let popup = ChatPopupWindow(
        configuration: configuration, features: windowFeatures, over: window
      ) { [weak self] closed in
        self?.popups.removeAll { $0 === closed }
      }
      popups.append(popup)
      return popup.webView
    }
    if let url = navigationAction.request.url, Self.isExternalScheme(url) {
      Self.openExternally(url)
    }
    return nil
  }

  func webView(
    _ webView: WKWebView,
    runOpenPanelWith parameters: WKOpenPanelParameters,
    initiatedByFrame frame: WKFrameInfo,
    completionHandler: @escaping @MainActor ([URL]?) -> Void
  ) {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = parameters.allowsMultipleSelection
    panel.canChooseDirectories = parameters.allowsDirectories
    panel.canChooseFiles = true
    guard let window = webView.window else {
      completionHandler(panel.runModal() == .OK ? panel.urls : nil)
      return
    }
    panel.beginSheetModal(for: window) { response in
      completionHandler(response == .OK ? panel.urls : nil)
    }
  }
}

// MARK: - WKDownloadDelegate

extension ChatWindowController: WKDownloadDelegate {
  func download(
    _ download: WKDownload,
    decideDestinationUsing response: URLResponse,
    suggestedFilename: String,
    completionHandler: @escaping @MainActor (URL?) -> Void
  ) {
    let fileManager = FileManager.default
    guard let downloads = fileManager.urls(for: .downloadsDirectory, in: .userDomainMask).first else {
      completionHandler(nil)
      return
    }
    let name = suggestedFilename.isEmpty ? "download" : suggestedFilename
    let base = (name as NSString).deletingPathExtension
    let ext = (name as NSString).pathExtension
    var destination = downloads.appendingPathComponent(name)
    var counter = 2
    while fileManager.fileExists(atPath: destination.path) {
      let numbered = ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)"
      destination = downloads.appendingPathComponent(numbered)
      counter += 1
    }
    downloadDestinations[ObjectIdentifier(download)] = destination
    completionHandler(destination)
  }

  func downloadDidFinish(_ download: WKDownload) {
    guard let url = downloadDestinations.removeValue(forKey: ObjectIdentifier(download)) else { return }
    // Bounces the Downloads stack in the Dock, as Safari does.
    DistributedNotificationCenter.default().post(
      name: Notification.Name("com.apple.DownloadFileFinished"), object: url.path)
  }

  func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
    downloadDestinations[ObjectIdentifier(download)] = nil
    Self.logger.error("Chat download failed: \(error.localizedDescription, privacy: .public)")
  }
}
