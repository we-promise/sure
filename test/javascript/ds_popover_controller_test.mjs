import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { test } from "node:test";
import vm from "node:vm";

const source = (await readFile(new URL("../../app/components/DS/popover_controller.js", import.meta.url), "utf8"))
  .replace(/^import [\s\S]*?;\n/gm, "")
  .replace("export default class extends Controller", "globalThis.PopoverController = class extends Controller");

// A lazy popover, connected and closed; `frames` collects each <turbo-frame> it mounts.
function lazyPopover() {
  const frames = [];
  const node = () => ({
    attributes: {},
    children: [],
    setAttribute(name, value) {
      this.attributes[name] = value;
    },
    append(...nodes) {
      this.children.push(...nodes);
    },
  });
  const listeners = { addEventListener() {}, removeEventListener() {} };
  const document = { ...listeners, createElement: node };

  const context = vm.createContext({ Controller: class {}, document });
  vm.runInContext(source, context);

  const popover = new context.PopoverController();
  popover.element = listeners;
  popover.buttonTarget = listeners;
  popover.contentTarget = { classList: { contains: (name) => name === "hidden" } };
  popover.hasFrameTarget = true;
  popover.frameTarget = {
    childElementCount: 0,
    replaceChildren(frame) {
      this.childElementCount = 1;
      frames.push(frame);
    },
  };
  popover.frameIdValue = "tag_dropdown";
  popover.frameSrcValue = "/tag/dropdown?entry_id=1";
  popover.connect();

  return { popover, frames };
}

test("mounts the frame on the first open and keeps it on the next ones", () => {
  const { popover, frames } = lazyPopover();

  popover.mountFrame();
  popover.mountFrame();

  assert.equal(frames.length, 1);
  assert.equal(frames[0].id, "tag_dropdown");
  assert.equal(frames[0].attributes.src, "/tag/dropdown?entry_id=1");
});

test("mounts a new frame on the next open after a submission ends", () => {
  const { popover, frames } = lazyPopover();
  popover.mountFrame();

  popover.submitStarted();
  popover.submitEnded();
  popover.mountFrame();
  popover.mountFrame();

  assert.equal(frames.length, 2);
});

test("keeps the frame while another submission is pending", () => {
  const { popover, frames } = lazyPopover();
  popover.mountFrame();

  popover.submitStarted();
  popover.submitStarted();
  popover.submitEnded();
  popover.mountFrame();
  assert.equal(frames.length, 1);

  popover.submitEnded();
  popover.mountFrame();
  assert.equal(frames.length, 2);
});

test("mounts a frame in an emptied slot even with a submission pending, and refreshes it later", () => {
  const { popover, frames } = lazyPopover();
  popover.mountFrame();

  // A morph empties the slot while a submission is pending; its submit-end
  // never reaches the panel.
  popover.submitStarted();
  popover.frameTarget.childElementCount = 0;
  popover.mountFrame();
  assert.equal(frames.length, 2);

  popover.submitStarted();
  popover.submitEnded();
  popover.mountFrame();
  assert.equal(frames.length, 3);
});
