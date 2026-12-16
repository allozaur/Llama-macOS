import Foundation

/// Opens WebUI links in the browser, or the chat window if chosen in Settings.
@MainActor
enum ChatOpener {
  static func open(_ url: URL) {
    if UserSettings.openChatInWindow {
      // Paired first, so the page finds its agent as it loads.
      Task {
        await ChatWindowController.shared.pairWithAgent()
        ChatWindowController.shared.open(url)
      }
    } else {
      SafariWebApp.open(url)
    }
  }

  /// Waits for a starting server, so the click doesn't land on an error page.
  static func openWhenServerReady() {
    if let observer = pendingObserver {
      NotificationCenter.default.removeObserver(observer)
      pendingObserver = nil
    }
    guard !isServerSettled else {
      openChat()
      return
    }
    pendingObserver = NotificationCenter.default.addObserver(
      forName: .LBServerStateDidChange, object: nil, queue: .main
    ) { _ in
      MainActor.assumeIsolated {
        guard isServerSettled, let observer = pendingObserver else { return }
        NotificationCenter.default.removeObserver(observer)
        pendingObserver = nil
        openChat()
      }
    }
  }

  private static var pendingObserver: NSObjectProtocol?

  private static var isServerSettled: Bool {
    switch LlamaServer.shared.state {
    case .running, .error: true
    case .idle, .loading: false
    }
  }

  private static func openChat() {
    if let url = LlamaServer.webuiComponents().url {
      open(url)
    }
  }
}
