import { Controller } from "@hotwired/stimulus";

export default class extends Controller {
  static targets = ["panel", "analysis"];

  analysisTargetConnected(analysis) {
    requestAnimationFrame(() => {
      if (analysis.isConnected) {
        analysis.focus({ preventScroll: true });
        analysis.scrollIntoView({ block: "start" });
      }
    });
  }

  panelTargetConnected(panel) {
    if (window.matchMedia("(prefers-reduced-motion: reduce)").matches) return;

    panel.animate(
      [
        { opacity: 0.65, transform: "translateY(0.375rem)" },
        { opacity: 1, transform: "translateY(0)" },
      ],
      { duration: 260, easing: "ease-out" },
    );
  }
}
