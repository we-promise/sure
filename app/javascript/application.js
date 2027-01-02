// Configure your import map in config/importmap.rb. Read more: https://github.com/rails/importmap-rails
import "@hotwired/turbo-rails";
import "controllers";
import HwComboboxController from "controllers/hw_combobox_controller";

// Fix hotwire_combobox race condition: when typing quickly, a slow response for
// an early query (e.g. "A") can overwrite the correct results for the final query
// (e.g. "AAPL"). We abort the previous in-flight request whenever a new one fires,
// so stale Turbo Stream responses never reach the DOM.
const originalFilterAsync = HwComboboxController.prototype._filterAsync;
HwComboboxController.prototype._filterAsync = async function(inputType) {
  if (this._searchAbortController) {
    this._searchAbortController.abort();
  }
  this._searchAbortController = new AbortController();

  const query = {
    q: this._fullQuery,
    input_type: inputType,
    for_id: this.element.dataset.asyncId,
    callback_id: this._enqueueCallback()
  };

  const url = new URL(this.asyncSrcValue, window.location.origin);
  Object.entries(query).forEach(([k, v]) => {
    if (v != null) url.searchParams.set(k, v);
  });

  try {
    const response = await fetch(url.toString(), {
      headers: {
        "Accept": "text/vnd.turbo-stream.html, text/html, application/xhtml+xml",
        "X-Requested-With": "XMLHttpRequest",
        "X-CSRF-Token": document.querySelector('meta[name="csrf-token"]')?.content
      },
      signal: this._searchAbortController.signal,
      credentials: "same-origin"
    });

    if (response.ok) {
      await Turbo.renderStreamMessage(await response.text());
    }
  } catch (e) {
    if (e.name !== "AbortError") throw e;
  }
};

// Fix Back after a frame visit with data-turbo-action (the period picker).
// Turbo promotes it to a page visit that renders nothing, because turbo_rails'
// frame layout has none of the page's data-turbo-track assets, so Turbo never
// records the new URL as rendered. Back to the old URL is then a same-page
// no-op, and navigating away caches this page under the old URL. Record it on
// turbo:load, after the promoted visit has cached the previous page under the
// old URL, and only when a frame on the page now shows that URL: Turbo 8.0.13
// also promotes a frame that loads after the page it was on has gone. Drop
// this once hotwired/turbo#1569 ships.
document.addEventListener("turbo:load", ({ detail: { url } }) => {
  const frames = document.querySelectorAll("turbo-frame[src]");
  const frameShowsUrl = [...frames].some(
    (frame) => new URL(frame.src, document.baseURI).href === url,
  );
  if (frameShowsUrl) {
    Turbo.session.view.lastRenderedLocation = Turbo.session.history.location;
  }
});

Turbo.StreamActions.redirect = function () {
  // Use "replace" to avoid adding form submission to browser history
  Turbo.visit(this.target, { action: "replace" });
};

// Loads a frame's part of the current page again. Does nothing on pages
// without that frame.
Turbo.StreamActions.reload_frame = function () {
  for (const frame of this.targetElements) {
    frame.addEventListener("turbo:before-frame-render", keepLinks, { once: true });
    frame.src = window.location.href;
  }
};

// Links with an id stay the same elements and get the new content, so a drawer
// opened from one can still return focus to it on closing.
function keepLinks({ detail }) {
  const { render } = detail;
  detail.render = (frame, newFrame) => {
    const focused = document.activeElement;
    for (const link of newFrame.querySelectorAll("a[id]")) {
      const kept = frame.querySelector(`#${CSS.escape(link.id)}`);
      if (!kept) continue;
      kept.replaceChildren(...link.childNodes);
      link.replaceWith(kept);
    }
    render(frame, newFrame);
    // Moving an element takes its focus away.
    if (frame.contains(focused)) focused.focus({ preventScroll: true });
  };
}

// Register service worker for PWA offline support
if ('serviceWorker' in navigator) {
  window.addEventListener('load', () => {
    navigator.serviceWorker.register('/service-worker')
      .then(registration => {
        console.log('Service Worker registered with scope:', registration.scope);
      })
      .catch(error => {
        console.log('Service Worker registration failed:', error);
      });
  });
}
