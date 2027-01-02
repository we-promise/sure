import { Controller } from "@hotwired/stimulus";

const MAX_TRIES = 5;

// On a <turbo-cable-stream-source>: a broadcast sent before the page listens, or while its
// connection is down, never arrives. Turbo marks the source `connected` each time it starts
// listening; then this gets the current state, as Turbo Streams, from the URL.
export default class extends Controller {
  static values = { url: String };

  connect() {
    this.observer = new MutationObserver(() => this.catchUp());
    this.observer.observe(this.element, { attributeFilter: ["connected"] });
    document.addEventListener("turbo:before-stream-render", this.countStream);
    this.catchUp();
  }

  disconnect() {
    this.observer.disconnect();
    document.removeEventListener(
      "turbo:before-stream-render",
      this.countStream,
    );
  }

  // A stream rendered during the request can be newer than its answer, so it asks again.
  async catchUp() {
    if (this.catchingUp || !this.element.hasAttribute("connected")) return;

    this.catchingUp = true;
    try {
      let answer;
      for (let tries = 0; tries < MAX_TRIES; tries++) {
        const rendered = this.streamsRendered;
        const response = await fetch(this.urlValue, {
          headers: { Accept: "text/vnd.turbo-stream.html" },
        });
        if (!response.ok || response.redirected) return;

        answer = await response.text();
        if (rendered === this.streamsRendered) break;
      }
      if (this.element.isConnected) Turbo.renderStreamMessage(answer);
    } catch {
      // Offline: the source connects again when the network is back.
    } finally {
      this.catchingUp = false;
    }
  }

  streamsRendered = 0;
  countStream = () => {
    this.streamsRendered++;
  };
}
