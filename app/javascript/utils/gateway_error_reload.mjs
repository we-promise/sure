// The statuses a proxy in front of the app answers while it is down or
// restarting; the service worker answers the same ones with the offline page.
// test/javascript/service_worker_offline_test.mjs keeps the copies equal.
const GATEWAY_ERROR_STATUSES = [502, 503, 504];

// Turbo Drive renders an HTML error response in place, so an installed app
// would show the proxy's page with no browser controls to retry from. A full
// page load is a navigation the service worker can answer instead. Without
// a controlling service worker it would only show the proxy's page again.
//
// Only a Drive visit is reloaded. Turbo dispatches turbo:before-fetch-response
// on <html> for a visit, but also for a form, frame or link request whose
// element has left the page, so the response must also be for the visit in
// flight, recorded from turbo:visit until the visit loads or fails.
export function installGatewayErrorReload(document, window) {
  let visitUrl = null;

  document.addEventListener("turbo:visit", (event) => {
    visitUrl = withoutHash(event.detail.url);
  });
  document.addEventListener("turbo:load", () => {
    visitUrl = null;
  });
  document.addEventListener("turbo:fetch-request-error", (event) => {
    if (event.target !== document.documentElement) return;
    if (withoutHash(event.detail.request.url.href) !== visitUrl) return;
    visitUrl = null;
  });

  document.addEventListener("turbo:before-fetch-response", (event) => {
    const fetchResponse = event.detail?.fetchResponse;
    if (event.target !== document.documentElement || !fetchResponse) return;
    if (!GATEWAY_ERROR_STATUSES.includes(fetchResponse.statusCode)) return;
    if (visitUrl === null) return;
    // fetch follows redirects, so a redirected visit's location is the final
    // URL. Turbo names no request on this event, so any redirected response
    // during a visit counts; the full load is a GET and resubmits nothing.
    if (!fetchResponse.redirected && withoutHash(fetchResponse.location.href) !== visitUrl) return;
    if (!window.navigator.serviceWorker?.controller) return;

    event.preventDefault();
    window.location.href = fetchResponse.location.href;
  });
}

function withoutHash(url) {
  const parsed = new URL(url);
  parsed.hash = "";
  return parsed.href;
}
