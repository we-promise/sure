import { Controller } from "@hotwired/stimulus";

export default class extends Controller {
  preservePassword(event) {
    const stream = event.target;
    const panel = document.getElementById(stream.target);
    if (stream.action !== "replace" || !panel?.contains(this.element)) return;

    const form = this.element.dataset.coverflexLoginForm;
    const findField = (container) =>
      Array.from(
        container?.querySelectorAll(
          'input[data-coverflex-login-otp-required="true"]',
        ) || [],
      ).find((field) => field.dataset.coverflexLoginForm === form);
    if (!findField(stream.templateElement?.content)) return;

    const password = this.element.value;
    const render = event.detail.render;
    event.detail.render = async (streamElement) => {
      await render(streamElement);
      const field = findField(document.getElementById(streamElement.target));
      if (field) field.value = password;
    };
  }
}
