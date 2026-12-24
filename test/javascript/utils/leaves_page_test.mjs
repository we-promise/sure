import assert from "node:assert/strict";
import { test } from "node:test";
import { leavesPage } from "../../../app/javascript/utils/leaves_page.js";

const click = { defaultPrevented: false, button: 0 };

// Minimal stand-ins for a link and the elements around it.
function link({ href = "/accounts", frame, turbo, ...rest } = {}) {
  const attributes = { href, ...rest.attributes };
  return {
    protocol: "https:",
    target: "",
    dataset: {},
    ...rest,
    getAttribute: (name) => attributes[name] ?? null,
    hasAttribute: (name) => name in attributes,
    closest: (selector) => {
      if (selector === "turbo-frame") return frame ?? null;
      return turbo === undefined ? null : { dataset: { turbo } };
    },
  };
}
const frame = (target = null) => ({ getAttribute: () => target });

test("a link aimed at the whole page leaves it", () => {
  assert.equal(leavesPage(link({ frame: frame(), dataset: { turboFrame: "_top" } }), click), true);
  assert.equal(leavesPage(link({ frame: frame("_top") }), click), true);
  assert.equal(leavesPage(link(), click), true);
  assert.equal(leavesPage(link({ frame: frame(), turbo: "false" }), click), true);
});

test("a link that fills a frame does not", () => {
  assert.equal(leavesPage(link({ frame: frame() }), click), false);
  assert.equal(leavesPage(link({ dataset: { turboFrame: "drawer" } }), click), false);
  assert.equal(leavesPage(link({ frame: frame("_top"), dataset: { turboFrame: "modal" } }), click), false);
});

test("a new tab, a download, a jump within the page, or an email does not", () => {
  assert.equal(leavesPage(link({ target: "_blank" }), click), false);
  assert.equal(leavesPage(link({ attributes: { download: "" } }), click), false);
  assert.equal(leavesPage(link({ href: "#details" }), click), false);
  assert.equal(leavesPage(link({ href: "mailto:a@example.com", protocol: "mailto:" }), click), false);
  for (const key of ["metaKey", "ctrlKey", "shiftKey", "altKey"]) {
    assert.equal(leavesPage(link(), { ...click, [key]: true }), false);
  }
});

test("a link that sends a form, or whose click was taken, does not", () => {
  assert.equal(leavesPage(link({ dataset: { turboMethod: "delete" } }), click), false);
  assert.equal(leavesPage(link(), { ...click, defaultPrevented: true }), false);
});
