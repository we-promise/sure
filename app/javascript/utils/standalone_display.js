// Whether the page runs as an installed home-screen app. iOS Safari reports
// it through navigator.standalone rather than the display-mode media query.
export function isStandaloneDisplay() {
  return (
    window.matchMedia("(display-mode: standalone)").matches ||
    navigator.standalone === true
  );
}
