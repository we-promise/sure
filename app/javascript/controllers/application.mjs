import { Application } from "@hotwired/stimulus";

const application = Application.start();

// Configure Stimulus development experience
application.debug = false;
window.Stimulus = application;

const formatConfirmFallbackMessage = (rawData) => {
  if (typeof rawData !== "string") {
    return "Are you sure?";
  }

  try {
    const parsed = JSON.parse(rawData);

    if (typeof parsed === "boolean") {
      return "Are you sure?";
    }

    if (parsed && typeof parsed === "object") {
      return [parsed.title, parsed.body].filter(Boolean).join("\n") || "Are you sure?";
    }
  } catch (_e) {
    // Plain text confirmation message
  }

  return rawData || "Are you sure?";
};

Turbo.config.forms.confirm = (data) => {
  const confirmElement = document.getElementById("confirm-dialog");
  const confirmDialogController = confirmElement
    ? application.getControllerForElementAndIdentifier(
        confirmElement,
        "confirm-dialog",
      )
    : null;

  if (confirmDialogController) {
    return confirmDialogController.handleConfirm(data);
  }

  return Promise.resolve(window.confirm(formatConfirmFallbackMessage(data)));
};

export { application };
