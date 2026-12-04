import { Controller } from "@hotwired/stimulus";

// Shows a date in the Umm al-Qura hijri calendar next to its gregorian form,
// using the browser's own Intl support. Leaves the element empty if the
// browser cannot format that calendar.
export default class extends Controller {
  static values = { date: String };

  connect() {
    if (!this.dateValue) return;

    try {
      const [year, month, day] = this.dateValue.split("-").map(Number);
      const date = new Date(Date.UTC(year, month - 1, day));
      const formatted = new Intl.DateTimeFormat(
        `${this.element.closest("[lang]")?.lang || "en"}-u-ca-islamic-umalqura`,
        { day: "numeric", month: "long", year: "numeric", timeZone: "UTC" },
      ).format(date);
      this.element.textContent = `(${formatted})`;
    } catch {
      this.element.textContent = "";
    }
  }
}
