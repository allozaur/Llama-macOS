import AppKit
import WebKit

/// Gives the title bar to the page by emulating Chromium's window controls overlay, which
/// WebKit lacks. A page without the layout keeps the standard title bar.
enum ChatTitlebar {
  static let messageHandlerName = "llamaChatWindow"

  struct Metrics {
    var x: CGFloat
    var height: CGFloat
    var isOverlaid = true

    var javaScriptArguments: String { "\(Int(x.rounded())), \(Int(height.rounded())), \(isOverlaid)" }
  }

  /// A unified toolbar's, until the window is laid out.
  static let height: CGFloat = 52

  static let gapAfterButtons: CGFloat = 4

  /// Posts `overlay` (whether the page has the layout), `drag` (whether the pointer is over the
  /// strip's bare background) and `background` (the page's color).
  static func script(metrics: Metrics) -> String {
    """
    (() => {
      const handler = window.webkit?.messageHandlers?.\(messageHandlerName);
      const post = (message) => handler?.postMessage(message);
      let [x, height, overlaid] = [\(metrics.javaScriptArguments)];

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

      // WebKit leaves env(titlebar-area-*) at its fallbacks, so override the variables built on it.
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

      // Hit-tested, so whatever the page lays over the strip keeps its clicks.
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
      // A dev server's styles can land after load.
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

      // Drawn onto a pixel, as the computed color may be oklch.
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
        new MutationObserver(() => requestAnimationFrame(reportBackground))
          .observe(document.documentElement, { attributes: true, attributeFilter: ['class', 'style', 'data-theme'] });
        matchMedia('(prefers-color-scheme: dark)').addEventListener('change', () => requestAnimationFrame(reportBackground));
      });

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
    guard let window else { return ChatTitlebar.Metrics(x: 80, height: ChatTitlebar.height) }
    if isFullScreen {
      return ChatTitlebar.Metrics(x: 0, height: 0, isOverlaid: false)
    }
    window.contentView?.superview?.layoutSubtreeIfNeeded()
    // Twice the buttons' center, so a control centered in the strip lines up with them.
    let zoom = zoomButton.convert(zoomButton.bounds, to: nil)
    return ChatTitlebar.Metrics(
      x: zoom.maxX + ChatTitlebar.gapAfterButtons, height: 2 * (window.frame.height - zoom.midY))
  }
}
