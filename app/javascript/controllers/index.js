// Import and register all controllers from the importmap under controllers/*

import { eagerLoadControllersFrom } from "@hotwired/stimulus-loading";
import { application } from "controllers/application";

// Eager load interactive controllers defined under controllers/**/*_controller
eagerLoadControllersFrom("controllers", application);

// Lazy load D3 chart controllers defined under chart_controllers/**/*_controller
// only when matching elements enter the DOM, so non-chart pages do not download
// or parse D3. We avoid @hotwired/stimulus-loading's lazyLoadControllersFrom
// because it tries to import every unregistered data-controller name (including
// still-resolving eager controllers under controllers/).
const CONTROLLER_ATTR = "data-controller";
const LAZY_UNDER = "chart_controllers";
const LAZY_PATH_PATTERN = new RegExp(`^${LAZY_UNDER}/.*_controller$`);
const D3_PRELOAD_PATTERN =
  /^(?:d3(?:$|-(?!sankey$))|delaunator$|internmap$|robust-predicates$)/;
const SANKEY_PRELOAD_PATTERN =
  /^(?:d3-sankey$|utils\/sankey_(?:zoom|labels|align|subcategories)$)/;
const SANKEY_CONTROLLERS = new Set(["sankey-chart", "preview-sankey-chart"]);
const CHART_BASE_DEPENDENCIES = {
  "net-worth-chart": ["chart_controllers/time_series_chart_controller"],
};

function parseImportmapImports() {
  const script = document.querySelector('script[type="importmap"]');
  if (!script?.textContent) {
    console.error(
      "Missing importmap script; lazy chart controllers will not load",
    );
    return {};
  }

  try {
    return JSON.parse(script.textContent).imports || {};
  } catch (error) {
    console.error("Failed to parse importmap JSON", error);
    return {};
  }
}

function controllerIdentifier(path) {
  return path
    .replace(new RegExp(`^${LAZY_UNDER}/`), "")
    .replace(/_controller$/, "")
    .replace(/\//g, "--")
    .replace(/_/g, "-");
}

function canRegisterController(identifier) {
  return !application.router.modulesByIdentifier.has(identifier);
}

const importmapImports = parseImportmapImports();
const lazyControllerPaths = new Map();
const d3PreloadUrls = [];
const sankeyPreloadUrls = [];

for (const [specifier, url] of Object.entries(importmapImports)) {
  if (LAZY_PATH_PATTERN.test(specifier)) {
    lazyControllerPaths.set(controllerIdentifier(specifier), specifier);
  } else if (D3_PRELOAD_PATTERN.test(specifier)) {
    d3PreloadUrls.push(url);
  } else if (SANKEY_PRELOAD_PATTERN.test(specifier)) {
    sankeyPreloadUrls.push(url);
  }
}

const preloadedUrls = new Set();

function preloadModuleUrls(urls) {
  const head = document.head;
  if (!head || urls.length === 0) return;

  const existingHrefs = new Set(
    Array.from(head.querySelectorAll('link[rel="modulepreload"]'), (link) =>
      link.getAttribute("href"),
    ),
  );
  const fragment = document.createDocumentFragment();

  for (const url of urls) {
    if (!url || preloadedUrls.has(url)) continue;
    preloadedUrls.add(url);
    if (existingHrefs.has(url)) continue;

    const link = document.createElement("link");
    link.rel = "modulepreload";
    link.href = url;
    fragment.appendChild(link);
  }

  if (fragment.childNodes.length > 0) {
    head.appendChild(fragment);
  }
}

function preloadChartDependencies(identifier) {
  // Flatten the cold-cache D3 import waterfall on chart pages by kicking off
  // parallel modulepreloads as soon as the first chart controller is requested,
  // while keeping non-chart pages completely free of D3 preloads.
  preloadModuleUrls(d3PreloadUrls);

  if (SANKEY_CONTROLLERS.has(identifier)) {
    preloadModuleUrls(sankeyPreloadUrls);
  }

  const baseSpecifiers = CHART_BASE_DEPENDENCIES[identifier];
  if (baseSpecifiers) {
    preloadModuleUrls(
      baseSpecifiers.map((specifier) => importmapImports[specifier]),
    );
  }
}

const loadingControllers = new Set();

function loadLazyController(identifier) {
  const path = lazyControllerPaths.get(identifier);
  if (!path || !canRegisterController(identifier)) return;
  if (loadingControllers.has(identifier)) return;

  preloadChartDependencies(identifier);
  loadingControllers.add(identifier);

  import(path)
    .then((module) => {
      if (canRegisterController(identifier) && module?.default) {
        application.register(identifier, module.default);
      }
    })
    .catch((error) => {
      console.error(
        `Failed to lazy-load chart controller: ${identifier} (${path})`,
        error,
      );
    })
    .finally(() => {
      loadingControllers.delete(identifier);
    });
}

function loadLazyControllersOn(element) {
  const attr = element.getAttribute(CONTROLLER_ATTR);
  if (!attr) return;

  for (const identifier of attr.split(/\s+/)) {
    if (lazyControllerPaths.has(identifier)) {
      loadLazyController(identifier);
    }
  }
}

function scanForLazyControllers(root) {
  if (root instanceof Element) {
    if (root.hasAttribute(CONTROLLER_ATTR)) {
      loadLazyControllersOn(root);
    }
    if (root.firstElementChild) {
      for (const element of root.querySelectorAll(`[${CONTROLLER_ATTR}]`)) {
        loadLazyControllersOn(element);
      }
    }
    return;
  }

  if (root instanceof Document || root instanceof DocumentFragment) {
    for (const element of root.querySelectorAll(`[${CONTROLLER_ATTR}]`)) {
      loadLazyControllersOn(element);
    }
  }
}

if (lazyControllerPaths.size > 0) {
  scanForLazyControllers(document);

  const observer = new MutationObserver((mutations) => {
    for (const mutation of mutations) {
      if (mutation.type === "attributes" && mutation.target instanceof Element) {
        loadLazyControllersOn(mutation.target);
      } else if (mutation.type === "childList") {
        for (const node of mutation.addedNodes) {
          scanForLazyControllers(node);
        }
      }
    }
  });

  if (document.documentElement) {
    observer.observe(document.documentElement, {
      attributeFilter: [CONTROLLER_ATTR],
      childList: true,
      subtree: true,
    });
  }

  document.addEventListener("turbo:load", () => {
    scanForLazyControllers(document);
  });
}
