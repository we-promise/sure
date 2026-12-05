import assert from "node:assert/strict";
import { test } from "node:test";
import { gatewayErrorReloadUrl } from "../../../app/javascript/utils/gateway_error_reload.mjs";

// Turbo dispatches a Drive visit's turbo:before-fetch-response on <html>;
// frames, prefetched links and form submissions dispatch on their own element.
const html = {};
const frame = {};
const url = "https://sure.example/accounts";

const event = (status, target = html) => ({
  target,
  detail: { fetchResponse: { statusCode: status, location: new URL(url) } },
});

test("a Drive visit answered by a gateway error reloads the page in full", () => {
  for (const status of [502, 503, 504]) {
    assert.equal(gatewayErrorReloadUrl(event(status), html), url, `status ${status}`);
  }
});

test("the app's own responses are left to Turbo", () => {
  for (const status of [200, 404, 422, 500, 501, 505]) {
    assert.equal(gatewayErrorReloadUrl(event(status), html), null, `status ${status}`);
  }
});

test("frames, prefetches and form submissions are left to Turbo", () => {
  assert.equal(gatewayErrorReloadUrl(event(503, frame), html), null);
});
