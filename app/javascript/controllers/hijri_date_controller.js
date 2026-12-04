import { Controller } from "@hotwired/stimulus";

export default class extends Controller {
  static values = {
    date: String,
    locale: String,
    prefix: String,
  };

  connect() {
    const date = new Date(`${this.dateValue}T12:00:00`);

    try {
      const formatter = new Intl.DateTimeFormat(`${this.localeValue}-u-ca-islamic-umalqura`, {
        dateStyle: "long",
      });
      this.element.textContent = `${this.prefixValue}: ${formatter.format(date)}`;
      this.element.classList.remove("hidden");
    } catch {
      this.element.remove();
    }
  }
}
