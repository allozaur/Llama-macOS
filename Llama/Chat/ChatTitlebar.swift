import AppKit
import WebKit

/// Gives the chat window's title bar to the page, the way a Chrome install of
/// the WebUI does with the window controls overlay: the page runs under the
/// title bar, its sidebar toggle sits beside the window buttons in place of
/// the sidebar's logo, and a strip across the top drags the window.
///
/// The WebUI builds that layout from Chromium's overlay APIs, none of which
/// WebKit has: the `(display-mode: window-controls-overlay)` media query,
/// `navigator.windowControlsOverlay`, the `env(titlebar-area-*)` CSS values
/// and `app-region: drag`. So the page gets them from here -- `script` answers
/// the first two, overrides the CSS values the page derives from the third,
/// and `ChatWebView` does the dragging the fourth would.
///
/// Only a WebUI that has the layout gets it. Older ones (an engine whose UI
/// predates it, a custom web app) don't read the CSS variable the layout
/// hangs on, and the script reports that so the window keeps its title bar
/// rather than laying the window buttons over a page that doesn't expect it.
enum ChatTitlebar {
  /// The name the script posts its messages under.
  static let messageHandlerName = "llamaChatWindow"

  /// What the page needs to place itself under the title bar.
  struct Metrics: Equatable {
    /// Where the free space beside the window buttons starts, in points.
    var x: CGFloat
    /// The title bar's height, in points.
    var height: CGFloat
    /// Whether the page runs under the title bar: not in full screen, where
    /// it gets the browser's layout.
    var isOverlaid = true

    var javaScriptArguments: String { "\(Int(x.rounded())), \(Int(height.rounded())), \(isOverlaid)" }
  }

  /// The title bar's height to assume until the window has been laid out:
  /// a unified toolbar's.
  static let height: CGFloat = 52

  /// The gap between the zoom button and the sidebar toggle beside it. Small,
  /// as the toggle's own hover background pads its icon by another 6pt.
  static let gapAfterButtons: CGFloat = 4

  /// The user script, run at document start in the main frame.
  ///
  /// Messages it posts: `{type: "overlay", supported}` once it knows whether
  /// the page has the layout, and `{type: "drag", draggable}` whenever the
  /// pointer moves between the strip's bare background, which drags the
  /// window, and anything that takes clicks: the page's `.titlebar-start`
  /// controls, a dialog or menu open over the strip, any other control. And
  /// `{type: "background", rgb}` with the page's background color, on load
  /// and whenever the theme changes, for the window to open in next time.
  static func script(metrics: Metrics) -> String {
    """
    (() => {
      const handler = window.webkit?.messageHandlers?.\(messageHandlerName);
      const post = (message) => handler?.postMessage(message);
      let [x, height, overlaid] = [\(metrics.javaScriptArguments)];

      // The installed app's display mode. A fixed answer, but a real
      // EventTarget, as the page subscribes to changes.
      const OVERLAY = '(display-mode: window-controls-overlay)';
      const STANDALONE = '(display-mode: standalone)';
      const normalize = (query) => String(query).replace(/\\s+/g, ' ').trim().toLowerCase();
      const overlayLists = [];
      const fixedList = (media, matches) => {
        const list = new EventTarget();
        Object.defineProperty(list, 'matches', { get: matches });
        Object.assign(list, {
          media,
          onchange: null,
          addListener: (fn) => list.addEventListener('change', fn),
          removeListener: (fn) => list.removeEventListener('change', fn)
        });
        return list;
      };
      const matchMedia = window.matchMedia.bind(window);
      window.matchMedia = (query) => {
        const normalized = normalize(query);
        if (normalized === OVERLAY) {
          const list = fixedList(query, () => overlaid);
          overlayLists.push(new WeakRef(list));
          return list;
        }
        if (normalized === STANDALONE) return fixedList(query, () => false);
        return matchMedia(query);
      };

      const overlay = new EventTarget();
      Object.assign(overlay, {
        visible: true,
        ongeometrychange: null,
        getTitlebarAreaRect: () =>
          overlaid ? new DOMRect(x, 0, Math.max(0, window.innerWidth - x), height) : new DOMRect()
      });
      Object.defineProperty(navigator, 'windowControlsOverlay', { value: overlay, configurable: true });

      // The page reads its title bar from `env(titlebar-area-*)`, which
      // WebKit leaves at the fallbacks, so the values go in over the CSS
      // variables the page keeps them in. A page that keeps only the height
      // there reads the rest in `.titlebar-start`, so that gets them directly.
      let style = null;
      let hasAreaVariables = false;
      const css = () => !overlaid ? '' : `
        :root {
          --titlebar-area-height: ${height}px !important;
          --titlebar-area-x: ${x}px !important;
          --titlebar-area-y: 0px !important;
        }
        ${hasAreaVariables ? '' : `.titlebar-start { top: 0px !important; left: ${x}px !important; }`}
      `;
      const applyStyle = () => {
        style ??= Object.assign(document.createElement('style'), { id: 'llama-chat-window-titlebar' });
        style.textContent = css();
        if (!style.isConnected) document.head.append(style);
      };

      // Whether a click at the pointer drags the window: only on the strip's
      // bare background. Hit-tested rather than a list of rects, so whatever
      // the page lays over the strip (a dialog, a menu) keeps its clicks.
      const INTERACTIVE = [
        'a', 'button', 'input', 'select', 'textarea', 'label', 'summary',
        '[contenteditable]', '[role="button"]', '[role="dialog"]', '[role="alertdialog"]',
        '[role="menu"]', '[role="listbox"]', '.titlebar-start'
      ].join(', ');
      let draggable = false;
      const trackDrag = (event) => {
        const target =
          overlaid && event.clientY < height && document.elementFromPoint(event.clientX, event.clientY);
        const next = !!target && !target.closest(INTERACTIVE);
        if (next === draggable) return;
        draggable = next;
        post({ type: 'drag', draggable });
      };
      const leaveDrag = () => trackDrag({ clientX: 0, clientY: Infinity });

      // A WebUI with the layout defines the variable (as env() with a 0px
      // fallback); one without it leaves it unset.
      let supported = false;
      const rootVariable = (name) => getComputedStyle(document.documentElement).getPropertyValue(name).trim();
      const check = () => {
        if (supported) return true;
        if (!rootVariable('--titlebar-area-height')) return false;
        supported = true;
        hasAreaVariables = !!rootVariable('--titlebar-area-x');
        applyStyle();
        post({ type: 'overlay', supported: true });
        window.addEventListener('pointermove', trackDrag, { passive: true });
        document.documentElement.addEventListener('pointerleave', leaveDrag);
        return true;
      };
      document.addEventListener('DOMContentLoaded', check);
      // Styles a dev server injects from scripts can land after load, so keep
      // looking for a moment before calling the page one without the layout.
      window.addEventListener('load', () => {
        if (check()) return;
        let tries = 0;
        const timer = setInterval(() => {
          if (check() || ++tries >= 10) {
            clearInterval(timer);
            if (!supported) post({ type: 'overlay', supported: false });
          }
        }, 200);
      });

      // The page's background, as 0-255 RGB: drawn onto a pixel, since the
      // computed style may be in any color space (Tailwind's are oklch).
      const context = document.createElement('canvas').getContext('2d', { willReadFrequently: true });
      const toRGBA = (color) => {
        context.clearRect(0, 0, 1, 1);
        context.fillStyle = color;
        context.fillRect(0, 0, 1, 1);
        return [...context.getImageData(0, 0, 1, 1).data];
      };
      let lastBackground = '';
      const reportBackground = () => {
        let rgba = toRGBA(getComputedStyle(document.body).backgroundColor);
        if (rgba[3] === 0) rgba = toRGBA(getComputedStyle(document.documentElement).backgroundColor);
        const key = rgba.join();
        if (rgba[3] === 0 || key === lastBackground) return;
        lastBackground = key;
        post({ type: 'background', rgb: rgba.slice(0, 3) });
      };
      window.addEventListener('load', () => {
        reportBackground();
        // themes switch with a class or attribute on the root, or follow the system
        new MutationObserver(() => requestAnimationFrame(reportBackground))
          .observe(document.documentElement, { attributes: true, attributeFilter: ['class', 'style', 'data-theme'] });
        matchMedia('(prefers-color-scheme: dark)').addEventListener('change', () => requestAnimationFrame(reportBackground));
      });

      // Called by the window when its title bar moves (entering full screen).
      window.__llamaChatWindow = {
        setTitlebar(newX, newHeight, newOverlaid) {
          const switched = newOverlaid !== overlaid;
          [x, height, overlaid] = [newX, newHeight, newOverlaid];
          overlay.visible = overlaid;
          if (switched) {
            for (const ref of overlayLists) {
              const list = ref.deref();
              if (!list) continue;
              const event = new Event('change');
              list.dispatchEvent(event);
              list.onchange?.(event);
            }
          }
          if (!supported) return;
          applyStyle();
          if (!overlaid) leaveDrag();
          overlay.dispatchEvent(new Event('geometrychange'));
        }
      };
    })();
    """
  }
}

/// The chat window's web view, which drags the window from the title bar
/// strip while the page runs under it -- WebKit has no `app-region: drag`.
final class ChatWebView: WKWebView {
  /// Whether the page runs under the title bar (see `ChatTitlebar`).
  var isTitlebarOverlaid = false
  /// Whether the pointer is over the strip's bare background, as the page
  /// last reported it: a click there drags the window instead.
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

  /// A double click on a title bar does what the user chose in System
  /// Settings > Desktop & Dock ("Double-click a window's title bar to").
  private static func performTitlebarDoubleClick(in window: NSWindow) {
    switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
    case "Minimize": window.performMiniaturize(nil)
    case "None": break
    default: window.performZoom(nil)
    }
  }
}

/// Lets AppKit place the window buttons where it does in Finder: an empty
/// unified toolbar makes the title bar tall, and AppKit centers the buttons
/// in it and moves them itself on resize and in full screen. The page is told
/// where they ended up, rather than the buttons being moved to suit the page.
@MainActor
final class WindowButtonLayout {
  private weak var window: NSWindow?
  private let zoomButton: NSButton

  /// Whether the page runs under the title bar, which gets the toolbar.
  var isOverlaid = false {
    didSet { updateToolbar() }
  }

  /// Whether the window is in or going into full screen, where it has no
  /// toolbar: the toolbar would show as a gray band across the top, and the
  /// page takes the browser's layout there instead.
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

  /// Where the page's controls beside the buttons start, and how tall the
  /// title bar is, read off the window once AppKit has laid it out. Full
  /// screen hides the buttons, so the space starts near the edge there.
  var metrics: ChatTitlebar.Metrics {
    guard let window else { return ChatTitlebar.Metrics(x: 80, height: ChatTitlebar.height) }
    if isFullScreen {
      return ChatTitlebar.Metrics(x: 0, height: 0, isOverlaid: false)
    }
    window.contentView?.superview?.layoutSubtreeIfNeeded()
    // Twice the buttons' center from the top, so a control the page centers
    // in the strip lines up with them.
    let zoom = zoomButton.convert(zoomButton.bounds, to: nil)
    return ChatTitlebar.Metrics(
      x: zoom.maxX + ChatTitlebar.gapAfterButtons, height: 2 * (window.frame.height - zoom.midY))
  }
}
