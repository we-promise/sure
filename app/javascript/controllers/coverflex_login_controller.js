import { Controller } from "@hotwired/stimulus";

export default class extends Controller {
  preservePassword(event) {
    const stream = event.target;
    const panel = document.getElementById(stream.target);
    if (stream.action !== "replace" || !panel?.contains(this.element)) return;

    const selector = 'input[data-coverflex-login-otp-required="true"]';
    if (!stream.templateElement?.content.querySelector(selector)) return;

    const password = this.element.value;
    const render = event.detail.render;
    event.detail.render = async (streamElement) => {
      await render(streamElement);
      const field = document
        .getElementById(streamElement.target)
        ?.querySelector(selector);
      if (field) field.value = password;
    };
  }
}
