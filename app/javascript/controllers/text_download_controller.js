import { Controller } from "@hotwired/stimulus";

// Builds a client-side text file download from embedded report text. Keeps the
// user-submitted content out of any href (so it can't become a data:/javascript:
// URI) and avoids data-URI length limits on large batches.
export default class extends Controller {
  static targets = ["source", "button"];
  static values = { filename: String };

  preserveEnabled = (event) => {
    if (event.detail.attributeName === "disabled") {
      event.preventDefault();
    }
  };

  buttonTargetConnected(button) {
    button.disabled = false;
    button.addEventListener("turbo:before-morph-attribute", this.preserveEnabled);
  }

  buttonTargetDisconnected(button) {
    button.removeEventListener(
      "turbo:before-morph-attribute",
      this.preserveEnabled,
    );
  }

  download() {
    const text = this.sourceTarget?.textContent ?? "";
    const blob = new Blob([text], { type: "text/plain" });
    const url = URL.createObjectURL(blob);

    const link = document.createElement("a");
    link.href = url;
    link.download = this.filenameValue || "download.txt";
    document.body.appendChild(link);
    link.click();
    link.remove();

    URL.revokeObjectURL(url);
  }
}
