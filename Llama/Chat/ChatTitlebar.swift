import AppKit
import WebKit

/// Gives the title bar to the page by emulating Chromium's window controls overlay, which
/// WebKit lacks. A page without the layout keeps the standard title bar.
enum ChatTitlebar {
  static let messageHandlerName = "llamaChatWindow"

  struct Metrics {
    var x: CGFloat
    var height: CGFloat
    var isOverlaid: Bool

    var config: [String: Any] { ["x": Int(x.rounded()), "height": Int(height.rounded()), "overlaid": isOverlaid] }
  }

  static let gapAfterButtons: CGFloat = 4

  static func userScript(metrics: Metrics) -> WKUserScript {
    ChatScript.userScript("titlebar", config: ["handlerName": messageHandlerName].merging(metrics.config) { $1 })
  }
}

/// Drags the window from the title bar strip, as WebKit has no `app-region: drag`.
final class ChatWebView: WKWebView {
  var isTitlebarOverlaid = false
  var isOverDragArea = false

  override func mouseDown(with event: NSEvent) {
    guard isTitlebarOverlaid, isOverDragArea, let window else {
      super.mouseDown(with: event)
      return
    }
    if event.clickCount == 2 {
      Self.performTitlebarDoubleClick(in: window)
    } else {
      window.performDrag(with: event)
    }
  }

  /// As set in System Settings > Desktop & Dock.
  private static func performTitlebarDoubleClick(in window: NSWindow) {
    switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
    case "Minimize": window.performMiniaturize(nil)
    case "None": break
    default: window.performZoom(nil)
    }
  }
}

/// An empty unified toolbar has AppKit place the window buttons as in Finder; the page is told where.
@MainActor
final class WindowButtonLayout {
  private weak var window: NSWindow?
  private let zoomButton: NSButton

  var isOverlaid = false {
    didSet { updateToolbar() }
  }

  /// No toolbar in full screen, where it shows as a gray band.
  var isFullScreen = false {
    didSet { updateToolbar() }
  }

  private func updateToolbar() {
    guard let window else { return }
    let wantsToolbar = isOverlaid && !isFullScreen
    guard wantsToolbar != (window.toolbar != nil) else { return }
    if wantsToolbar {
      let toolbar = NSToolbar(identifier: "ChatWindowToolbar")
      toolbar.displayMode = .iconOnly
      window.toolbar = toolbar
      window.toolbarStyle = .unified
      window.titlebarSeparatorStyle = .none
    } else {
      window.toolbar = nil
    }
  }

  init?(window: NSWindow) {
    guard let zoomButton = window.standardWindowButton(.zoomButton) else { return nil }
    self.window = window
    self.zoomButton = zoomButton
  }

  var metrics: ChatTitlebar.Metrics {
    guard let window else { return ChatTitlebar.Metrics(x: 0, height: 0, isOverlaid: false) }
    if isFullScreen || !isOverlaid {
      return ChatTitlebar.Metrics(x: 0, height: 0, isOverlaid: false)
    }
    window.contentView?.superview?.layoutSubtreeIfNeeded()
    // Twice the buttons' center, so a control centered in the strip lines up with them.
    let zoom = zoomButton.convert(zoomButton.bounds, to: nil)
    return ChatTitlebar.Metrics(
      x: zoom.maxX + ChatTitlebar.gapAfterButtons, height: 2 * (window.frame.height - zoom.midY),
      isOverlaid: true)
  }
}
