// Charts read left to right in every locale. Set this as the `direction`
// attribute of each chart's <svg>, which also keeps text-anchor "start" and
// "end" on the sides the layout code expects.
export const CHART_DIRECTION = "ltr";

// The server sets <html dir> from the locale (lib/text_direction.rb).
export function isRtl() {
  return document.documentElement.dir === "rtl";
}

// These two keep a run of text, such as a formatted amount, from reordering
// with the right-to-left text around it. Left-to-right pages get the text
// unchanged.

// The run sets its own direction. For Intl output, which carries its own
// direction marks in right-to-left locales.
export function isolate(text) {
  return isRtl() ? `\u2068${text}\u2069` : text;
}

// The run reads left to right. For amounts assembled that way, like the
// server's.
export function ltrIsolate(text) {
  return isRtl() ? `\u2066${text}\u2069` : text;
}

// Floating UI mirrors a placement's start/end alignment in right-to-left by
// itself, but not its side.
export function logicalPlacement(placement) {
  if (!isRtl()) return placement;

  return placement.replace(/^(left|right)/, (side) =>
    side === "left" ? "right" : "left",
  );
}
