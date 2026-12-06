// Lazy-loads Stimulus controllers from the importmap as they enter the DOM,
// while preventing cold/high-latency races before a lazy controller connects:
// 1. Buffers `input`, `change`, `focus`, `blur`, `toggle`, `keydown`, and
//    non-submit `click` events on elements targeting not-yet-loaded lazy
//    controllers and replays them
//    directly against only the newly registered controller's matching bindings
//    (preserving mouse/keyboard modifiers on synthetic MouseEvent/KeyboardEvent).
// 2. Defers `<form>` submissions (and submitter `click` actions) while any
//    lazy controller attached to or referenced by the form is still loading,
//    replaying submitter click actions before re-submitting once ready.

const CONTROLLER_ATTR = "data-controller";
const ACTION_ATTR = "data-action";
const ACTION_OPTION_PATTERN = /:(capture|once|passive|prevent|self|stop)(?=$|:)/g;
const FORM_ANCESTOR_EVENTS = new Set(["submit", "turbo:submit-start"]);
const FORM_CONTROL_EVENTS = new Set([
  "submit",
  "turbo:submit-start",
  "change",
  "input",
]);
const SUBMITTER_EVENTS = new Set([
  "click",
  "submit",
  "turbo:submit-start",
  "change",
  "input",
]);
const NAVIGATION_KEYS = new Set([
  "ArrowDown",
  "ArrowUp",
  "ArrowLeft",
  "ArrowRight",
  "Home",
  "End",
  "Enter",
  "Escape",
]);
const ARROW_OR_BOUNDARY_SCROLL_KEYS = new Set([
  "ArrowDown",
  "ArrowUp",
  "Home",
  "End",
]);
const NON_BUBBLING_BUFFERED_EVENTS = new Set(["focus", "blur", "toggle"]);
const NATIVE_CLICKABLE_SELECTOR = "button, a[href], summary";
const INTERACTIVE_KEY_WIDGET_SELECTOR =
  "button, [role='button'], [aria-haspopup], [role='combobox'], [role='listbox'], [role='option'], [role='tab'], [role='slider'], [role='separator']";
const MAX_BUFFERED_EVENTS_PER_CONTROLLER = 50;
const STIMULUS_KEY_FILTER_MAP = {
  enter: "Enter",
  tab: "Tab",
  esc: "Escape",
  space: " ",
  up: "ArrowUp",
  down: "ArrowDown",
  left: "ArrowLeft",
  right: "ArrowRight",
  home: "Home",
  end: "End",
  page_up: "PageUp",
  page_down: "PageDown",
};
const MODIFIER_FILTER_KEYS = {
  alt: "altKey",
  ctrl: "ctrlKey",
  meta: "metaKey",
  shift: "shiftKey",
};

let cachedImportmapScript = null;
let cachedImportmapImports = {};

function getImportmapImports() {
  const script = document.querySelector("script[type=importmap]");
  if (!script) return {};

  if (script !== cachedImportmapScript) {
    cachedImportmapScript = script;
    try {
      cachedImportmapImports =
        JSON.parse(script.textContent || "{}").imports || {};
    } catch {
      cachedImportmapImports = {};
    }
  }

  return cachedImportmapImports;
}

function moduleNameFor(under, identifier) {
  return `${under}/${identifier.replace(/--/g, "/").replace(/-/g, "_")}_controller`;
}

function splitTokens(value) {
  if (!value) return [];
  return value.trim().split(/\s+/).filter(Boolean);
}

function defaultEventNameFor(element) {
  switch (element.tagName) {
    case "A":
    case "BUTTON":
      return "click";
    case "FORM":
      return "submit";
    case "DETAILS":
      return "toggle";
    case "SELECT":
      return "change";
    case "TEXTAREA":
      return "input";
    case "INPUT":
      return ["submit", "button", "reset", "image"].includes(element.type)
        ? "click"
        : "input";
    default:
      return "click";
  }
}

function parseEventPart(eventPart, element) {
  if (!eventPart) {
    return { eventName: defaultEventNameFor(element), keyFilter: null };
  }
  const stripped = eventPart.replace(ACTION_OPTION_PATTERN, "");
  const dotIndex = stripped.indexOf(".");
  if (dotIndex === -1) {
    return { eventName: stripped, keyFilter: null };
  }
  return {
    eventName: stripped.slice(0, dotIndex),
    keyFilter: stripped.slice(dotIndex + 1) || null,
  };
}

function matchesKeyFilter(keyFilter, event) {
  if (!keyFilter) return true;
  const parts = keyFilter.toLowerCase().split("+").filter(Boolean);
  for (const part of parts) {
    if (Object.hasOwn(MODIFIER_FILTER_KEYS, part)) {
      if (!event[MODIFIER_FILTER_KEYS[part]]) return false;
      continue;
    }
    const expectedKey = STIMULUS_KEY_FILTER_MAP[part];
    if (expectedKey) {
      if (event.key !== expectedKey) return false;
    } else if ((event.key || "").toLowerCase() !== part) {
      return false;
    }
  }
  return true;
}

function isEditableControl(element) {
  return (
    element instanceof HTMLInputElement ||
    element instanceof HTMLTextAreaElement ||
    element instanceof HTMLSelectElement ||
    element.isContentEditable
  );
}

function parseActionTokens(element) {
  const tokens = splitTokens(element.getAttribute(ACTION_ATTR));
  const actions = [];

  for (const token of tokens) {
    const arrowIndex = token.indexOf("->");
    let eventPart = "";
    let handlerPart = token;

    if (arrowIndex !== -1) {
      eventPart = token.slice(0, arrowIndex);
      handlerPart = token.slice(arrowIndex + 2);
    }

    // Ignore @window / @document global descriptors for element-level replay.
    if (eventPart.includes("@")) continue;

    const hashIndex = handlerPart.indexOf("#");
    if (hashIndex <= 0) continue;

    const identifier = handlerPart.slice(0, hashIndex);
    const rawMethodPart = handlerPart.slice(hashIndex + 1);
    const methodName = rawMethodPart.replace(ACTION_OPTION_PATTERN, "");
    if (!methodName) continue;

    const prevent = /:prevent(?=$|:|->)/.test(token);
    const { eventName, keyFilter } = parseEventPart(eventPart, element);
    actions.push({ eventName, keyFilter, identifier, methodName, prevent });
  }

  return actions;
}

function hasControllerAncestor(element, identifier) {
  for (let current = element; current; current = current.parentElement) {
    if (splitTokens(current.getAttribute(CONTROLLER_ATTR)).includes(identifier)) {
      return true;
    }
  }
  return false;
}

function snapshotControlState(target) {
  if (target instanceof HTMLInputElement) {
    if (target.type === "checkbox" || target.type === "radio") {
      return { kind: "checked", checked: target.checked };
    }
    if (target.type === "file") {
      return null;
    }
    return { kind: "value", value: target.value };
  }
  if (target instanceof HTMLTextAreaElement) {
    return { kind: "value", value: target.value };
  }
  if (target instanceof HTMLSelectElement) {
    return {
      kind: "select",
      selected: Array.from(target.options, (option) => option.selected),
    };
  }
  return null;
}

function restoreControlState(target, snapshot) {
  if (!snapshot) return;
  if (snapshot.kind === "checked") {
    target.checked = snapshot.checked;
  } else if (snapshot.kind === "value") {
    target.value = snapshot.value;
  } else if (snapshot.kind === "select") {
    Array.from(target.options).forEach((option, index) => {
      if (index < snapshot.selected.length) {
        option.selected = snapshot.selected[index];
      }
    });
  }
}

function createSyntheticEvent(type, target, currentTarget, eventInit = null) {
  let synthetic;
  if (type === "click") {
    synthetic = new MouseEvent(type, {
      bubbles: false,
      cancelable: true,
      ...(eventInit || {}),
    });
  } else if (type === "keydown") {
    synthetic = new KeyboardEvent(type, {
      bubbles: false,
      cancelable: true,
      ...(eventInit || {}),
    });
  } else if (type === "focus" || type === "blur") {
    synthetic = new FocusEvent(type, {
      bubbles: false,
      cancelable: false,
      ...(eventInit || {}),
    });
  } else if (type === "toggle") {
    synthetic =
      typeof ToggleEvent === "function"
        ? new ToggleEvent(type, {
            bubbles: false,
            cancelable: false,
            ...(eventInit || {}),
          })
        : new Event(type, { bubbles: false, cancelable: false });
  } else {
    synthetic = new Event(type, { bubbles: false, cancelable: true });
  }
  Object.defineProperty(synthetic, "target", {
    value: target,
    enumerable: true,
    configurable: true,
  });
  Object.defineProperty(synthetic, "currentTarget", {
    value: currentTarget,
    enumerable: true,
    configurable: true,
  });
  return synthetic;
}

function parseActionParams(element, identifier) {
  const params = {};
  const prefix = `data-${identifier}-`;
  const suffix = "-param";

  for (const attr of element.attributes) {
    if (!attr.name.startsWith(prefix) || !attr.name.endsWith(suffix)) continue;
    const rawKey = attr.name.slice(prefix.length, -suffix.length);
    if (!rawKey) continue;

    const camelKey = rawKey.replace(/-([a-z])/g, (_, ch) => ch.toUpperCase());
    try {
      params[camelKey] = JSON.parse(attr.value);
    } catch {
      params[camelKey] = attr.value;
    }
  }

  return params;
}

export function lazyLoadControllersFrom(under, application, element = document) {
  const loadingPromises = new Map();
  const bufferedEvents = new Map();
  const pendingSubmits = new WeakSet();
  const suppressedFormSubmits = new WeakSet();

  const isRegistered = (identifier) =>
    Boolean(application.router?.modulesByIdentifier?.has(identifier));

  const isWithinScope = (node) =>
    element === document || (node instanceof Node && element.contains(node));

  const canLoadController = (identifier) => {
    const imports = getImportmapImports();
    return Object.hasOwn(imports, moduleNameFor(under, identifier));
  };

  const enqueueBufferedEvent = (
    identifier,
    actionElement,
    target,
    type,
    eventInit = null,
    detailsOpen = undefined,
  ) => {
    let queue = bufferedEvents.get(identifier);
    if (!queue) {
      queue = [];
      bufferedEvents.set(identifier, queue);
    }

    if (type === "keydown") {
      if (eventInit?.repeat) {
        for (let i = queue.length - 1; i >= 0; i -= 1) {
          const entry = queue[i];
          if (
            entry.actionElement !== actionElement ||
            entry.target !== target ||
            entry.type !== "keydown"
          ) {
            continue;
          }
          if (
            entry.eventInit?.key === eventInit.key &&
            entry.eventInit?.altKey === eventInit.altKey &&
            entry.eventInit?.ctrlKey === eventInit.ctrlKey &&
            entry.eventInit?.metaKey === eventInit.metaKey &&
            entry.eventInit?.shiftKey === eventInit.shiftKey
          ) {
            return;
          }
          break;
        }
      }
      if (queue.length >= MAX_BUFFERED_EVENTS_PER_CONTROLLER) {
        queue.shift();
      }
      queue.push({ actionElement, target, type, eventInit });
      return;
    }

    const existingIndex = queue.findIndex(
      (entry) =>
        entry.actionElement === actionElement &&
        entry.target === target &&
        entry.type === type,
    );
    if (existingIndex !== -1) {
      queue.splice(existingIndex, 1);
    }
    queue.push({ actionElement, target, type, eventInit, detailsOpen });
  };

  const invokeControllerBindings = (
    identifier,
    actionElement,
    target,
    type,
    eventInit = null,
  ) => {
    let prevented = false;
    const mod = application.router?.modulesByIdentifier?.get(identifier);
    if (mod && Array.isArray(mod.contexts)) {
      let invokedViaBindings = false;
      for (const context of mod.contexts) {
        const bindings = context.bindingObserver?.bindings;
        if (!Array.isArray(bindings)) continue;

        for (const binding of bindings) {
          const action = binding.action;
          if (
            action?.element === actionElement &&
            action?.eventName === type &&
            action?.eventTarget === actionElement
          ) {
            invokedViaBindings = true;
            const synthetic = createSyntheticEvent(
              type,
              target,
              actionElement,
              eventInit,
            );
            binding.handleEvent(synthetic);
            if (synthetic.defaultPrevented) prevented = true;
          }
        }
      }
      if (invokedViaBindings) return prevented;
    }

    // Fallback using public Stimulus APIs if internal bindings are unavailable.
    const matchingActions = parseActionTokens(actionElement).filter(
      (action) =>
        action.identifier === identifier &&
        action.eventName === type &&
        (type !== "keydown" ||
          matchesKeyFilter(action.keyFilter, eventInit || {})),
    );
    if (matchingActions.length === 0) return prevented;

    const params = parseActionParams(actionElement, identifier);
    for (let current = actionElement; current; current = current.parentElement) {
      if (!splitTokens(current.getAttribute(CONTROLLER_ATTR)).includes(identifier)) {
        continue;
      }
      const controller = application.getControllerForElementAndIdentifier(
        current,
        identifier,
      );
      if (!controller) continue;

      for (const { methodName, prevent } of matchingActions) {
        if (typeof controller[methodName] !== "function") continue;
        const synthetic = createSyntheticEvent(
          type,
          target,
          actionElement,
          eventInit,
        );
        if (prevent) synthetic.preventDefault();
        Object.defineProperty(synthetic, "params", {
          value: params,
          enumerable: true,
          configurable: true,
        });
        controller[methodName](synthetic);
        if (synthetic.defaultPrevented) prevented = true;
      }
    }
    return prevented;
  };

  const replayBufferedEvents = (identifier) => {
    const entries = bufferedEvents.get(identifier);
    if (!entries || entries.length === 0) return;

    bufferedEvents.delete(identifier);
    const initialStates = new Map();
    for (const { target } of entries) {
      if (target.isConnected && !initialStates.has(target)) {
        initialStates.set(target, snapshotControlState(target));
      }
    }

    const suppressedClicks = new WeakSet();
    let lastReplayedTarget = null;
    for (const {
      actionElement,
      target,
      type,
      eventInit,
      detailsOpen,
    } of entries) {
      if (!actionElement.isConnected || !target.isConnected) continue;

      if (type === "click") {
        const clickable = target.closest(NATIVE_CLICKABLE_SELECTOR);
        if (clickable && suppressedClicks.has(clickable)) continue;
      }

      if (
        type === "toggle" &&
        typeof detailsOpen === "boolean" &&
        target instanceof HTMLDetailsElement &&
        target.open !== detailsOpen
      ) {
        target.open = detailsOpen;
      }

      // Restore a target's pre-replay live state only after another target's
      // handler has run, so peer-field replays (e.g. total -> per-share) cannot
      // clobber later edits while single-target edit sequences never revert.
      if (lastReplayedTarget !== null && target !== lastReplayedTarget) {
        restoreControlState(target, initialStates.get(target));
      }
      lastReplayedTarget = target;

      try {
        const prevented = invokeControllerBindings(
          identifier,
          actionElement,
          target,
          type,
          eventInit,
        );
        if (prevented && type === "keydown") {
          if (eventInit?.key === "Enter" || eventInit?.key === " ") {
            const clickable = target.closest(NATIVE_CLICKABLE_SELECTOR);
            if (clickable) suppressedClicks.add(clickable);
          }
          if (eventInit?.key === "Enter") {
            const ownerForm =
              ("form" in target && target.form instanceof HTMLFormElement
                ? target.form
                : null) || target.closest("form");
            if (ownerForm && pendingSubmits.has(ownerForm)) {
              suppressedFormSubmits.add(ownerForm);
            }
          }
        }
      } catch (error) {
        console.error(
          `Failed to replay buffered ${type} event for controller: ${identifier}`,
          error,
        );
      }
    }
  };

  const loadController = (identifier) => {
    const existing = loadingPromises.get(identifier);
    if (existing) return existing;

    if (isRegistered(identifier)) return Promise.resolve(true);

    if (!canLoadController(identifier)) return Promise.resolve(false);

    const moduleName = moduleNameFor(under, identifier);
    const promise = import(moduleName)
      .then((module) => {
        if (!module.default) {
          bufferedEvents.delete(identifier);
          return false;
        }
        if (!isRegistered(identifier)) {
          application.register(identifier, module.default);
        }
        return Promise.resolve(true);
      })
      .then((loaded) => {
        if (loaded) {
          replayBufferedEvents(identifier);
        } else {
          bufferedEvents.delete(identifier);
        }
        loadingPromises.delete(identifier);
        return loaded;
      })
      .catch((error) => {
        bufferedEvents.delete(identifier);
        loadingPromises.delete(identifier);
        console.error(`Failed to autoload controller: ${identifier}`, error);
        return false;
      });

    loadingPromises.set(identifier, promise);
    return promise;
  };

  const loadControllersOnElement = (target) => {
    if (!(target instanceof Element)) return;

    for (const identifier of splitTokens(target.getAttribute(CONTROLLER_ATTR))) {
      loadController(identifier);
    }
  };

  const loadControllersInTree = (root) => {
    if (root instanceof Element) {
      loadControllersOnElement(root);
    }
    if (root && typeof root.querySelectorAll === "function") {
      root.querySelectorAll(`[${CONTROLLER_ATTR}]`).forEach(loadControllersOnElement);
    }
  };

  const bufferActionEvent = (event) => {
    if (!(event.target instanceof Element)) return;
    if (!isWithinScope(event.target)) return;

    let eventInit = null;
    let detailsOpen;
    if (event.type === "focus" || event.type === "blur") {
      eventInit = { relatedTarget: event.relatedTarget ?? null };
    } else if (event.type === "toggle") {
      if (
        typeof event.oldState === "string" ||
        typeof event.newState === "string"
      ) {
        eventInit = {
          ...(typeof event.oldState === "string"
            ? { oldState: event.oldState }
            : {}),
          ...(typeof event.newState === "string"
            ? { newState: event.newState }
            : {}),
        };
      }
      if (event.target instanceof HTMLDetailsElement) {
        detailsOpen = event.target.open;
      }
    }

    const traverseAncestors = !NON_BUBBLING_BUFFERED_EVENTS.has(event.type);
    for (let current = event.target; current; current = current.parentElement) {
      if (current.hasAttribute(ACTION_ATTR)) {
        const matchedIdentifiers = new Set();
        for (const { eventName, identifier } of parseActionTokens(current)) {
          if (eventName !== event.type) continue;
          if (matchedIdentifiers.has(identifier)) continue;
          if (isRegistered(identifier) || !canLoadController(identifier)) continue;
          if (!hasControllerAncestor(current, identifier)) continue;

          matchedIdentifiers.add(identifier);
          loadController(identifier);
          enqueueBufferedEvent(
            identifier,
            current,
            event.target,
            event.type,
            eventInit,
            detailsOpen,
          );
        }
      }
      if (!traverseAncestors) break;
    }
  };

  const bufferKeydownUntilReady = (event) => {
    if (event.defaultPrevented || event.isComposing) return;
    if (!(event.target instanceof Element)) return;
    if (!isWithinScope(event.target)) return;

    const editable = isEditableControl(event.target);
    if (editable && !NAVIGATION_KEYS.has(event.key)) return;

    const pendingKeyTargets = [];
    for (let current = event.target; current; current = current.parentElement) {
      if (!current.hasAttribute(ACTION_ATTR)) continue;

      const matchedIdentifiers = new Set();
      for (const { eventName, keyFilter, identifier } of parseActionTokens(
        current,
      )) {
        if (eventName !== "keydown") continue;
        if (!matchesKeyFilter(keyFilter, event)) continue;
        if (matchedIdentifiers.has(identifier)) continue;
        if (isRegistered(identifier) || !canLoadController(identifier)) continue;
        if (!hasControllerAncestor(current, identifier)) continue;

        matchedIdentifiers.add(identifier);
        pendingKeyTargets.push({ actionElement: current, identifier });
      }
    }
    if (pendingKeyTargets.length === 0) return;

    // Prevent default page scrolling only when focus is directly on a matched
    // keydown target or an interactive widget control (not arbitrary content
    // wrapped by an ancestor listener like sortable-list), and leave Space on
    // native <button>/<a href>/<summary> untouched so native activation stays intact.
    if (!editable) {
      const isNativeClickable = Boolean(
        event.target.closest(NATIVE_CLICKABLE_SELECTOR),
      );
      const isDirectOrWidgetTarget =
        pendingKeyTargets.some(({ actionElement }) => actionElement === event.target) ||
        Boolean(event.target.closest(INTERACTIVE_KEY_WIDGET_SELECTOR));
      if (
        isDirectOrWidgetTarget &&
        (ARROW_OR_BOUNDARY_SCROLL_KEYS.has(event.key) ||
          (event.key === " " && !isNativeClickable))
      ) {
        event.preventDefault();
      }
    }

    const keyEventInit = {
      key: event.key,
      code: event.code,
      altKey: event.altKey,
      ctrlKey: event.ctrlKey,
      metaKey: event.metaKey,
      shiftKey: event.shiftKey,
      repeat: event.repeat,
    };

    for (const { actionElement, identifier } of pendingKeyTargets) {
      loadController(identifier);
      enqueueBufferedEvent(
        identifier,
        actionElement,
        event.target,
        "keydown",
        keyEventInit,
      );
    }
  };

  const collectPendingControllersForForm = (form, submitter) => {
    const candidates = new Set();

    const addFromControllerAttr = (el) => {
      for (const identifier of splitTokens(el.getAttribute(CONTROLLER_ATTR))) {
        candidates.add(identifier);
      }
    };

    const addFromActionAttr = (el, allowedEvents) => {
      for (const { eventName, identifier } of parseActionTokens(el)) {
        if (
          allowedEvents.has(eventName) &&
          hasControllerAncestor(el, identifier)
        ) {
          candidates.add(identifier);
        }
      }
    };

    addFromControllerAttr(form);
    addFromActionAttr(form, FORM_CONTROL_EVENTS);

    for (
      let ancestor = form.parentElement;
      ancestor;
      ancestor = ancestor.parentElement
    ) {
      addFromActionAttr(ancestor, FORM_ANCESTOR_EVENTS);
    }

    form.querySelectorAll(`[${CONTROLLER_ATTR}]`).forEach(addFromControllerAttr);
    form.querySelectorAll(`[${ACTION_ATTR}]`).forEach((el) => {
      addFromActionAttr(el, FORM_CONTROL_EVENTS);
    });

    for (const control of form.elements) {
      if (!(control instanceof Element)) continue;
      addFromControllerAttr(control);
      addFromActionAttr(control, FORM_CONTROL_EVENTS);
    }

    if (submitter instanceof Element) {
      addFromControllerAttr(submitter);
      addFromActionAttr(submitter, SUBMITTER_EVENTS);
    }

    for (const [identifier, entries] of bufferedEvents.entries()) {
      if (
        entries.some(
          (entry) =>
            form.contains(entry.target) ||
            ("form" in entry.target && entry.target.form === form),
        )
      ) {
        candidates.add(identifier);
      }
    }

    return [...candidates].filter(
      (identifier) =>
        (!isRegistered(identifier) || loadingPromises.has(identifier)) &&
        canLoadController(identifier),
    );
  };

  const bufferClickUntilReady = (event) => {
    if (event.defaultPrevented || event.button !== 0) return;
    if (!(event.target instanceof Element)) return;
    if (!isWithinScope(event.target)) return;

    const pendingClickTargets = [];
    for (let current = event.target; current; current = current.parentElement) {
      if (!current.hasAttribute(ACTION_ATTR)) continue;

      const matchedIdentifiers = new Set();
      for (const { eventName, identifier } of parseActionTokens(current)) {
        if (eventName !== "click") continue;
        if (matchedIdentifiers.has(identifier)) continue;
        if (isRegistered(identifier) || !canLoadController(identifier)) continue;
        if (!hasControllerAncestor(current, identifier)) continue;

        matchedIdentifiers.add(identifier);
        pendingClickTargets.push({ actionElement: current, identifier });
      }
    }
    if (pendingClickTargets.length === 0) return;

    const clickableControl = event.target.closest("button, input, a[href]");
    if (clickableControl && "disabled" in clickableControl && clickableControl.disabled) {
      return;
    }

    const clickEventInit = {
      altKey: event.altKey,
      ctrlKey: event.ctrlKey,
      metaKey: event.metaKey,
      shiftKey: event.shiftKey,
      button: event.button,
      buttons: event.buttons,
    };

    const isSubmitter =
      clickableControl instanceof HTMLButtonElement
        ? clickableControl.type === "submit" &&
          clickableControl.form instanceof HTMLFormElement
        : clickableControl instanceof HTMLInputElement
          ? (clickableControl.type === "submit" ||
              clickableControl.type === "image") &&
            clickableControl.form instanceof HTMLFormElement
          : false;

    if (isSubmitter) {
      const form = clickableControl.form;
      const clickTarget = event.target;

      event.preventDefault();
      event.stopImmediatePropagation();

      if (pendingSubmits.has(form)) return;
      suppressedFormSubmits.delete(form);
      pendingSubmits.add(form);

      const pendingIds = [
        ...new Set([
          ...pendingClickTargets.map((item) => item.identifier),
          ...collectPendingControllersForForm(form, clickableControl),
        ]),
      ];

      Promise.all(pendingIds.map((identifier) => loadController(identifier))).then(
        (results) => {
          const wasSuppressed = suppressedFormSubmits.delete(form);
          pendingSubmits.delete(form);
          if (
            wasSuppressed ||
            !results.every(Boolean) ||
            !form.isConnected ||
            !clickableControl.isConnected ||
            clickableControl.form !== form ||
            clickableControl.disabled
          ) {
            return;
          }

          let prevented = false;
          for (const { actionElement, identifier } of pendingClickTargets) {
            if (!actionElement.isConnected) continue;
            const replayTarget = clickTarget.isConnected
              ? clickTarget
              : actionElement;
            try {
              if (
                invokeControllerBindings(
                  identifier,
                  actionElement,
                  replayTarget,
                  "click",
                  clickEventInit,
                )
              ) {
                prevented = true;
              }
            } catch (error) {
              prevented = true;
              console.error(
                `Failed to replay buffered click event for controller: ${identifier}`,
                error,
              );
            }
          }

          if (
            prevented ||
            !form.isConnected ||
            !clickableControl.isConnected ||
            clickableControl.form !== form ||
            clickableControl.disabled
          ) {
            return;
          }
          form.requestSubmit(clickableControl);
        },
      );
      return;
    }

    // Leave real link navigation (including Cmd/Ctrl/Shift/Alt-click) untouched;
    // buffer non-submit button/control clicks with modifier state preserved.
    if (clickableControl instanceof HTMLAnchorElement) return;

    for (const { actionElement, identifier } of pendingClickTargets) {
      loadController(identifier);
      enqueueBufferedEvent(
        identifier,
        actionElement,
        event.target,
        "click",
        clickEventInit,
      );
    }
  };

  const deferSubmitUntilReady = (event) => {
    const form = event.target;
    if (!(form instanceof HTMLFormElement)) return;
    if (!isWithinScope(form)) return;

    const pendingIds = collectPendingControllersForForm(form, event.submitter);
    if (pendingIds.length === 0) return;

    event.preventDefault();
    event.stopImmediatePropagation();

    if (pendingSubmits.has(form)) return;
    suppressedFormSubmits.delete(form);
    pendingSubmits.add(form);

    const submitter = event.submitter;
    Promise.all(pendingIds.map((identifier) => loadController(identifier))).then(
      (results) => {
        const wasSuppressed = suppressedFormSubmits.delete(form);
        pendingSubmits.delete(form);
        if (wasSuppressed || !results.every(Boolean) || !form.isConnected) return;

        if (submitter) {
          if (
            !submitter.isConnected ||
            submitter.form !== form ||
            submitter.disabled
          ) {
            return;
          }
          form.requestSubmit(submitter);
        } else {
          form.requestSubmit();
        }
      },
    );
  };

  window.addEventListener("input", bufferActionEvent, { capture: true });
  window.addEventListener("change", bufferActionEvent, { capture: true });
  window.addEventListener("focus", bufferActionEvent, { capture: true });
  window.addEventListener("blur", bufferActionEvent, { capture: true });
  window.addEventListener("toggle", bufferActionEvent, { capture: true });
  window.addEventListener("keydown", bufferKeydownUntilReady, { capture: true });
  window.addEventListener("click", bufferClickUntilReady, { capture: true });
  window.addEventListener("submit", deferSubmitUntilReady, { capture: true });

  const observer = new MutationObserver((mutations) => {
    for (const mutation of mutations) {
      if (mutation.type === "attributes") {
        loadControllersOnElement(mutation.target);
      } else if (mutation.type === "childList") {
        mutation.addedNodes.forEach(loadControllersInTree);
      }
    }
  });

  const originalDisconnect = observer.disconnect.bind(observer);
  observer.disconnect = () => {
    window.removeEventListener("input", bufferActionEvent, { capture: true });
    window.removeEventListener("change", bufferActionEvent, { capture: true });
    window.removeEventListener("focus", bufferActionEvent, { capture: true });
    window.removeEventListener("blur", bufferActionEvent, { capture: true });
    window.removeEventListener("toggle", bufferActionEvent, { capture: true });
    window.removeEventListener("keydown", bufferKeydownUntilReady, { capture: true });
    window.removeEventListener("click", bufferClickUntilReady, { capture: true });
    window.removeEventListener("submit", deferSubmitUntilReady, { capture: true });
    bufferedEvents.clear();
    originalDisconnect();
  };

  observer.observe(element, {
    attributeFilter: [CONTROLLER_ATTR],
    subtree: true,
    childList: true,
  });

  loadControllersInTree(element);
  return observer;
}
