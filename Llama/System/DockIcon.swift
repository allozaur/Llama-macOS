import AppKit

/// Shows the app in the Dock while a window that asks for it is open.
@MainActor
enum DockIcon {
  enum Reason: Hashable {
    case settings
    case chat
    case update
  }

  private static var reasons: Set<Reason> = []

  private static var generation = 0

  static func show(for reason: Reason) {
    reasons.insert(reason)
    generation += 1
    if NSApp.isHidden { NSApp.unhide(nil) }
    NSApp.setActivationPolicy(.regular)
  }

  /// Hides the app first, handing the front over, so the menu bar doesn't jump.
  static func hide(for reason: Reason) {
    guard reasons.remove(reason) != nil, reasons.isEmpty else { return }
    // Another window stays open, such as a chat window kept out of the Dock.
    let openWindows = NSApp.windows.filter { $0.isVisible && $0.canBecomeMain }
    guard NSApp.isActive, openWindows.count <= 1 else {
      NSApp.setActivationPolicy(.accessory)
      return
    }

    let pending = generation
    let center = NSWorkspace.shared.notificationCenter
    var observer: NSObjectProtocol?
    let finish = {
      if let observer { center.removeObserver(observer) }
      observer = nil
      guard generation == pending, reasons.isEmpty else { return }
      NSApp.setActivationPolicy(.accessory)
    }
    observer = center.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
    ) { _ in
      MainActor.assumeIsolated { finish() }
    }
    // In case no app reports becoming active.
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
      MainActor.assumeIsolated { finish() }
    }
    NSApp.hide(nil)
  }
}
