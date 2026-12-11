import AppKit
import WebKit
import os.log

/// The WebUI in a Llama window, for people who'd rather chat in the app than
/// in a browser tab (`UserSettings.openChatInApp`).
///
/// Like Settings, the window puts Llama in the Dock and the Cmd-Tab switcher
/// while it's open and takes it back out when it closes (see `DockIcon`).
///
/// It always loads the WebUI from loopback, whatever host the menu built the
/// link for: the server answers there even when it's also exposed on the
/// network, and a fixed origin keeps the chat history (IndexedDB, keyed by
/// origin) from splitting when network access is toggled.
@MainActor
final class ChatWindowController: NSObject, NSWindowDelegate {
  static let shared = ChatWindowController()

  private nonisolated static let logger = Logger(subsystem: Logging.subsystem, category: "ChatWindow")

  private var window: NSWindow?
  private var webView: WKWebView?
  private var titleObservation: NSKeyValueObservation?
  /// Where each download in flight is being saved, to reveal it once done.
  private var downloadDestinations: [ObjectIdentifier: URL] = [:]

  /// The host every in-window WebUI URL is rewritten to.
  private static let host = "localhost"

  /// Shows `url` (a WebUI link) in the chat window, creating it if needed.
  ///
  /// Mirrors the Safari web app: a bare origin ("Open chat") brings an open
  /// window forward on whatever it shows, while a link with a query (a model
  /// to select, a captured prompt) navigates, so the WebUI reads the same
  /// query a browser visit would.
  func open(_ url: URL) {
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
    components.host = Self.host
    guard let target = components.url else { return }

    if let webView, window != nil {
      if components.query != nil {
        webView.load(URLRequest(url: target))
      }
    } else {
      makeWindow().load(URLRequest(url: target))
    }

    DockIcon.show(for: .chat)
    window?.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  private func makeWindow() -> WKWebView {
    let configuration = WKWebViewConfiguration()
    // The default store persists, so conversations (kept in the page's
    // IndexedDB) survive closing the window and relaunching the app.
    configuration.websiteDataStore = .default()
    configuration.preferences.isElementFullscreenEnabled = true

    let webView = WKWebView(frame: .zero, configuration: configuration)
    webView.navigationDelegate = self
    webView.uiDelegate = self
    webView.allowsBackForwardNavigationGestures = true
    webView.allowsMagnification = true
    #if DEBUG
      webView.isInspectable = true
    #endif

    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1100, height: 760),
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered,
      defer: false
    )
    window.title = "Chat"
    window.contentView = webView
    window.contentMinSize = NSSize(width: 480, height: 400)
    window.isReleasedWhenClosed = false
    window.delegate = self
    window.center()
    // Remembers size and position across openings and launches; set after
    // `center()` so a saved frame wins over the default placement.
    window.setFrameAutosaveName("ChatWindow")

    // The page names the conversation in its title; fall back to the app's
    // name while it loads.
    titleObservation = webView.observe(\.title, options: [.new]) { [weak window] webView, _ in
      MainActor.assumeIsolated {
        let title = webView.title ?? ""
        window?.title = title.isEmpty ? "Chat" : title
      }
    }

    self.webView = webView
    self.window = window
    return webView
  }

  /// Whether `url` is the WebUI itself -- the server's origin on loopback --
  /// as opposed to a link out of it, which belongs in the browser.
  private static func isWebUI(_ url: URL) -> Bool {
    guard url.scheme == "http", let host = url.host?.lowercased() else { return false }
    return ["localhost", "127.0.0.1", "::1"].contains(host) && url.port == LlamaServer.port
  }

  private static func openExternally(_ url: URL) {
    // Async open: a cold browser start would otherwise block the main thread.
    NSWorkspace.shared.open(url, configuration: NSWorkspace.OpenConfiguration())
  }

  // MARK: - NSWindowDelegate

  func windowWillClose(_ notification: Notification) {
    // Tear the page down rather than keep it alive hidden: a running chat
    // would otherwise keep streaming (and the web content process keep its
    // memory) with no window to show it. History lives in the page's storage,
    // so the next open picks up where this one left off.
    titleObservation = nil
    webView?.navigationDelegate = nil
    webView?.uiDelegate = nil
    webView = nil
    window = nil
    DockIcon.hide(for: .chat)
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
    // Links out of the WebUI (a model card, a source in a reply) open in the
    // browser, the way they would from a browser tab with a new tab. Frames
    // inside the page (an HTML preview) and in-page schemes (blob:, data:,
    // about:) load in place.
    let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
    let isPageScheme = ["blob", "data", "about"].contains(url.scheme ?? "")
    if isMainFrame, !isPageScheme, !Self.isWebUI(url) {
      Self.openExternally(url)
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
    // Something the page links to but can't show (an exported conversation
    // served as a file) is a download, as in a browser.
    decisionHandler(navigationResponse.canShowMIMEType ? .allow : .download)
  }

  func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
    download.delegate = self
  }

  func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
    download.delegate = self
  }

  /// A crashed or jettisoned web content process leaves a blank window;
  /// reloading brings the chat back.
  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    Self.logger.error("Chat web content process terminated; reloading")
    webView.reload()
  }
}

// MARK: - WKUIDelegate

extension ChatWindowController: WKUIDelegate {
  /// `target="_blank"` links and `window.open`: there are no tabs here, so
  /// they go to the browser.
  func webView(
    _ webView: WKWebView,
    createWebViewWith configuration: WKWebViewConfiguration,
    for navigationAction: WKNavigationAction,
    windowFeatures: WKWindowFeatures
  ) -> WKWebView? {
    if let url = navigationAction.request.url, url.scheme == "http" || url.scheme == "https" {
      Self.openExternally(url)
    }
    return nil
  }

  /// File attachments: the page's `<input type="file">`.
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

  func webView(
    _ webView: WKWebView,
    runJavaScriptAlertPanelWithMessage message: String,
    initiatedByFrame frame: WKFrameInfo,
    completionHandler: @escaping @MainActor () -> Void
  ) {
    let alert = NSAlert()
    alert.messageText = message
    alert.addButton(withTitle: "OK")
    present(alert, in: webView) { _ in completionHandler() }
  }

  func webView(
    _ webView: WKWebView,
    runJavaScriptConfirmPanelWithMessage message: String,
    initiatedByFrame frame: WKFrameInfo,
    completionHandler: @escaping @MainActor (Bool) -> Void
  ) {
    let alert = NSAlert()
    alert.messageText = message
    alert.addButton(withTitle: "OK")
    alert.addButton(withTitle: "Cancel")
    present(alert, in: webView) { completionHandler($0 == .alertFirstButtonReturn) }
  }

  func webView(
    _ webView: WKWebView,
    runJavaScriptTextInputPanelWithPrompt prompt: String,
    defaultText: String?,
    initiatedByFrame frame: WKFrameInfo,
    completionHandler: @escaping @MainActor (String?) -> Void
  ) {
    let alert = NSAlert()
    alert.messageText = prompt
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
    field.stringValue = defaultText ?? ""
    alert.accessoryView = field
    alert.addButton(withTitle: "OK")
    alert.addButton(withTitle: "Cancel")
    alert.window.initialFirstResponder = field
    present(alert, in: webView) { completionHandler($0 == .alertFirstButtonReturn ? field.stringValue : nil) }
  }

  private func present(
    _ alert: NSAlert, in webView: WKWebView, completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void
  ) {
    if let window = webView.window {
      alert.beginSheetModal(for: window) { completion($0) }
    } else {
      completion(alert.runModal())
    }
  }
}

// MARK: - WKDownloadDelegate

extension ChatWindowController: WKDownloadDelegate {
  /// Saves to Downloads under the page's suggested name, numbered when taken,
  /// as a browser would.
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
    NSWorkspace.shared.activateFileViewerSelecting([url])
  }

  func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
    downloadDestinations[ObjectIdentifier(download)] = nil
    Self.logger.error("Chat download failed: \(error.localizedDescription, privacy: .public)")
  }
}
