// Posts `busy` while the WebUI runs any conversation, tool calls and permission prompts included,
// as it marks <html> with `attribute`. An older WebUI only shows the form's Stop button for the open one.
({ handlerName, attribute }) => {
  const handler = window.webkit?.messageHandlers?.[handlerName];
  if (!handler) return;
  let hasAttribute = false;
  const isRunning = () => {
    if (document.documentElement.hasAttribute(attribute)) return (hasAttribute = true);
    return !hasAttribute &&
      [...document.querySelectorAll('button .sr-only')].some((label) => label.textContent === 'Stop');
  };
  let busy = false;
  const update = () => {
    if (isRunning() === busy) return;
    busy = !busy;
    handler.postMessage({ type: 'busy', busy });
  };
  new MutationObserver(update)
    .observe(document.documentElement, { attributes: true, attributeFilter: [attribute] });
  setInterval(update, 1000);
};
