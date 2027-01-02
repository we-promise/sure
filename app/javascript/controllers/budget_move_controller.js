import { Controller } from "@hotwired/stimulus"

// Drives the single move dialog shared by every category row on the budget
// allocation page. One dialog for the page rather than one per row: the list
// can hold dozens of categories, and they would all be identical but for the
// source.
//
// The dialog itself is a DS::Dialog, so focus trapping, Escape, click-outside
// and focus restore are its job, not this controller's. What is left here is
// what the component cannot know: which row opened it, and where the money is
// allowed to go.
//
// Options that the server would refuse anyway are disabled rather than left
// selectable — a category cannot send money to itself, nor to its own parent
// or child, because the parent's allocation is derived from its children's,
// nor to a line the server marks as not movable (left out of the budget).
export default class extends Controller {
  static targets = [
    "dialog",
    "fromId",
    "fromName",
    "available",
    "toSelect",
    "amount",
    "submit",
    "noDestination",
  ]

  #source = null
  #chosen = null

  open({ params }) {
    this.fromIdTarget.value = params.fromId
    this.fromNameTarget.textContent = params.fromName
    this.availableTarget.textContent = params.available
    this.amountTarget.value = ""

    this.#source = {
      fromId: String(params.fromId),
      categoryId: String(params.categoryId),
      parentId: String(params.parentId || ""),
    }
    this.#refreshOptions({ pickFirst: true })
    this.dialogTarget.showModal()
    this.amountTarget.focus()
  }

  // The update stream replaces the destination list when a line is left out
  // or back in, which can land while the dialog is open: filter the new list
  // for the dialog's source, keeping the destination already chosen.
  toSelectTargetConnected() {
    if (this.#source) this.#refreshOptions()
  }

  choose() {
    this.#chosen = this.toSelectTarget.value || null
    this.submitTarget.disabled = this.#chosen === null
  }

  close() {
    this.#dialogController()?.close() ?? this.dialogTarget.close()
  }

  // Closing on submit alone would hide the reason a move was refused. Only a
  // response Turbo considers successful ends the interaction.
  submitEnd(event) {
    if (event.detail?.success) this.close()
  }

  #refreshOptions({ pickFirst = false } = {}) {
    const { fromId, categoryId, parentId } = this.#source
    let firstEnabled = null
    let chosenEnabled = false

    for (const option of this.toSelectTarget.options) {
      const optionCategoryId = option.dataset.categoryId
      const optionParentId = option.dataset.parentId || ""

      option.disabled =
        option.value === fromId ||
        optionCategoryId === parentId ||
        optionParentId === categoryId ||
        option.dataset.movable === "false"

      if (option.disabled) continue
      firstEnabled ??= option
      if (option.value === this.#chosen) chosenEnabled = true
    }

    // Opening picks the first destination. A redraw keeps the one chosen, or
    // leaves none chosen once it is no longer allowed, so Move never sends the
    // money somewhere the user did not pick.
    if (pickFirst) this.#chosen = firstEnabled?.value ?? null
    else if (!chosenEnabled) this.#chosen = null
    this.toSelectTarget.value = this.#chosen ?? ""

    // A lone envelope, or one whose only peers are its own parent and
    // children, has nowhere to send money. Leaving submit enabled offers a
    // button whose only outcome is a server error.
    const hasDestination = firstEnabled !== null
    this.submitTarget.disabled = this.#chosen === null
    this.toSelectTarget.disabled = !hasDestination
    this.amountTarget.disabled = !hasDestination
    this.noDestinationTarget.classList.toggle("hidden", hasDestination)
  }

  #dialogController() {
    return this.application.getControllerForElementAndIdentifier(this.dialogTarget, "DS--dialog")
  }
}
