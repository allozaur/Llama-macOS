import AppKit
import WebKit

/// A sign-in popup, kept in the page's web session so its `BroadcastChannel` result reaches the chat.
@MainActor
final class ChatPopupWindow: NSObject {
  let webView: WKWebView
  private let window: NSWindow
  private var titleObservation: NSKeyValueObservation?
  private let onClose: (ChatPopupWindow) -> Void

  private static let defaultSize = NSSize(width: 520, height: 720)

  init(
    configuration: WKWebViewConfiguration, features: WKWindowFeatures, over parent: NSWindow?,
    onClose: @escaping (ChatPopupWindow) -> Void
  ) {
    let size = NSSize(
      width: features.width.map { CGFloat($0.doubleValue) } ?? Self.defaultSize.width,
      height: features.height.map { CGFloat($0.doubleValue) } ?? Self.defaultSize.height)
    window = NSWindow(
      contentRect: NSRect(origin: .zero, size: size),
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered,
      defer: false)
    webView = WKWebView(frame: .zero, configuration: configuration)
    self.onClose = onClose
    super.init()

    window.isReleasedWhenClosed = false
    window.delegate = self
    window.contentView = webView
    webView.uiDelegate = self
    titleObservation = webView.observe(\.title) { [weak self] webView, _ in
      MainActor.assumeIsolated {
        self?.window.title = webView.title.flatMap { $0.isEmpty ? nil : $0 } ?? "Sign In"
      }
    }

    if let parent {
      let frame = parent.frame
      window.setFrameOrigin(NSPoint(
        x: frame.midX - size.width / 2, y: frame.midY - size.height / 2))
    } else {
      window.center()
    }
    window.makeKeyAndOrderFront(nil)
  }

  func close() {
    window.close()
  }
}

extension ChatPopupWindow: NSWindowDelegate {
  func windowWillClose(_ notification: Notification) {
    titleObservation = nil
    webView.uiDelegate = nil
    onClose(self)
  }
}

extension ChatPopupWindow: WKUIDelegate {
  func webViewDidClose(_ webView: WKWebView) {
    window.close()
  }

  func webView(
    _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
    for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
  ) -> WKWebView? {
    if let url = navigationAction.request.url, url.scheme == "http" || url.scheme == "https" {
      NSWorkspace.shared.open(url)
    }
    return nil
  }
}
