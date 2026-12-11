import AppKit

/// Shows the app in the Dock while any of its windows needs it.
///
/// Llama lives in the menu bar (`.accessory`), but a real window -- Settings,
/// the in-app chat, Sparkle's update dialog -- should get a Dock icon and a
/// Cmd-Tab entry while it's up. Several can be open at once, so each holds
/// its own reason and the icon goes away only when the last one lets go;
/// closing Settings must not hide the icon of a chat window still open.
@MainActor
enum DockIcon {
  enum Reason: Hashable {
    case settings
    case chat
    case update
  }

  private static var reasons: Set<Reason> = []

  static func show(for reason: Reason) {
    reasons.insert(reason)
    NSApp.setActivationPolicy(.regular)
  }

  static func hide(for reason: Reason) {
    reasons.remove(reason)
    if reasons.isEmpty {
      NSApp.setActivationPolicy(.accessory)
    }
  }
}
