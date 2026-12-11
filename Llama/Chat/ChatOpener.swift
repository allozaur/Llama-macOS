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
}
