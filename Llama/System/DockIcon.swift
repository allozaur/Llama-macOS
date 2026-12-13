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

  /// Bumped by every show, so a hide still waiting on the hand-off can tell a
  /// window opened again in the meantime.
  private static var generation = 0

  static func show(for reason: Reason) {
    reasons.insert(reason)
    generation += 1
    NSApp.setActivationPolicy(.regular)
  }

  /// Takes the icon away once no window needs it.
  ///
  /// Not straight away while Llama is the active app: an accessory app has no
  /// menu bar, so the menu bar would empty out until macOS picked another app,
  /// and the status items shift left and back as it does -- a visible jump.
  /// So the app whose window is in front gets it first, as macOS would pick,
  /// and the icon goes once that app is active.
  static func hide(for reason: Reason) {
    reasons.remove(reason)
    guard reasons.isEmpty else { return }

    guard NSApp.isActive, let app = appBehind(), app.activate() else {
      NSApp.setActivationPolicy(.accessory)
      return
    }

    let pending = generation
    let center = NSWorkspace.shared.notificationCenter
    var observer: NSObjectProtocol?
    let finish = {
      if let observer { center.removeObserver(observer) }
      observer = nil
      // A window opened again while the hand-off ran keeps the icon.
      guard generation == pending, reasons.isEmpty else { return }
      NSApp.setActivationPolicy(.accessory)
    }
    observer = center.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
    ) { _ in
      MainActor.assumeIsolated { finish() }
    }
    // In case the activation never reports back (the app hangs or quits).
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
      MainActor.assumeIsolated { finish() }
    }
  }

  /// The app that owns the frontmost normal window other than Llama's, or
  /// Finder, which owns the desktop, when there is none. Not the app that was
  /// in front when the window opened: from the Dock, that was Llama itself.
  private static func appBehind() -> NSRunningApplication? {
    let own = ProcessInfo.processInfo.processIdentifier
    let windows =
      CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
      as? [[String: Any]] ?? []
    for window in windows {
      guard window[kCGWindowLayer as String] as? Int == 0,
        let pid = window[kCGWindowOwnerPID as String] as? pid_t, pid != own,
        let app = NSRunningApplication(processIdentifier: pid),
        app.activationPolicy == .regular, !app.isTerminated
      else { continue }
      return app
    }
    return NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first
  }
}
