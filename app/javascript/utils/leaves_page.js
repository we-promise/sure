// Whether a click on a link takes this page away. A link that opens in a new
// tab, downloads, jumps within the page, or fills a Turbo frame does not, and
// one with a Turbo method sends a form instead.
export function leavesPage(link, event) {
  if (event.defaultPrevented || event.button !== 0) return false;
  if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return false;
  if (link.target && link.target !== "_self") return false;
  if (link.hasAttribute("download") || link.dataset.turboMethod) return false;
  if (!/^https?:$/.test(link.protocol)) return false;
  if (link.getAttribute("href").startsWith("#")) return false;
  if (link.closest("[data-turbo]")?.dataset.turbo === "false") return true;

  const frame = link.closest("turbo-frame");
  const target = link.dataset.turboFrame ?? frame?.getAttribute("target");
  return target ? target === "_top" : !frame;
}
