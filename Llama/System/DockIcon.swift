import AppKit

/// Shows the app in the Dock while any of its windows is open.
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
    reasons.remove(reason)
    guard reasons.isEmpty else { return }
    guard NSApp.isActive else {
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
