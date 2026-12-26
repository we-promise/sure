import assert from "node:assert/strict";
import { test } from "node:test";
import { installGatewayErrorReload } from "../../../app/javascript/utils/gateway_error_reload.mjs";

const url = "https://sure.example/accounts";

// A document that records listeners, and a window whose location records
// full page loads. `controlled` says whether a service worker controls it.
function page({ controlled = true } = {}) {
  const listeners = new Map();
  const documentElement = {};
  const document = {
    documentElement,
    addEventListener: (name, handler) => listeners.set(name, handler),
  };
  const window = {
    location: { href: "https://sure.example/" },
    navigator: { serviceWorker: controlled ? { controller: {} } : undefined },
  };
  installGatewayErrorReload(document, window);

  const fire = (name, event) => listeners.get(name)({ target: documentElement, ...event });
  // Turbo dispatches on <html> both for a Drive visit and for any request
  // whose own element (form, frame, link) has left the page.
  const respond = (status, location = url, { redirected = false } = {}) => {
    let prevented = false;
    fire("turbo:before-fetch-response", {
      detail: { fetchResponse: { statusCode: status, location: new URL(location), redirected } },
      preventDefault: () => { prevented = true; },
    });
    return prevented;
  };
  return { fire, respond, window };
}

test("a Drive visit answered by a gateway error is loaded again in full", () => {
  for (const status of [502, 503, 504]) {
    const { fire, respond, window } = page();
    fire("turbo:visit", { detail: { url } });
    assert.equal(respond(status), true, `status ${status}`);
    assert.equal(window.location.href, url, `status ${status}`);
  }
});

// Without a service worker the full load would only show the proxy's page
// again, after a second slow request.
test("a page no service worker controls leaves the gateway error to Turbo", () => {
  const { fire, respond, window } = page({ controlled: false });
  fire("turbo:visit", { detail: { url } });
  assert.equal(respond(503), false);
  assert.equal(window.location.href, "https://sure.example/");
});

test("a visit to an anchor matches its response, which has none", () => {
  const { fire, respond, window } = page();
  fire("turbo:visit", { detail: { url: `${url}#section` } });
  assert.equal(respond(503), true);
  assert.equal(window.location.href, url);
});

test("the app's own responses are left to Turbo", () => {
  for (const status of [200, 404, 422, 500, 501, 505]) {
    const { fire, respond, window } = page();
    fire("turbo:visit", { detail: { url } });
    assert.equal(respond(status), false, `status ${status}`);
    assert.equal(window.location.href, "https://sure.example/");
  }
});

test("a request from a detached form, frame or link with no visit in flight is left to Turbo", () => {
  const { respond, window } = page();
  assert.equal(respond(503), false);
  assert.equal(window.location.href, "https://sure.example/");
});

test("a request for another URL during a visit is left to Turbo", () => {
  const { fire, respond, window } = page();
  fire("turbo:visit", { detail: { url } });
  assert.equal(respond(503, "https://sure.example/transactions"), false);
  assert.equal(window.location.href, "https://sure.example/");
});

// fetch follows redirects, so the response's location is the final URL,
// not the one the visit asked for.
test("a redirected visit answered by a gateway error is loaded again in full", () => {
  const { fire, respond, window } = page();
  fire("turbo:visit", { detail: { url } });
  assert.equal(respond(502, `${url}/`, { redirected: true }), true);
  assert.equal(window.location.href, `${url}/`);
});

test("a redirected response with no visit in flight is left to Turbo", () => {
  const { respond, window } = page();
  assert.equal(respond(502, `${url}/`, { redirected: true }), false);
  assert.equal(window.location.href, "https://sure.example/");
});

test("a finished or failed visit no longer counts", () => {
  const ends = {
    "turbo:load": {},
    "turbo:fetch-request-error": { detail: { request: { url: new URL(url) } } },
  };
  for (const [name, event] of Object.entries(ends)) {
    const { fire, respond, window } = page();
    fire("turbo:visit", { detail: { url } });
    fire(name, event);
    assert.equal(respond(503), false, name);
    assert.equal(window.location.href, "https://sure.example/", name);
  }
});

// A lazy frame or a form can fail on the network while a visit is in flight.
// Turbo dispatches that error on the frame or form, or on <html> once the
// element has left the page.
test("another request's network error leaves the visit in flight", () => {
  const failures = {
    "on its own element": { target: {}, detail: { request: { url: new URL(url) } } },
    "on <html> for another URL": { detail: { request: { url: new URL("https://sure.example/chats") } } },
  };
  for (const [label, event] of Object.entries(failures)) {
    const { fire, respond, window } = page();
    fire("turbo:visit", { detail: { url } });
    fire("turbo:fetch-request-error", event);
    assert.equal(respond(503), true, label);
    assert.equal(window.location.href, url, label);
  }
});

test("a request dispatched on its own element is left to Turbo", () => {
  const { fire, window } = page();
  fire("turbo:visit", { detail: { url } });
  let prevented = false;
  fire("turbo:before-fetch-response", {
    target: {},
    detail: { fetchResponse: { statusCode: 503, location: new URL(url) } },
    preventDefault: () => { prevented = true; },
  });
  assert.equal(prevented, false);
  assert.equal(window.location.href, "https://sure.example/");
});
