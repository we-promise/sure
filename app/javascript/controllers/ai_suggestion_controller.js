import { Controller } from "@hotwired/stimulus";

const FINAL_STATUSES = ["complete", "failed", "cancelled"];
const RETRY_DELAYS_MS = [1000, 2000, 4000];

// A job can answer before the browser subscribes to the suggestion's stream.
// The cable source marks itself `connected` when it subscribes: ask #show for the
// stored status then, and navigate only once the answer is final. A still-pending
// answer is replayed by the broadcast, so the waiting frame stays put. Asking the
// server means a reopened dialog never trusts a stale one-shot navigation flag.
// A failed probe is retried a few times, and every later `connected` (a cable
// reconnect) asks again until an answer is final: the broadcast may be gone.
export default class extends Controller {
  static targets = ["source", "frame"];
  static values = { url: String };

  connect() {
    this.catchUp = this.catchUp.bind(this);
    this.observer = new MutationObserver(this.catchUp);
    this.observer.observe(this.sourceTarget, {
      attributes: true,
      attributeFilter: ["connected"],
    });
    if (this.sourceTarget.hasAttribute("connected")) this.catchUp();
  }

  disconnect() {
    this.observer?.disconnect();
    clearTimeout(this.retryTimer);
  }

  async catchUp() {
    if (this.probing || !this.sourceTarget.hasAttribute("connected")) return;

    this.probing = true;
    clearTimeout(this.retryTimer);
    try {
      for (let attempt = 0; ; attempt++) {
        const status = await this.probe();
        if (status !== null) {
          if (FINAL_STATUSES.includes(status)) this.showResult();
          return;
        }
        if (attempt >= RETRY_DELAYS_MS.length) return;
        await new Promise((resolve) => {
          this.retryTimer = setTimeout(resolve, RETRY_DELAYS_MS[attempt]);
        });
      }
    } finally {
      this.probing = false;
    }
  }

  // The stored status, or null when the request failed.
  async probe() {
    try {
      const response = await fetch(this.urlValue, {
        headers: { Accept: "application/json" },
      });
      if (!response.ok) return null;

      const { status } = await response.json();
      return status ?? null;
    } catch {
      return null;
    }
  }

  showResult() {
    this.observer.disconnect();
    this.frameTarget.src = this.urlValue;
  }
}
