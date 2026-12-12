import Foundation

/// Where WebUI links go: the in-app chat window when the user opted into it
/// in Settings, otherwise the installed Safari web app or the default browser
/// (see `SafariWebApp`). Every chat link goes through here, so the setting
/// covers the menu's chat rows and the quick prompt alike.
@MainActor
enum ChatOpener {
  static func open(_ url: URL) {
    if UserSettings.openChatInApp {
      ChatWindowController.shared.open(url)
    } else {
      SafariWebApp.open(url)
    }
  }

  /// Opens the WebUI as "Open chat" does, once the server answers: a click
  /// that comes in while it is still starting would otherwise land on an
  /// error page. Opens anyway if the server fails, so the click isn't lost.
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
