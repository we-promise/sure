// The statuses a proxy in front of the app answers while it is down or
// restarting; the service worker answers the same ones with the offline page.
const GATEWAY_ERROR_STATUSES = [502, 503, 504];

// Turbo Drive renders an HTML error response in place, so an installed app
// would show the proxy's page with no browser controls to retry from. A full
// page load is a navigation the service worker can answer instead. Returns
// the URL to load, or null to leave the response to Turbo. Only Drive visits
// are dispatched on <html>; frames, prefetches and form submissions dispatch
// on their own element.
export function gatewayErrorReloadUrl(event, documentElement) {
  const fetchResponse = event.detail?.fetchResponse;
  if (event.target !== documentElement || !fetchResponse) return null;
  if (!GATEWAY_ERROR_STATUSES.includes(fetchResponse.statusCode)) return null;
  return fetchResponse.location.href;
}
