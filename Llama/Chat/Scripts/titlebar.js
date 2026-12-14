// Gives the title bar to the page by emulating Chromium's window controls overlay, which WebKit lacks.
// Posts `overlay` (whether the page has the layout), `drag` (whether the pointer is over the strip's
// bare background) and `background` (the page's color).
({ handlerName, x, height, overlaid }) => {
  const handler = window.webkit?.messageHandlers?.[handlerName];
  const post = (message) => handler?.postMessage(message);

  const OVERLAY = '(display-mode: window-controls-overlay)';
  const STANDALONE = '(display-mode: standalone)';
  const normalize = (query) => String(query).replace(/\s+/g, ' ').trim().toLowerCase();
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
    visible: overlaid,
    ongeometrychange: null,
    getTitlebarAreaRect: () =>
      overlaid ? new DOMRect(x, 0, Math.max(0, window.innerWidth - x), height) : new DOMRect()
  });
  Object.defineProperty(navigator, 'windowControlsOverlay', { value: overlay, configurable: true });

  // WebKit leaves env(titlebar-area-*) at its fallbacks, so override the variables built on it.
  let style = null;
  const css = () => !overlaid ? '' : `
    :root {
      --titlebar-area-height: ${height}px !important;
      --titlebar-area-x: ${x}px !important;
      --titlebar-area-y: 0px !important;
    }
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
          const event = new MediaQueryListEvent('change', { matches: overlaid, media: list.media });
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
};
