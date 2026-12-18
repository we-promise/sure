import { Controller } from "@hotwired/stimulus";
import { CurrenciesService } from "services/currencies_service";
import parseAmountPaste, { readAmountPaste, typingReads } from "utils/parse_amount_paste";
import evaluateAmountExpression, {
  amountBoundViolation,
  decimalOutputText,
  exactAmountText,
  fitsTypedNumber,
  formatAmountForDisplay,
  submittedAmountText,
  hasWholeNumberGrouping,
  plainNumberText,
  isAmountExpression,
  normalizeOperators,
  precisionFromStep,
  unroundedDecimalText,
} from "utils/evaluate_amount_expression";

// What a field without the calculator takes: digits, separators and one
// minus sign in front, with spaces only around them, as a typed number is
// never read with a space inside (a money field refuses "1 000" too; a
// pasted "1 000" is read by the paste parser and written without it).
// Checked on text with its operator glyphs mapped, so a typographic minus
// counts as one.
const PLAIN_NUMBER_INPUT = /^\s*-?[\d.,]*\s*$/;

// Whether the operator row was left open, per device. Shared by every money
// field, so someone who wants a plain amount field keeps it closed everywhere.
// The in-memory copy keeps the choice for this page when storage is blocked.
const CALCULATOR_STORAGE_KEY = "moneyField.calculatorOpen";
let calculatorOpen = readStoredCalculatorOpen();

function readStoredCalculatorOpen() {
  try {
    return window.localStorage.getItem(CALCULATOR_STORAGE_KEY) === "true";
  } catch {
    return false;
  }
}

function storeCalculatorOpen(open) {
  calculatorOpen = open;
  try {
    window.localStorage.setItem(CALCULATOR_STORAGE_KEY, String(open));
  } catch {
    // Private browsing or blocked storage: the in-memory copy still applies.
  }
}

// A focusout caused by a pointer press waits this long after the release for
// the click that follows it (on touch, the synthetic mouse events come later).
const POINTER_CLICK_GRACE_MS = 700;

// Ids for the operator rows, given out on the client so a field cloned from a
// <template> (a repeated form row) does not share its row's id with others.
let operatorsIdCount = 0;

// A form's requestSubmit() (an auto-saving form, a script) is a submit
// attempt like a submit button or Enter; wrapped once per form, it tells the
// form's money fields so (see noteRefusedSubmit) before it validates.
const SUBMIT_ATTEMPT_EVENT = "money-field:submit-attempt";
// Asks every money field of a form to check its text again (see guardSubmit).
const REVALIDATE_EVENT = "money-field:revalidate";
const formsWithRequestSubmitNoted = new WeakSet();

function noteRequestSubmit(form) {
  if (formsWithRequestSubmitNoted.has(form)) return;
  formsWithRequestSubmitNoted.add(form);
  const requestSubmit = form.requestSubmit;
  form.requestSubmit = (...args) => {
    form.dispatchEvent(new Event(SUBMIT_ATTEMPT_EVENT));
    return requestSubmit.apply(form, args);
  };
}

// How long text typed after a currency switch waits for that currency's
// lookup before it is read without it, as after a failed lookup.
const LOOKUP_PATIENCE_MS = 5000;

// Connects to data-controller="money-field"
// when currency select change, update the input value with the correct placeholder and step
export default class extends Controller {
  static targets = ["amount", "currency", "symbol", "preview", "hint", "toggle", "operators"];
  static values = {
    precision: Number,
    minPrecision: Number,
    step: String,
    min: Number,
    max: Number,
    invalidMessage: String,
    rejectedCharacterHint: String,
    rejectedNumberHint: String,
    calculator: { type: Boolean, default: true },
    secondSeparatorHint: String,
    invalidExpressionHint: String,
    closeGroupHint: String,
    finishExpressionHint: String,
    reenterAmountHint: String,
    minMessage: String,
    maxMessage: String,
    maxDecimals: Number,
    maxDecimalsMessage: String,
    separator: String,
    delimiter: String,
    separatorCurrency: String,
    currencySource: String,
    // False for a value with no currency (an exchange rate): its paste is not
    // settled by a currency's separator, so "0,925" is read as typed.
    pasteHint: { type: Boolean, default: true },
    placeholder: String,
    examplePlaceholder: String,
    showLabel: String,
    hideLabel: String,
  };

  requestSequence = 0;

  // Whether a pointer is pressed, and when it was last released. Focus moves
  // on the press, but the click lands on release, so a field that closes its
  // row on focusout waits for that click before the layout below it shifts.
  pointer = { pressed: false, releasedAt: 0 };

  connect() {
    // The amount field's displayed value can use a comma decimal, but the
    // server only accepts a dot (see #canonicalizeForSubmit below), so every
    // form containing this field needs its data intercepted at submit time.
    this.form = this.element.closest("form");
    this.canonicalizeForSubmit = this.canonicalizeForSubmit.bind(this);
    this.form?.addEventListener("formdata", this.canonicalizeForSubmit);

    // The server writes a saved number with a dot, which a submit without
    // JavaScript reads right ("12,50" would be saved as 12); it is shown
    // here with the separator the field reads.
    this.#showWithSeparator();

    // The field is a plain text input (not type="number"), so nothing else
    // stops a second decimal separator from being typed — and an amount
    // evaluateAmountExpression rejects (more than one comma/dot) is left
    // untouched by both #normalizeAmount and #canonicalizeForSubmit below,
    // so it would otherwise reach the server exactly as typed and get
    // silently mismangled by Rails' decimal typecast. Blocking the keystroke
    // that would create a second separator keeps that state unreachable by
    // typing in the first place.
    this.guardSeparator = this.guardSeparator.bind(this);
    this.amountTarget.addEventListener("beforeinput", this.guardSeparator);

    // The field being a text input means the browser applies no numeric
    // constraint at all (unlike the old type="number" field, which refused
    // to even hold a typeMismatch value): without this, an unparseable
    // amount like "100-" or "5/0" is left in the field untouched (by design,
    // see #normalizeAmount below) and would be submitted to the server
    // verbatim, where Rails' lenient decimal typecast (String#to_d) parses
    // only the leading valid portion instead of raising — silently turning
    // "100-" into 100. Tracking validity live on every keystroke (rather
    // than only on blur/submit) means the browser's native constraint
    // validation — which runs before "submit"/"formdata" even fire — is
    // already up to date by the time a submit is attempted, including via
    // Enter in the field, which unlike a submit-button click doesn't blur
    // it first.
    this.updateValidity = this.updateValidity.bind(this);
    this.normalizeDroppedGlyphs = this.normalizeDroppedGlyphs.bind(this);
    this.amountTarget.addEventListener("input", this.normalizeDroppedGlyphs);
    this.amountTarget.addEventListener("input", this.updateValidity);
    this.updateValidity();
    this.noteRefusedSubmit = this.noteRefusedSubmit.bind(this);
    this.amountTarget.addEventListener("invalid", this.noteRefusedSubmit);
    // Only a refused submit is replayed once the lookup lands, not an
    // "invalid" from a validity check (checkValidity, reportValidity): the
    // form's submit attempts are marked for the duration of their event.
    this.noteSubmitAttempt = this.noteSubmitAttempt.bind(this);
    if (this.form) {
      noteRequestSubmit(this.form);
      this.form.addEventListener(SUBMIT_ATTEMPT_EVENT, this.noteSubmitAttempt);
      this.form.addEventListener("click", this.noteSubmitAttempt, true);
      this.form.addEventListener("keydown", this.noteSubmitAttempt, true);
      this.noteFormEdit = this.noteFormEdit.bind(this);
      this.form.addEventListener("input", this.noteFormEdit, true);
      this.form.addEventListener("change", this.noteFormEdit, true);
      // A picker that rebuilds hidden inputs without either (the tags).
      this.form.addEventListener("tag-select:change", this.noteFormEdit, true);
    }

    // Text set without an input event (a script, some autofill) leaves that
    // validity stale, so the browser's own check lets the form through.
    // Checking again on submit, before Turbo sees it, keeps such text from
    // being sent as typed ("12+4" read as 12 by Rails).
    this.guardSubmit = this.guardSubmit.bind(this);
    this.form?.addEventListener("submit", this.guardSubmit, true);
    this.revalidate = () => this.updateValidity();
    this.form?.addEventListener(REVALIDATE_EVENT, this.revalidate);

    // A currency source can change before this controller connects (a parent
    // controller syncing it in its own connect), and that "change" is missed.
    // A restored copy of the page (Turbo's cache on Back) can likewise show
    // a currency whose lookup was still out when the page was left; that
    // lookup is gone with the old controller, so it is started again. Text
    // typed for that currency before the page was left is still known as
    // such (textAtSwitch is kept on the input), so it waits for the same
    // reading it was waiting for.
    const picker = this.hasCurrencyTarget ? this.currencyTarget : this.#currencySourceElement();
    if (picker?.value && picker.value !== this.separatorCurrencyValue) {
      if (this.textAtSwitch !== undefined) this.switchUnsettled = true;
      this.updateAmount(picker.value);
    }
    // Enter asks for the result, like "=" and leaving the field: the text is
    // then read as finished (see #renderPreview).
    this.settleOnEnter = this.settleOnEnter.bind(this);
    this.amountTarget.addEventListener("keydown", this.settleOnEnter);

    this.updatePreview();
    this.focused = this.element.contains(document.activeElement);
    this.#renderCalculator();

    // On a touch screen the operator row is docked above the on-screen
    // keyboard; the visual viewport shrinks by the keyboard's height.
    this.updateKeyboardInset = this.updateKeyboardInset.bind(this);
    window.visualViewport?.addEventListener("resize", this.updateKeyboardInset);
    window.visualViewport?.addEventListener("scroll", this.updateKeyboardInset);
  }

  disconnect() {
    this.form?.removeEventListener("formdata", this.canonicalizeForSubmit);
    this.form?.removeEventListener("submit", this.guardSubmit, true);
    this.form?.removeEventListener(REVALIDATE_EVENT, this.revalidate);
    this.amountTarget.removeEventListener("beforeinput", this.guardSeparator);
    this.amountTarget.removeEventListener("input", this.normalizeDroppedGlyphs);
    this.amountTarget.removeEventListener("input", this.updateValidity);
    this.amountTarget.removeEventListener("invalid", this.noteRefusedSubmit);
    this.form?.removeEventListener(SUBMIT_ATTEMPT_EVENT, this.noteSubmitAttempt);
    this.form?.removeEventListener("click", this.noteSubmitAttempt, true);
    this.form?.removeEventListener("keydown", this.noteSubmitAttempt, true);
    this.form?.removeEventListener("input", this.noteFormEdit, true);
    this.form?.removeEventListener("change", this.noteFormEdit, true);
    this.form?.removeEventListener("tag-select:change", this.noteFormEdit, true);
    clearTimeout(this.submitAttemptTimer);
    clearTimeout(this.lookupTimer);
    this.amountTarget.removeEventListener("keydown", this.settleOnEnter);
    this.#cancelPendingCollapse();
    clearTimeout(this.hintTimer);
    window.visualViewport?.removeEventListener("resize", this.updateKeyboardInset);
    window.visualViewport?.removeEventListener("scroll", this.updateKeyboardInset);
  }

  #showWithSeparator() {
    // While a currency switch is pending (a restored copy of the page), the
    // text is kept exactly as it is, whether typed before the switch or for
    // the new currency: the switch recognises both by their text, and
    // rewriting text typed before it would make it count as typed for the
    // new currency. So is a paste waiting for its lookup, and text a switch
    // left unread.
    const switchPending = this.textAtSwitch !== undefined && this.#currencyPending();
    if (switchPending || this.#pasteAwaitingLookup() || this.#isUnreadAfterCurrencySwitch()) return;
    const text = this.amountTarget.value;
    if (this.separatorValue === "," && /^\s*-?\d+\.\d+\s*$/.test(text)) {
      this.amountTarget.value = text.replace(".", ",");
    }
  }

  updateKeyboardInset() {
    const viewport = window.visualViewport;
    if (!viewport || !this.hasOperatorsTarget) return;

    const inset = Math.max(0, window.innerHeight - viewport.height - viewport.offsetTop);
    this.operatorsTarget.style.setProperty("--money-field-keyboard-inset", `${inset}px`);
  }

  guardSubmit(event) {
    // A form or button that skips validation on purpose (a refresh-only
    // submit) is left alone, as the browser would.
    if (this.form.noValidate || event.submitter?.formNoValidate) return;
    // Once per submit, by the first money field's guard: it checks them all.
    if (event.moneyFieldGuarded) return;
    event.moneyFieldGuarded = true;

    // Every money field of the form checks its text again, not only this
    // one: the first to block the submit stops the others' guards, and the
    // browser then names the first invalid field of the form, as it would
    // have, not merely this one.
    this.form.dispatchEvent(new Event(REVALIDATE_EVENT));
    const invalid = Array.from(this.form.elements).find((element) => element.willValidate && !element.validity.valid);
    if (!invalid) return;

    event.preventDefault();
    event.stopImmediatePropagation();
    invalid.reportValidity();
  }

  // A blank field is left to the existing `required` attribute (if any) to
  // flag, not this — only non-empty text that fails to parse as an amount
  // or expression is a typeMismatch-equivalent here. A parseable amount is
  // also checked against the caller's min/max (rangeUnderflow/-Overflow
  // equivalents), which the text input no longer enforces natively — e.g.
  // a trade's price and fee (min: 0) would otherwise accept "-10". Since
  // auto_submit_form submits via requestSubmit(), which runs constraint
  // validation, an out-of-range value is blocked there too.
  updateValidity(event) {
    // An input event is an edit, even one that leaves the same text (select
    // all and paste it again): the text is then the user's for the selected
    // currency.
    if (event?.type === "input") {
      this.unreadText = undefined;
      // A drop just kept for the lookup (see #keepDropForLookup) is that
      // kept text; any other edit leaves a kept paste only when it does not
      // touch the pasted number itself.
      if (event !== this.keptDropEvent) this.#followKeptPaste();
      // Even an edit that restores the text the switch began with was made
      // for the new currency (see #editedSinceSwitch).
      if (this.textAtSwitch !== undefined) {
        this.amountTarget.dataset.editedSinceSwitch = "";
        this.#noteEarlierTextEdit();
      }
      // A submit refused while the lookup loaded was for the text then; one
      // still being edited is not sent on its own (see noteRefusedSubmit).
      this.submitAwaitingLookup = false;
      this.settled = false;
    }

    const raw = this.amountTarget.value.trim();
    if (raw === "") {
      this.amountTarget.setCustomValidity("");
      return;
    }

    // "1,234" pasted while the currency loads reads 1234 or 1.234 depending
    // on that currency, so the form is not submitted before it lands. Text
    // typed meanwhile is read with the new currency's rules once they land
    // ("1.234" is 1234 in JPY), so it waits for them too, unless the lookup
    // failed and the unhinted reading is all there will be.
    const result =
      this.#isUnreadAfterCurrencySwitch() ||
      this.#pasteAwaitingLookup() ||
      this.#typedAwaitingLookup() ||
      !this.#acceptsText(raw)
        ? null
        : evaluateAmountExpression(raw, this.#readOptions());
    if (result === null) {
      this.amountTarget.setCustomValidity(
        this.invalidMessageValue || "Enter a valid amount or expression.",
      );
      return;
    }

    const violation = amountBoundViolation(result, {
      min: this.hasMinValue ? this.minValue : undefined,
      max: this.hasMaxValue ? this.maxValue : undefined,
      maxDecimals: this.hasMaxDecimalsValue ? this.maxDecimalsValue : undefined,
      // The precision the amount is submitted with (see #submittedText), so
      // the bounds are checked on the value that is sent.
      precision: this.#submitPrecision(),
      raw,
      read: this.#readOptions(),
    });
    const messages = { min: this.minMessageValue, max: this.maxMessageValue, decimals: this.maxDecimalsMessageValue };
    this.amountTarget.setCustomValidity(
      violation ? messages[violation] || violation : "",
    );
  }

  // Apart from the character filter below, only guards plain typed
  // characters (inputType "insertText"): paste has
  // its own handling (#pasteAmount, which replaces the whole value with an
  // already-clean parse), and IME composition/autofill are left alone so
  // this never fights a browser or assistive-tech input method. Scoped to
  // the number *token* under the cursor (bounded by +-*/ on either side),
  // not the whole field, so a second operand's own decimal point in an
  // expression like "12,50+4,30" still works — only a second separator
  // within the same number is blocked, unless it's replacing the existing
  // one (a text selection that spans it), so correcting via select-and-
  // retype still works.
  // A whole-number field (precision 0) has no decimal point, so a repeated
  // separator there is thousands grouping ("150.000.000") and is allowed.
  guardSeparator(event) {
    // Only digits, separators, operators and spaces make an amount or an
    // expression; anything else typed or dropped in is not entered at all.
    // The operator glyphs (×, ÷, −) and the letter x are entered as the
    // operator they mean, never dropped: dropping the × or x from "12×4" or
    // "12x4" would leave the amount 124. Parentheses group ("2*(3+4)"). For
    // the same reason an exponent marker (e) is entered as typed, so "1e3"
    // shows as invalid instead of being saved as 13.
    // A drop is read like a paste ("$1,234" dragged from a statement), and
    // only text the paste reading leaves alone goes through the rules below.
    // A drop that goes in where it lands has its paste reading recorded
    // there (droppedAmount), and written over the dropped text once it is in
    // (normalizeDroppedGlyphs).
    this.droppedAmount = undefined;
    if (event.inputType === "insertFromDrop") {
      this.pasteAmount(event);
      if (event.defaultPrevented || this.droppedAmount) return;
    }
    const typedOrDropped = ["insertText", "insertFromDrop"].includes(event.inputType);
    const raw = event.data ?? event.dataTransfer?.getData("text/plain") ?? "";
    const inserted = normalizeOperators(raw);
    // In a field without the calculator a character it cannot take, typed,
    // stays in the field, which is then invalid ("Numbers only", see
    // updateValidity) until it is removed: dropping it would merge what is
    // typed next ("1", "+", "2" would save 12).
    const keepRefused = !this.calculatorValue && event.inputType === "insertText";
    if (typedOrDropped && !this.calculatorValue && this.#rejectsAsNumber(event.target, inserted)) {
      if (keepRefused) return;
      event.preventDefault();
      this.#showHint(this.rejectedNumberHintValue);
      return;
    }
    if (typedOrDropped && /[^\d.,+\-*/\seE()]/.test(inserted)) {
      if (keepRefused) return;
      event.preventDefault();
      this.#showHint(this.rejectedCharacterHintValue);
      return;
    }
    // A drop is left to the browser, which puts the text where it was
    // dropped; its glyphs are mapped once it is in (normalizeDroppedGlyphs).
    if (event.inputType === "insertText" && inserted !== raw) {
      event.preventDefault();
      const input = event.target;
      const start = input.selectionStart ?? input.value.length;
      const end = input.selectionEnd ?? input.value.length;
      input.setRangeText(inserted, start, end, "end");
      input.dispatchEvent(new Event("input", { bubbles: true }));
      return;
    }
    if (event.inputType !== "insertText" || !/[.,]/.test(event.data || "")) return;
    if (this.#fieldPrecision() === 0) return;

    const { selectionStart, selectionEnd, value } = event.target;
    let tokenStart = selectionStart;
    while (tokenStart > 0 && !/[+\-*/()]/.test(value[tokenStart - 1])) tokenStart--;
    let tokenEnd = selectionEnd;
    while (tokenEnd < value.length && !/[+\-*/()]/.test(value[tokenEnd])) tokenEnd++;

    const existingOffset = value.slice(tokenStart, tokenEnd).search(/[.,]/);
    if (existingOffset === -1) return;
    const existingIndex = tokenStart + existingOffset;
    if (selectionStart <= existingIndex && existingIndex < selectionEnd) return;
    // A second decimal point stays too, flagged, in a field without the
    // calculator (see keepRefused above).
    if (!this.calculatorValue) return;

    event.preventDefault();
    this.#showHint(this.secondSeparatorHintValue);
  }

  // Dropped text went in where it was dropped (see guardSeparator). An
  // amount is replaced there by its reading as a paste, as pasteAmount
  // inserts it at the cursor; other text has its operator glyphs (×, ÷, −,
  // x) mapped to the operators they mean. Each glyph is one character, so
  // the cursor stays where it was.
  normalizeDroppedGlyphs(event) {
    if (event.inputType !== "insertFromDrop") return;
    const input = this.amountTarget;
    const dropped = this.droppedAmount;
    this.droppedAmount = undefined;
    if (dropped?.keep) {
      this.#keepDropForLookup(dropped, event);
      return;
    }
    if (dropped && this.#replaceDroppedAmount(dropped)) return;
    const normalized = normalizeOperators(input.value);
    if (normalized === input.value) return;
    const { selectionStart, selectionEnd } = input;
    input.value = normalized;
    input.setSelectionRange(selectionStart, selectionEnd);
  }

  // A field without the calculator takes a plain number: digits,
  // separators and one minus sign in front, no operators or parentheses.
  // Checks the value the insertion would leave, text outside the selection
  // included, so a second minus before "-5" is refused too.
  #rejectsAsNumber(input, inserted) {
    const start = input.selectionStart ?? input.value.length;
    const end = input.selectionEnd ?? start;
    const result = input.value.slice(0, start) + inserted + input.value.slice(end);
    // The whole result, with what was already there mapped too: a pasted
    // typographic minus stays in the field until it is normalized on blur.
    return !PLAIN_NUMBER_INPUT.test(normalizeOperators(result));
  }

  // A paste must also leave one decimal separator at most, as typing does
  // ("0.700" followed by "2.5" is no number); only a whole-number field takes
  // repeated grouping. (Typed, a second separator has its own hint.)
  #rejectsAsPastedNumber(input, inserted) {
    if (this.#rejectsAsNumber(input, inserted)) return true;
    const start = input.selectionStart ?? input.value.length;
    const end = input.selectionEnd ?? start;
    const result = input.value.slice(0, start) + inserted + input.value.slice(end);
    return this.#fieldPrecision() !== 0 && (result.match(/[.,]/g) || []).length > 1;
  }

  #acceptsText(raw) {
    return this.calculatorValue || PLAIN_NUMBER_INPUT.test(normalizeOperators(raw));
  }

  handleCurrencyChange(e) {
    const selectedCurrency = e.target.value;
    this.updateAmount(selectedCurrency);
  }

  // A field with its currency picker hidden can follow another field's
  // picker in the same form, named by a CSS selector, so its symbol and
  // precision match.
  followCurrencySource(e) {
    if (e.target !== this.#currencySourceElement()) return;

    this.updateAmount(e.target.value);
  }

  updateAmount(currency) {
    const requestId = ++this.requestSequence;
    // A submit that waited for the previous lookup was for the form as it was
    // then; a new switch (another currency, or an account's) supersedes it.
    this.submitAwaitingLookup = false;
    // A second switch before the first lookup lands keeps the first snapshot:
    // text typed since then was typed for a new currency all the same. The
    // snapshot keeps how the text was read when the switch began: after a
    // failed lookup that is the unhinted reading of text typed since, not the
    // still-installed currency's.
    if (!this.switchUnsettled) {
      // Only text typed after a failed lookup was read without the installed
      // currency's rules; anything else was read with them. Checked before the
      // snapshot moves, since it compares with the previous switch's text.
      // Text left as it was keeps the reading it had at the previous switch
      // (unhinted after a failed lookup, through any number of them), until
      // a lookup lands and reformats it.
      if (this.#editedSinceSwitch()) {
        this.readAtSwitch = this.lookupFailed ? { precision: null, delimiter: "" } : undefined;
      }
      this.textAtSwitch = this.amountTarget.value;
    }
    this.lookupFailed = false;
    this.switchUnsettled = true;
    // Text typed while the lookup is out waits for it (see updateValidity);
    // a lookup that hangs is given up after a while, like one that fails,
    // so the field never stays blocked.
    clearTimeout(this.lookupTimer);
    this.lookupTimer = setTimeout(() => {
      if (requestId !== this.requestSequence || !this.switchUnsettled) return;
      this.lookupFailed = true;
      this.#settleTypedText();
    }, LOOKUP_PATIENCE_MS);
    new CurrenciesService().get(currency).then((currencyData) => {
      if (requestId !== this.requestSequence) return;
      clearTimeout(this.lookupTimer);
      this.switchUnsettled = false;
      // A lookup that lands after it was given up (LOOKUP_PATIENCE_MS) has
      // not failed: the next switch reads text typed since with its rules.
      this.lookupFailed = false;
      const pasted = this.#pasteAwaitingLookup();
      const keptRanges = pasted ? this.#keptRanges() : [];
      this.pastedDuringSwitch = undefined;

      // Text already there was typed for the previous currency, so it is read
      // with that currency's rules. Text edited while the lookup was pending
      // was typed for the new currency and is read with the new rules, so
      // "1.234" typed after switching JPY to USD is not taken as 1234.
      const typedForNewCurrency = this.#editedSinceSwitch();
      const previousPrecision = this.#fieldPrecision();
      const typedDelimiter = typedForNewCurrency
        ? (currencyData.delimiter ?? "")
        : (this.readAtSwitch?.delimiter ?? this.delimiterValue);

      this.amountTarget.step =
        this.hasStepValue &&
        this.stepValue !== "" &&
        (this.stepValue === "any" || Number.isFinite(Number(this.stepValue)))
          ? this.stepValue
          : currencyData.step;

      // A paste kept inside an expression: its own text is read as a paste
      // with the new currency's separator and precision (set just above), as
      // pasteAmount would after the lookup, and the whole text is then read
      // as typed for that currency.
      // From the last to the first, so each range still holds its paste.
      // A held paste the new currency's paste reading refuses ("-(1,200)")
      // stays refused: the text is left unread until it is edited, not read
      // by the typed rules (which would take it as -1.20).
      let keptUnread = false;
      for (const range of keptRanges.toSorted((a, b) => b[0] - a[0])) {
        if (!this.#readKeptPaste(range, currencyData)) keptUnread = true;
      }
      // Text only added to since the switch ("1,234+" typed in JPY, "100"
      // after it) keeps its earlier operands' reading: they were typed for
      // the previous currency.
      if (typedForNewCurrency) {
        this.#keepEarlierOperands(
          {
            precision: this.readAtSwitch ? this.readAtSwitch.precision : previousPrecision,
            delimiter: this.readAtSwitch?.delimiter ?? this.delimiterValue,
          },
          currencyData.separator,
        );
      }

      const typedPrecision = typedForNewCurrency
        ? this.#fieldPrecision()
        : this.readAtSwitch
          ? this.readAtSwitch.precision
          : previousPrecision;
      const rawValue = this.amountTarget.value.trim();
      if (rawValue !== "") {
        const wasUnread = this.#isUnreadAfterCurrencySwitch();
        let parsedAmount = null;
        let pastedText = null;
        let pastedDecimal = null;
        if (pasted && keptRanges.length === 0) {
          // The step above is the new currency's, so this reads the paste as
          // a paste after the lookup would: "1,234" is 1234 in CLP.
          const read = readAmountPaste(rawValue, {
            separator: currencyData.separator,
            precision: this.#fieldPrecision(),
            read: { precision: this.#fieldPrecision(), delimiter: currencyData.delimiter ?? "" },
            typedGroups: this.calculatorValue,
          });
          parsedAmount = read?.value ?? null;
          pastedText = read?.text ?? null;
          pastedDecimal = read?.decimal ?? null;
        } else if (!wasUnread && !keptUnread && this.#acceptsText(rawValue)) {
          // A field without the calculator keeps an expression that reached
          // it some other way as typed (flagged invalid), not worked out.
          parsedAmount = evaluateAmountExpression(rawValue, {
            precision: typedPrecision,
            delimiter: typedDelimiter,
          });
        }
        // Text a whole-number currency rejected but read as grouping stays
        // flagged until it is edited. Read with the new currency's rules it
        // would become valid with another meaning: "150.000*12" is rejected
        // in PYG but would be 1800 in USD. Text that was only invalid
        // ("25.50" typed before picking USD) is read by the new rules. A
        // flagged text keeps its flag through further switches.
        this.unreadText =
          wasUnread ||
          keptUnread ||
          (pasted && keptRanges.length === 0 && parsedAmount === null) ||
          (parsedAmount === null && typedPrecision === 0 && hasWholeNumberGrouping(rawValue))
            ? this.amountTarget.value
            : undefined;
        if (parsedAmount !== null) {
          // The field's own rule, with the new step set above: an unrounded
          // (step="any") field stays unrounded through a switch.
          const precision = this.#fieldPrecision();
          // A paste is written as a plain number rounded on its own digits,
          // as pasteAmount does; typed text keeps its comma or dot.
          this.amountTarget.value =
            pastedText !== null
              ? this.#withDecimal(decimalOutputText(pastedText, precision), pastedDecimal)
              : formatAmountForDisplay(parsedAmount, precision, pasted ? undefined : rawValue, {
                  precision: typedPrecision,
                  delimiter: typedDelimiter,
                });
        }
      }

      this.symbolTarget.innerText = currencyData.symbol;
      this.separatorValue = currencyData.separator;
      this.delimiterValue = currencyData.delimiter ?? "";
      this.separatorCurrencyValue = currency;
      // The new currency's step can change the rounding the bounds are
      // checked against, and assigning .value above fires no "input".
      this.updateValidity();
      // Assigning .value fires no "input" either, so controllers that derive
      // numbers from this amount hear about the new text and step here.
      this.dispatch("reformatted");
      // Only now, with derived numbers (a calculated rate) up to date.
      this.#sendWaitingSubmit();
      // The text now carries the landed currency's reading.
      this.readAtSwitch = undefined;
      this.#rerenderAfterSwitch();
      this.#renderCalculator();
    }).catch(() => {
      // Catch prevents Unhandled Promise Rejection for network failures.
      // The text keeps the previous currency's reading; it is rendered again
      // below so the preview and hint match what the field will submit.
      if (requestId !== this.requestSequence) return;
      this.switchUnsettled = false;
      // A kept paste still has no reading, so it stays invalid until edited;
      // a later paste is read at once with the unhinted rules (pasteAmount).
      clearTimeout(this.lookupTimer);
      this.lookupFailed = true;
      // Text typed while it loaded is now read with the unhinted rules.
      this.#settleTypedText();
      this.#rerenderAfterSwitch();
    });
  }

  // Checks the amount again once a currency lookup is over, and sends a
  // submit that only waited for it (an auto-saving field, or Enter pressed
  // while it loaded), so that edit is not lost.
  #settleTypedText() {
    this.updateValidity();
    this.#sendWaitingSubmit();
  }

  #sendWaitingSubmit() {
    if (!this.submitAwaitingLookup) return;

    this.submitAwaitingLookup = false;
    // Sent only for the form as the user submitted it: another account or
    // field chosen since needs a submit of its own.
    if (this.formChangedSinceSubmit) return;
    if (this.amountTarget.checkValidity()) this.form?.requestSubmit();
  }

  // Marks a submit attempt of the form until its own event is over: a
  // requestSubmit(), a click on a submit button, or Enter in one of its
  // fields (implicit submission). The browser validates, and fires
  // "invalid", within that event.
  noteSubmitAttempt(event) {
    if (event.type === "click") {
      const submitter = event.target.closest?.("button, input");
      if (!submitter || submitter.type !== "submit" || submitter.form !== this.form) return;
    } else if (event.type === "keydown") {
      if (event.key !== "Enter" || !(event.target instanceof HTMLInputElement)) return;
    }
    this.submitAttempting = true;
    clearTimeout(this.submitAttemptTimer);
    this.submitAttemptTimer = setTimeout(() => {
      this.submitAttempting = false;
    }, 0);
  }

  // The browser refused a submit; if only because typed text waits for the
  // currency lookup, it is sent once that lands (see #settleTypedText). An
  // "invalid" outside a submit attempt is a validity check, not a submit.
  noteRefusedSubmit() {
    if (!this.submitAttempting || !this.#typedAwaitingLookup()) return;
    this.submitAwaitingLookup = true;
    this.formChangedSinceSubmit = false;
    this.valuesAtSubmit = new Map(
      Array.from(this.form?.elements ?? []).map((element) => [element, this.#fieldValue(element)]),
    );
  }

  #fieldValue(element) {
    return ["checkbox", "radio"].includes(element.type) ? element.checked : element.value;
  }

  // An edit of another of the form's fields (an "input" or "change" that
  // leaves it different from when the submit was refused: typed, or
  // announced by a picker, as an account choice is) while a submit waits for
  // the lookup cancels that submit. Values scripts set without one (an
  // exchange-rate quote, a rate worked out from the amount) do not.
  noteFormEdit(event) {
    if (!this.submitAwaitingLookup || event.target === this.amountTarget || event.moneyFieldLeft) return;
    // A value a form controller wrote itself (an exchange-rate quote or a
    // worked-out rate in a money field) is no edit either.
    if (event.moneyFieldWritten) return;
    // The browser's own "change" for text typed before the submit comes
    // when the submit moves focus away from it: the value is the same.
    if (event.target.form && this.valuesAtSubmit?.get(event.target) === this.#fieldValue(event.target)) return;
    this.formChangedSinceSubmit = true;
  }

  // Number inputs silently reject pasted formatted values ("20,000 ",
  // "1.234,56", "$1,234.56"), leaving the field blank. Intercept the paste,
  // parse the amount, and insert the plain number instead so copy/paste from
  // statements and spreadsheets just works. Text that is not an amount is left
  // to the browser. The selected currency's decimal separator settles pastes
  // that read both ways, so "1,234" in a euro field is 1.234, not 1234.
  pasteAmount(event) {
    // A drop into an input carries its text in event.data, with no
    // dataTransfer, in some browsers.
    const text =
      (event.clipboardData || event.dataTransfer || window.clipboardData)?.getData("text") ||
      event.data ||
      "";
    const pending = this.#currencyPending();
    const precision = pending ? null : this.#fieldPrecision();
    // While a currency switch is loading, a paste that reads differently
    // with a dot or a comma decimal ("1,234") is kept as pasted text, so the
    // lookup reads it as a paste with the new currency's separator when it
    // lands (see updateAmount). Until then, or until it is edited if that
    // lookup fails, the field is invalid (see updateValidity). A paste into
    // an expression or after a sign typed before the switch ("100-|") goes in
    // at the caret now, read with the previous currency's separator (still the
    // installed one, as for the text typed there). Into text typed since the
    // switch ("-|"), which is the new currency's, it goes in as pasted and
    // waits the same way: only its own text is read when the lookup lands, so
    // the expression around it is kept.
    const input = this.amountTarget;
    const start = input.selectionStart ?? input.value.length;
    const end = input.selectionEnd ?? input.value.length;
    // A field holding an expression ("12.50+4.30", "2*(3+", "(25)") takes a
    // paste at the cursor or over the selection, wherever that is, the way
    // typing it would, and so does a paste right after a sign, an operator
    // or an opening bracket ("-|" + "25" is -25). Only a plain amount with
    // nothing such before the cursor, or the whole text selected, is replaced.
    const afterOperator = /[+\-*/×÷−–(]\s*$/.test(input.value.slice(0, start));
    const replacesAll =
      (start === 0 && end === input.value.length) ||
      (!this.#holdsExpression(input.value) && !afterOperator);
    const typedSinceSwitch = this.#editedSinceSwitch();
    if (pending && !this.lookupFailed && (replacesAll || typedSinceSwitch) && this.#pasteReadsBothWays(text)) {
      // A drop into other text goes in where it lands, kept there for the
      // lookup the same way (see #keepDropForLookup).
      if (!replacesAll && event.inputType === "insertFromDrop") {
        this.droppedAmount = { raw: text, before: input.value, keep: true };
        return;
      }
      event.preventDefault();
      const kept = text.trim();
      if (replacesAll) {
        input.value = kept;
      } else {
        input.setRangeText(kept, start, end, "end");
      }
      input.dispatchEvent(new Event("input", { bubbles: true }));
      // Set after the "input" above, which follows the pastes held before
      // this one (see #followKeptPaste); this one is held with them.
      const held = replacesAll ? [] : [...(this.#pasteAwaitingLookup() ? this.#keptRanges() : []), [start, start + kept.length]];
      this.pastedDuringSwitch = input.value;
      this.#setKeptRanges(held);
      this.updateValidity();
      return;
    }
    // A field without the paste hint (an exchange rate, which has no
    // currency) leaves a plain number that reads both ways to the browser,
    // read as typed text; a statement amount ("$1,234", "+1,234",
    // "1 234,567") is read here, the same way.
    // Without a currency, a single separator before three digits is read the
    // way a typed one is, as the decimal point ("1,234" is 1.234 whether or
    // not "$" was copied with it).
    let separator = this.#pasteSeparator();
    if (!this.pasteHintValue && this.#pasteReadsBothWays(text)) {
      if (PLAIN_NUMBER_INPUT.test(normalizeOperators(text))) {
        // Left to the browser, which inserts it at the caret: the result,
        // not only the paste, has to be a plain number ("0.70" + "-0,100"
        // at the end is not).
        if (!this.calculatorValue && this.#rejectsAsPastedNumber(this.amountTarget, normalizeOperators(text))) {
          event.preventDefault();
          this.#showHint(this.rejectedNumberHintValue);
        }
        return;
      }
      separator = text.match(/[.,]/)[0];
    }
    // Without the calculator typing reads no brackets at all, so pasted ones
    // are the accounting negative ("(25)" from a statement is -25).
    const read = this.#readOptions();
    const pasted = readAmountPaste(text, {
      // While a switch loads, a paste into an expression is read with the
      // previous currency's separator, still the installed one; once that
      // lookup has failed, with the unhinted rules, as any new paste is.
      separator: pending && !this.lookupFailed && !replacesAll ? this.separatorValue : separator,
      precision,
      typedGroups: this.calculatorValue,
      read,
    });
    if (pasted === null) {
      if (!this.calculatorValue && this.#rejectsAsPastedNumber(this.amountTarget, normalizeOperators(text))) {
        event.preventDefault();
        this.#showHint(this.rejectedNumberHintValue);
      } else if (this.calculatorValue && typingReads(text, { read })) {
        // Refused as a statement amount ("-(1,200)", two minuses), but typing
        // would read it as something else (-1.2): never leave it to that.
        event.preventDefault();
        this.#showHint(this.invalidExpressionHintValue);
      }
      return;
    }

    // Without the calculator a paste is always typed at the cursor when other
    // text stays around it, and the result must stay one plain number.
    const atCaret =
      !this.calculatorValue && `${input.value.slice(0, start)}${input.value.slice(end)}`.trim() !== "";
    const number = this.#pastedNumber({ pasted, precision, read }, text, false);
    // A drop into other text is left to the browser, which puts it where it
    // was dropped, not at the old selection; the number it reads as is
    // written over it there (see #replaceDroppedAmount). The same number
    // without the calculator must still leave one plain number, checked on
    // the text before the drop as for a paste at the cursor.
    if ((!replacesAll || atCaret) && event.inputType === "insertFromDrop") {
      if (!this.calculatorValue && this.#rejectsAsPastedNumber(input, number)) {
        event.preventDefault();
        this.#showHint(this.rejectedNumberHintValue);
        return;
      }
      this.droppedAmount = { raw: text, before: input.value, atCaret: number, whole: number };
      return;
    }

    event.preventDefault();
    if (!replacesAll || atCaret) {
      // As typing it there would read (see #caretText): a "+" kept as the
      // operator, refused when it would join a number too long to read.
      const placed = this.#caretText(number, text, input.value, start, end);
      if (placed === null) {
        this.#showHint(this.invalidExpressionHintValue);
        return;
      }
      if (!this.calculatorValue && this.#rejectsAsPastedNumber(input, placed)) {
        this.#showHint(this.rejectedNumberHintValue);
        return;
      }
      input.setRangeText(placed, start, end, "end");
    } else {
      input.value = this.#pastedNumber({ pasted, precision, read }, text, true);
    }

    // Validation and the goal form's suggestion listen for "input", and
    // assigning .value emits none. The "change" an auto-submitting field saves
    // on comes when the field is left (normalizeAmount), as after typing, so
    // an amount still being edited after the paste is not saved half-done.
    this.amountTarget.dispatchEvent(new Event("input", { bubbles: true }));
    this.pastedSinceChange = true;
  }

  // The amount field is a plain text input (not type="number"), so it accepts
  // a comma decimal ("12,50"), a locale-formatted amount ("1.234,56"), or a
  // simple arithmetic expression ("12.50+4.30"), same as pasting does. Runs
  // on blur so the raw text is normalized to a plain number before the field
  // loses focus (including via a submit button click, which blurs the
  // previously focused field before the click fires). Leaves the field
  // untouched when the text isn't a valid amount or expression, so a typo
  // isn't silently replaced with 0 and existing required/numeric validation
  // still catches it on submit.
  normalizeAmount() {
    const raw = this.amountTarget.value;
    if (typeof raw !== "string" || raw.trim() === "") return;

    // Text that came without an input event (a script, some autofill) still
    // has the validity of what was there before; check it on leaving.
    this.updateValidity();

    if (this.#isUnreadAfterCurrencySwitch()) return;
    // The new currency's lookup reformats the text when it lands; rounding
    // it now would use the previous currency's precision.
    if (this.#currencyPending()) return;
    // A field without the calculator never works out an expression that
    // reached it some other way (autofill, undo, a script): validation
    // flags it instead.
    if (!this.#acceptsText(raw)) return;

    const precision = this.#fieldPrecision();
    const result = evaluateAmountExpression(raw, this.#readOptions());
    if (result === null) {
      // Left unread: the preview shows what is missing (see #renderPreview),
      // also when focus moved to the calculator button inside the field.
      this.updatePreview();
      return;
    }

    // An unrounded field keeps a plain number as typed (see #submittedText).
    const formatted =
      precision === null && plainNumberText(raw) !== null
        ? raw
        : precision !== null
          ? this.#withRawSeparator(submittedAmountText(result, precision, raw, this.#readOptions()), raw)
          : formatAmountForDisplay(result, precision, raw, this.#readOptions());
    // Leaving a field without editing it is not a change: an auto-submitting
    // field listening for "change" must not save on a plain blur. A paste
    // left its change for this blur (see pasteAmount), so that one is sent.
    if (formatted === raw) {
      if (this.pastedSinceChange) {
        this.pastedSinceChange = false;
        this.#announceLeftText("change");
      }
      return;
    }

    this.pastedSinceChange = false;
    this.amountTarget.value = formatted;
    this.#announceLeftText("input");
    this.#announceLeftText("change");
  }

  // The events leaving the field sends for text it already held (written out
  // in full, or a paste's deferred change). They are marked, so another money
  // field's submit waiting for its lookup (see noteFormEdit) does not take
  // them for an edit made after it: leaving this field is what a submit
  // attempt does first.
  #announceLeftText(type) {
    const event = new Event(type, { bubbles: true });
    event.moneyFieldLeft = true;
    this.amountTarget.dispatchEvent(event);
  }

  // iOS/Android's decimal keypad (inputmode="decimal") has no +/-/*/÷ keys,
  // so typing an expression on a phone is only possible with a physical
  // keyboard. These buttons (the operator row the calculator button opens)
  // insert an operator at the cursor position instead.
  // Bound to "mousedown"/"touchstart", not "click": those fire before the
  // input loses focus, so calling preventDefault() here stops the field
  // from blurring (which would otherwise dismiss the on-screen keyboard).
  // Also bound to "keydown.enter"/"keydown.space" for keyboard activation;
  // preventDefault there is harmless (DS::Button is type="button", and the
  // only other default it'd stop is page scroll on Space) and keeps the key
  // from also activating the button as a click.
  // And bound to "click" for assistive technology, which can activate a
  // button with a click alone (detail 0). A click that follows a press has
  // detail > 0 and is skipped, so the operator is inserted once.
  insertOperator(event) {
    if (event.type === "click" && event.detail !== 0) return;
    event.preventDefault();
    // Never change a disabled amount, whatever reached the button.
    if (this.amountTarget.disabled) return;
    const operator = event.params.operator;
    const input = this.amountTarget;

    input.focus();
    const start = input.selectionStart ?? input.value.length;
    const end = input.selectionEnd ?? input.value.length;

    if (typeof input.setRangeText === "function") {
      input.setRangeText(operator, start, end, "end");
    } else {
      input.value = input.value.slice(0, start) + operator + input.value.slice(end);
    }

    input.dispatchEvent(new Event("input", { bubbles: true }));
  }

  // "=" in the operator row: the same evaluation as leaving the field, run in
  // place so the on-screen keyboard stays up. Bound like insertOperator.
  // Bound to the press (like the operators, to keep focus in the field) and
  // to click. A click after a press has detail > 0 and is skipped; a click
  // with detail 0 comes from assistive technology or the keyboard alone.
  evaluateNow(event) {
    if (event.type === "click" && event.detail !== 0) return;
    event.preventDefault();
    if (this.amountTarget.disabled) return;
    this.amountTarget.focus();
    this.normalizeAmount();
    this.#settle();
  }

  // Enter submits the form (or is blocked by the validity above), so the text
  // is left as typed and only read as finished; rewriting it here would fire
  // a "change" an auto-submitting form submits on, a second time.
  settleOnEnter(event) {
    if (event.key !== "Enter" || event.isComposing) return;
    this.#settle();
  }

  // Reads the text as finished: an unfinished one ("2*(3+4", "12+") shows
  // what is missing instead of a preview, until it is edited.
  #settle() {
    this.settled = true;
    this.#clearHint();
    this.#renderPreview();
  }

  // After a currency switch the text may read differently (another
  // precision), not at all, or not yet (unread). The switch fires no "input",
  // and a pointer press on the picker must not hold the render back the way
  // it does for leaving the field (see updatePreview).
  #rerenderAfterSwitch() {
    this.#clearHint();
    this.#renderPreview();
  }

  // Shows the result of a typed expression next to the amount ("= 16.80"),
  // and a hint under the amount when the text cannot be read: typed text
  // should never be ignored or rejected without the user seeing why. A
  // single amount or an empty field shows nothing.
  updatePreview() {
    this.#clearHint();
    // Leaving the field by a press evaluates the amount (see normalizeAmount),
    // which would empty the preview and, in a narrow field, remove its line.
    // Keep it until the press's click has landed; the collapse updates it.
    if (!this.element.contains(document.activeElement) && this.#pointerPending()) return;

    this.#renderPreview();
  }

  #renderPreview() {
    // A field without the calculator has no result slot but still shows hints.
    if (!this.hasPreviewTarget && !this.hasHintTarget) return;

    const typed = this.amountTarget.value;
    let text = "";
    let hint = this.hint || "";
    if (typed.trim() === "") {
      // Nothing to read.
    } else if (this.#isUnreadAfterCurrencySwitch()) {
      // Typed for the previous currency and not read with the new one's rules.
      hint ||= this.reenterAmountHintValue;
    } else if (!this.#acceptsText(typed)) {
      // An expression that reached a field without the calculator another
      // way (autofill, undo) is invalid there, whatever it works out to.
      hint ||= this.rejectedNumberHintValue;
    } else if (this.settled || document.activeElement !== this.amountTarget) {
      // Left, "=" or Enter: the text is finished, so it is previewed only as
      // it will be submitted, never completed. What is missing is named.
      const result = evaluateAmountExpression(typed, this.#readOptions());
      if (result === null) {
        hint ||= this.#unfinishedHint(typed) || this.invalidExpressionHintValue;
      } else if (isAmountExpression(typed)) {
        text = `= ${formatAmountForDisplay(result, this.#submitPrecision(), typed, this.#readOptions())}`;
      }
    } else {
      // An expression still being typed ("12+4+", "12+4,", "2*(3+4") shows the
      // result of its finished part, so the result does not blink out at each
      // operator or open parenthesis.
      const raw = this.#closeOpenGroups(typed.replace(/[\s+\-*/.,(]+$/, ""));
      const result = raw === "" ? undefined : evaluateAmountExpression(raw, this.#readOptions());
      if (result === null) {
        hint ||= this.invalidExpressionHintValue;
      } else if (result !== undefined && isAmountExpression(raw)) {
        text = `= ${formatAmountForDisplay(result, this.#submitPrecision(), raw, this.#readOptions())}`;
      }
    }
    // Both are live regions: written only when they change, so a screen
    // reader does not announce the same hint again on every keystroke.
    for (const preview of this.previewTargets) {
      if (preview.textContent !== text) preview.textContent = text;
    }
    for (const target of this.hintTargets) {
      if (target.textContent !== hint) target.textContent = hint;
    }
  }

  // What a finished text that does not read still needs, when only its end is
  // missing: an operator or separator to finish, or a bracket to close. Text
  // that stays unreadable with those added gets the general hint.
  #unfinishedHint(typed) {
    const trimmed = normalizeOperators(typed).trim();
    const finished = trimmed.replace(/[\s+\-*/.,(]+$/, "");
    const closed = this.#closeOpenGroups(finished);
    if (finished === "" || evaluateAmountExpression(closed, this.#readOptions()) === null) return null;
    if (finished !== trimmed) return this.finishExpressionHintValue;
    if (closed !== finished) return this.closeGroupHintValue;
    return null;
  }

  // Appends the closing parentheses an expression is still missing, so
  // "2*(3+4" previews as 2*(3+4). More closing than opening ones stay as
  // typed (and invalid).
  #closeOpenGroups(text) {
    const open = (text.match(/\(/g) || []).length - (text.match(/\)/g) || []).length;
    return open > 0 ? `${text}${")".repeat(open)}` : text;
  }

  // A keystroke the field does not take (a letter, a second decimal point in
  // one number) shows why for a moment under the amount, instead of nothing
  // happening at all.
  #showHint(message) {
    if (!this.hasHintTarget || !message) return;
    clearTimeout(this.hintTimer);
    this.hint = message;
    this.#renderPreview();
    this.hintTimer = setTimeout(() => {
      this.hint = null;
      this.#renderPreview();
    }, 2500);
  }

  #clearHint() {
    clearTimeout(this.hintTimer);
    this.hint = null;
  }

  // Fades the input's left edge while the start of a long expression is
  // scrolled out of view. Only a visual cue: the text stays scrollable and
  // editable with the cursor, a click or a swipe.
  updateOverflow = () => {
    requestAnimationFrame(() => {
      this.amountTarget.toggleAttribute("data-clipped", this.amountTarget.scrollLeft > 0);
    });
  };

  // A press on the calculator button never takes focus: from the amount that
  // would close the on-screen keyboard on a phone.
  keepFocus(event) {
    event.preventDefault();
  }

  // Toggles what is on screen, not only the stored choice: with the field
  // unfocused the row is closed even when the choice is "open", and the
  // button then opens it. A pointer press moves focus to the amount so the
  // keyboard comes up; a keyboard press (detail 0) leaves focus on the button.
  toggleCalculator(event) {
    storeCalculatorOpen(!(calculatorOpen && this.focused));
    if (event?.detail !== 0 && document.activeElement !== this.amountTarget) {
      this.amountTarget.focus();
    } else if (!this.element.contains(document.activeElement)) {
      // A click alone (assistive technology, detail 0) from outside the
      // field: focus the button, so the row it opens is not inert.
      this.toggleTarget.focus();
    }
    this.focused = this.element.contains(document.activeElement);
    this.#renderCalculator();
  }

  handleFocusIn(event) {
    // Back in the amount, the text is being typed again (see #renderPreview).
    if (event?.target === this.amountTarget) this.settled = false;
    this.#cancelPendingCollapse();
    this.focused = true;
    this.#renderCalculator();
    this.#renderPreview();
  }

  // Closing the row moves everything below the field up. When focus leaves
  // because of a press elsewhere, wait for that press's click before closing,
  // so the click is not lost to the shift. Keyboard focus changes close it
  // right away.
  handleFocusOut(event) {
    if (event.relatedTarget && this.element.contains(event.relatedTarget)) return;

    this.#cancelPendingCollapse();
    const collapse = () => {
      this.pendingCollapse = null;
      if (this.element.contains(document.activeElement)) return;
      this.focused = false;
      this.#renderCalculator();
      this.#renderPreview();
      this.updateOverflow();
    };

    if (!this.#pointerPending()) {
      collapse();
      return;
    }

    const afterClick = () => {
      document.removeEventListener("click", afterClick, true);
      clearTimeout(fallback);
      this.pendingCollapse = setTimeout(collapse, 0);
      this.cancelCollapse = () => clearTimeout(this.pendingCollapse);
    };
    // No click after all (released elsewhere, or no click target): close once
    // the press and its click grace time are over. A press that is still held
    // keeps the row open; pointercancel and window blur end it.
    const giveUp = () => {
      if (this.#pointerPending()) {
        fallback = setTimeout(giveUp, 250);
      } else {
        afterClick();
      }
    };
    document.addEventListener("click", afterClick, true);
    let fallback = setTimeout(giveUp, 1000);
    this.cancelCollapse = () => {
      document.removeEventListener("click", afterClick, true);
      clearTimeout(fallback);
      clearTimeout(this.pendingCollapse);
    };
  }

  #pointerPending() {
    return (
      this.pointer.pressed ||
      performance.now() - this.pointer.releasedAt < POINTER_CLICK_GRACE_MS
    );
  }

  pointerPressed() {
    this.pointer.pressed = true;
  }

  pointerReleased() {
    this.pointer.pressed = false;
    this.pointer.releasedAt = performance.now();
  }

  // A press whose release never arrives (the window lost focus meanwhile)
  // must not keep the row waiting.
  resetPointer() {
    this.pointer.pressed = false;
  }

  // A Turbo morph puts the server's markup back (row closed and inert,
  // default placeholder) without reconnecting the controller, so the state
  // shown on screen is applied again.
  refresh() {
    this.#renderCalculator();
    this.updatePreview();
    this.updateOverflow();
  }

  #cancelPendingCollapse() {
    this.cancelCollapse?.();
    this.cancelCollapse = null;
  }

  // The value displayed on screen may use a comma decimal (see
  // formatAmountForDisplay in evaluate_amount_expression.js), but the
  // server only accepts a dot — Rails' decimal typecast doesn't treat a
  // comma as a decimal point, it just strips it, silently turning "54,43"
  // into 5443. The "formdata" event fires whenever this field's form is
  // serialized — on a native submit and on Turbo's fetch-based one alike —
  // so the submitted entry can be rewritten to the canonical dot form right
  // here, without touching what's still on screen.
  canonicalizeForSubmit(event) {
    if (!this.hasAmountTarget || this.amountTarget.disabled) return;
    // An unnamed field (a helper input such as the exchange-rate tab's
    // destination amount) isn't part of the submitted data.
    if (!this.amountTarget.name) return;

    const canonical = this.#submittedText();
    if (canonical === null) return;

    const name = this.amountTarget.name;
    if (!name.includes("[]")) {
      event.formData.set(name, canonical);
      return;
    }

    // A row field named as an array ("rate_changes[][rate]") shares its name
    // with every other row, and set() would collapse them all into one entry.
    // Only this field's own entry is replaced, in place, because the server
    // groups the rows by the order of their entries.
    const position = [...this.form.elements]
      .filter((element) => element.name === name && !element.matches(":disabled"))
      .indexOf(this.amountTarget);
    const entries = [...event.formData.entries()];
    for (const key of new Set(entries.map(([key]) => key))) event.formData.delete(key);
    let seen = 0;
    for (const [key, value] of entries) {
      const own = key === name && seen++ === position;
      event.formData.append(key, own ? canonical : value);
    }
  }

  // The amount this field submits as a number, or null when the text is
  // blank or not an amount. Controllers that derive numbers from the field
  // (the exchange-rate tabs) read it here, so they match what is sent.
  submittedAmount() {
    const canonical = this.#submittedText();
    return canonical === null ? null : Number(canonical);
  }

  #withRawSeparator(text, raw) {
    return raw.includes(",") ? text.replace(".", ",") : text;
  }

  #submittedText() {
    const raw = this.amountTarget.value;
    if (typeof raw !== "string" || raw.trim() === "") return null;

    if (this.#isUnreadAfterCurrencySwitch()) return null;
    // A field without the calculator never works out an expression that
    // reached it some other way (autofill, undo, a script): validation
    // flags it instead.
    if (!this.#acceptsText(raw)) return null;

    // A paste kept for the pending lookup has no reading yet (see
    // updateValidity, which holds the submit until it lands or is edited).
    if (this.#pasteAwaitingLookup()) return null;

    const precision = this.#submitPrecision();
    const result = evaluateAmountExpression(raw, this.#readOptions());
    if (result === null) return null;
    // The same text the bound check and the preview use (submittedAmountText).
    return submittedAmountText(result, precision, raw, this.#readOptions());
  }

  // The separator belongs to the currency it was rendered or last fetched for.
  // While a currency switch is still loading, or after it failed to load, that
  // is not the selected currency, so the paste falls back to the unhinted
  // heuristic instead of settling it with another currency's separator.
  #pasteSeparator() {
    if (this.#currencyPending()) return undefined;

    return this.separatorValue;
  }

  // How typed text is read: the field's precision and its currency's
  // thousands delimiter, which a decimal factor in a whole-number field
  // cannot use (see evaluateAmountExpression). Text edited while a currency
  // switch is loading was typed for the new currency, whose rules are not
  // known yet, so it is read as a plain decimal rather than by the previous
  // currency's grouping rules ("1,234" after JPY to USD is not 1234).
  // While a currency switch is still loading, the installed precision is
  // the previous currency's; the amount is then submitted (and its bounds
  // checked) unrounded rather than rounded to it.
  #submitPrecision() {
    return this.#currencyPending() ? null : this.#fieldPrecision();
  }

  #readOptions() {
    if (this.#currencyPending() && this.#editedSinceSwitch()) {
      return { precision: null, delimiter: "" };
    }
    return {
      precision: this.#fieldPrecision(),
      delimiter: this.delimiterValue,
      limit: this.#limit(),
    };
  }

  // The largest magnitude the field's bounds allow. Amounts of money keep
  // the parser's own cap; a quantity field (decimal_field) may go higher.
  #limit() {
    const bounds = [
      this.hasMinValue ? this.minValue : 0,
      this.hasMaxValue ? this.maxValue : 0,
    ].filter(Number.isFinite);
    return Math.max(0, ...bounds.map(Math.abs));
  }

  #pasteReadsBothWays(text) {
    const withDot = parseAmountPaste(text, { separator: ".", precision: null });
    const withComma = parseAmountPaste(text, { separator: ",", precision: null });
    return withDot !== withComma;
  }

  // The text when the pending currency switch began (see updateAmount),
  // stored on the amount input like pastedDuringSwitch, so a restored copy
  // of the page still tells text typed for the new currency from older text.
  get textAtSwitch() {
    return this.amountTarget.dataset.textAtSwitch;
  }

  set textAtSwitch(text) {
    // A new snapshot starts with no edit since it (see #editedSinceSwitch).
    delete this.amountTarget.dataset.editedSinceSwitch;
    delete this.amountTarget.dataset.earlierTextEdited;
    this.amountTarget.dataset.textBeforeEdit = text ?? "";
    if (text === undefined) {
      delete this.amountTarget.dataset.textAtSwitch;
    } else {
      this.amountTarget.dataset.textAtSwitch = text;
    }
  }

  // A paste kept for a pending lookup (see pasteAmount), stored on the
  // amount input like unreadText, so a restored copy of the page keeps it.
  get pastedDuringSwitch() {
    return this.amountTarget.dataset.pastedDuringSwitch;
  }

  set pastedDuringSwitch(text) {
    if (text === undefined) {
      delete this.amountTarget.dataset.pastedDuringSwitch;
      delete this.amountTarget.dataset.pastedRange;
    } else {
      this.amountTarget.dataset.pastedDuringSwitch = text;
    }
  }

  // Replaces a paste kept inside an expression (its "start,end" in the text)
  // with its reading as a paste in the looked-up currency.
  #readKeptPaste([start, end], currencyData) {
    const input = this.amountTarget;
    const raw = input.value.slice(start, end);
    const precision = this.#fieldPrecision();
    const read = { precision, delimiter: currencyData.delimiter ?? "" };
    const pasted = readAmountPaste(raw, { separator: currencyData.separator, precision, read, typedGroups: this.calculatorValue });
    if (pasted === null) return false;
    // Put in as pasteAmount puts a paste at the caret: an explicit "+" kept
    // as the operator, and left as pasted if it would not read there.
    const number = this.#caretText(this.#pastedNumber({ pasted, precision, read }, raw, false), raw, input.value, start, end);
    if (number === null) return false;
    input.setRangeText(number, start, end, "end");
    return true;
  }

  // True while the field holds a paste kept for the pending lookup.
  #pasteAwaitingLookup() {
    return (
      this.pastedDuringSwitch !== undefined &&
      this.amountTarget.value === this.pastedDuringSwitch
    );
  }

  // True while text typed since a currency switch waits for its lookup.
  #typedAwaitingLookup() {
    return this.#currencyPending() && this.#editedSinceSwitch() && !this.lookupFailed;
  }

  // True when the text was edited after the last currency switch started,
  // even back to the same text ("1.23" selected and typed again).
  #editedSinceSwitch() {
    return (
      this.textAtSwitch !== undefined &&
      (this.amountTarget.value !== this.textAtSwitch || "editedSinceSwitch" in this.amountTarget.dataset)
    );
  }

  // After an edit, keeps a paste held inside an expression for the lookup
  // (see pasteAmount) when the edit left the pasted number as it was
  // ("100+1,234" with "+2" typed after it), moving its place with the text
  // around it; an edit of the number itself, or of a paste that was the
  // whole amount, makes it typed text.
  #followKeptPaste() {
    const kept = this.pastedDuringSwitch;
    const ranges = this.#keptRanges();
    this.pastedDuringSwitch = undefined;
    if (kept === undefined || ranges.length === 0) return;

    const value = this.amountTarget.value;
    let same = 0;
    while (same < kept.length && kept[same] === value[same]) same++;
    let sameEnd = 0;
    while (
      sameEnd < kept.length - same &&
      sameEnd < value.length - same &&
      kept[kept.length - 1 - sameEnd] === value[value.length - 1 - sameEnd]
    ) {
      sameEnd++;
    }
    // Each held paste the edit left alone is kept, moved with the text.
    const followed = ranges.flatMap(([start, end]) => {
      let moved;
      if (kept.length - sameEnd <= start) {
        moved = start + value.length - kept.length;
      } else if (same >= end) {
        moved = start;
      } else {
        return [];
      }
      const movedEnd = moved + end - start;
      // Still the same number, not joined to digits typed next to it.
      if (value.slice(moved, movedEnd) !== kept.slice(start, end)) return [];
      if (/[\d.,]/.test(value[moved - 1] ?? "") || /[\d.,]/.test(value[movedEnd] ?? "")) return [];
      return [[moved, movedEnd]];
    });
    if (followed.length === 0) return;

    this.pastedDuringSwitch = value;
    this.#setKeptRanges(followed);
  }

  // When the text is the switch's text with more added after it, writes the
  // amounts already in that earlier text (those added or subtracted, not a
  // factor of * or /, which is never grouping) as the plain numbers the
  // previous currency read them as, with the new currency's decimal
  // separator, so the new currency's rules read them the same: "1,234+100"
  // from JPY to USD is 1234+100, not 1.234+100. A number the added text
  // continues ("1,23" + "4") is the new currency's.
  #keepEarlierOperands(read, separator) {
    const earlier = this.textAtSwitch;
    const value = this.amountTarget.value;
    if (!earlier || !value.startsWith(earlier) || value === earlier) return;
    // Retyped, not added to: "1,234+100" typed over "1,234+" is the new
    // currency's text throughout.
    if ("earlierTextEdited" in this.amountTarget.dataset) return;

    const continued = /[\d.,]$/.test(earlier) && /^[\d.,]/.test(value.slice(earlier.length));
    // Read against the whole text: a bracket the earlier text opened can
    // close in what was added, and make its contents a factor.
    const normalized = normalizeOperators(value);
    let rewritten = "";
    let last = 0;
    for (const match of earlier.matchAll(/\d[\d.,]*/g)) {
      const start = match.index;
      const end = start + match[0].length;
      const factor = this.#isFactorAt(normalized, start, end);
      const plain = factor || (continued && end === earlier.length) ? null : exactAmountText(match[0], read);
      rewritten += earlier.slice(last, start) + (plain === null ? match[0] : separator === "," ? plain.replace(".", ",") : plain);
      last = end;
    }
    rewritten += earlier.slice(last);
    if (rewritten !== earlier) this.amountTarget.value = rewritten + value.slice(earlier.length);
  }

  // Notes an edit that changed the text the pending switch began with, not
  // only text after it (see #keepEarlierOperands): its first change is
  // before the end of that text.
  #noteEarlierTextEdit() {
    const dataset = this.amountTarget.dataset;
    const previous = dataset.textBeforeEdit ?? "";
    const value = this.amountTarget.value;
    let same = 0;
    while (same < previous.length && previous[same] === value[same]) same++;
    if (same < this.textAtSwitch.length) dataset.earlierTextEdited = "";
    dataset.textBeforeEdit = value;
  }

  // Whether the number at start..end of the (normalized) text is a factor:
  // next to * or /, or inside brackets that are ("(150.000)*12"), as the
  // evaluator reads factors.
  #isFactorAt(text, start, end) {
    // Signs before the number or bracket ("2*+1,234", "2*-(3)") are skipped,
    // as the evaluator reads them as part of the factor.
    const touchesFactor = (from, to) =>
      /[*/]$/.test(this.#withoutSigns(text.slice(0, from))) ||
      /[*/]/.test(text.slice(to).replace(/^\s+/, "").slice(0, 1));
    if (touchesFactor(start, end)) return true;
    // Each bracket around the number, from the innermost out.
    let open = start;
    let close = end;
    for (;;) {
      open = this.#openingBracketBefore(text, open);
      if (open === -1) return false;
      close = this.#closingBracketFrom(text, close);
      if (touchesFactor(open, close === -1 ? text.length : close + 1)) return true;
      if (close === -1) return false;
      close += 1;
    }
  }

  // Text before a number without the signs (unary + or -) that end it: a
  // sign follows the start, an operator or "(", a binary operator does not.
  #withoutSigns(before) {
    let text = before.replace(/\s+$/, "");
    while (/(^|[+\-*/(])\s*[+-]$/.test(text)) text = text.slice(0, -1).replace(/\s+$/, "");
    return text;
  }

  // The "(" that encloses position `from`, or -1.
  #openingBracketBefore(text, from) {
    let depth = 0;
    for (let index = from - 1; index >= 0; index--) {
      if (text[index] === ")") depth++;
      else if (text[index] === "(") {
        if (depth === 0) return index;
        depth--;
      }
    }
    return -1;
  }

  // The ")" that closes the bracket enclosing position `from`, or -1 while
  // it is still open.
  #closingBracketFrom(text, from) {
    let depth = 0;
    for (let index = from; index < text.length; index++) {
      if (text[index] === "(") depth++;
      else if (text[index] === ")") {
        if (depth === 0) return index;
        depth--;
      }
    }
    return -1;
  }

  // Where the pastes held inside an expression for the lookup are in the
  // text ("start,end;start,end"); none for a paste that is the whole amount.
  #keptRanges() {
    const ranges = this.amountTarget.dataset.pastedRange;
    return ranges ? ranges.split(";").map((range) => range.split(",").map(Number)) : [];
  }

  #setKeptRanges(ranges) {
    if (ranges.length === 0) {
      delete this.amountTarget.dataset.pastedRange;
    } else {
      this.amountTarget.dataset.pastedRange = ranges.map((range) => range.join(",")).join(";");
    }
  }

  // The text a currency switch could not read (see updateAmount), kept on the
  // amount input so a restored copy of the page (Turbo's cache on back
  // navigation, with a new controller) keeps it.
  get unreadText() {
    return this.amountTarget.dataset.unreadText;
  }

  set unreadText(text) {
    if (text === undefined) {
      delete this.amountTarget.dataset.unreadText;
    } else {
      this.amountTarget.dataset.unreadText = text;
    }
  }

  // True while the field still holds the text a currency switch could not
  // read (see updateAmount). Any edit clears it.
  #isUnreadAfterCurrencySwitch() {
    if (this.unreadText === undefined) return false;
    if (this.amountTarget.value === this.unreadText) return true;

    this.unreadText = undefined;
    return false;
  }

  #renderCalculator() {
    if (!this.hasOperatorsTarget) return;

    this.operatorsId ??= `money-field-operators-${++operatorsIdCount}`;
    this.operatorsTarget.id = this.operatorsId;
    // A disabled amount (rendered so, or disabled later by its form) keeps
    // the row closed, even when focus is on the currency select next to it.
    const expanded = calculatorOpen && this.focused && !this.amountTarget.disabled;
    this.operatorsTarget.toggleAttribute("data-expanded", expanded);
    // On a touch screen the result and hints move into the docked bar while
    // it is open, and stay in the field while it is closed. Each of them
    // already showing in the field when the bar opens keeps its space
    // ("keep"), so the field does not shrink and grow with the bar; one not
    // showing then reserves nothing ("hide"), so neither a result nor a hint
    // that appears while typing in the bar ever grows the field.
    for (const [attribute, targets] of [
      ["data-calculator-preview", this.previewTargets],
      ["data-calculator-hint", this.hintTargets],
    ]) {
      if (!expanded) {
        this.element.removeAttribute(attribute);
      } else if (!this.element.hasAttribute(attribute)) {
        const shown = targets.some((target) => target.textContent !== "");
        this.element.setAttribute(attribute, shown ? "keep" : "hide");
      }
    }
    if (expanded) this.updateKeyboardInset();
    this.operatorsTarget.inert = !expanded;
    this.amountTarget.placeholder =
      expanded && this.examplePlaceholderValue
        ? this.examplePlaceholderValue.replace("%{example}", this.#exampleExpression())
        : this.placeholderValue;

    if (!this.hasToggleTarget) return;
    this.toggleTarget.setAttribute("aria-controls", this.operatorsId);
    this.toggleTarget.setAttribute("aria-expanded", String(expanded));
    const label = expanded ? this.hideLabelValue : this.showLabelValue;
    if (label) this.toggleTarget.setAttribute("aria-label", label);
  }

  // An expression this field accepts, in its current currency: whole numbers
  // where the currency has no decimals, otherwise its decimal separator.
  #exampleExpression() {
    if (this.#fieldPrecision() === 0) return "1250+430";

    const separator = this.separatorValue === "," ? "," : ".";
    return `12${separator}50+4${separator}30`;
  }

  #currencySourceElement() {
    if (!this.hasCurrencySourceValue) return null;

    return this.form?.querySelector(this.currencySourceValue) ?? null;
  }

  // True while the picked currency's lookup has not landed, so the step and
  // separator still belong to the previous currency.
  #currencyPending() {
    const picker = this.hasCurrencyTarget
      ? this.currencyTarget
      : this.#currencySourceElement();
    return Boolean(picker && picker.value !== this.separatorCurrencyValue);
  }

  // The amount input's step already carries the selected currency's precision,
  // rendered server-side and refreshed by updateAmount, so it tracks the live
  // currency selection without a second lookup. BTC's step arrives as
  // "1.0e-08", so the decimal count is derived numerically rather than by
  // counting characters. Returns null when the step declares no precision —
  // step="any", which the trade amount, price and fee fields and the cost basis
  // editor use — so the pasted/normalized value is written unrounded instead of
  // being truncated to a default or display precision that would drop a
  // sub-cent price to "0.00". step="any" wins over the precision value for that
  // reason.
  // An operator after a number or bracket ("12+", "12.50+4.30") or any
  // bracket: text that is more than one plain amount.
  #holdsExpression(text) {
    const normalized = normalizeOperators(text);
    // An operator after an operand, as the evaluator reads one: a digit, a
    // trailing decimal separator ("12.+4") or a closing bracket.
    return /[()]/.test(normalized) || /[\d.,)]\s*[+\-*/]/.test(normalized);
  }

  // The text a paste puts in: at the cursor its plain number; as the whole
  // amount rounded on the pasted digits themselves, so the field holds
  // exactly what it submits and checks against its bounds. Either way with
  // the decimal point the amount was pasted with, as a typed comma is kept.
  #pastedNumber({ pasted, precision, read }, text, whole) {
    if (!whole) {
      // Digits alone go in as they are: at the caret they can complete a
      // number, and their leading zeros are part of it ("005" over the "000"
      // of "0.000" is 0.005, not 0.5).
      if (/^\s*\d+\s*$/.test(text)) return text.trim();
      // Digits past what one typed number holds are rounded off, as the
      // field rounds its own unrounded output (unroundedDecimalText).
      const number = pasted.text ?? submittedAmountText(pasted.value, null, text.trim(), read);
      return this.#withDecimal(fitsTypedNumber(number) ? number : unroundedDecimalText(number), pasted.decimal);
    }
    return this.#withDecimal(
      pasted.text === null
        ? submittedAmountText(pasted.value, precision, text.trim(), read)
        : decimalOutputText(pasted.text, precision),
      pasted.decimal,
    );
  }

  // The number a paste or drop puts in at `start`..`end` of `value`, as
  // typing it there would read: an explicit "+" stays where it is the
  // operator ("12+4|" + "+5" is 12+4+5, not 12+45), and null when the
  // number it joins ("1+2|" + a long one) would be longer than one typed
  // number, which the field could not read.
  #caretText(number, text, value, start, end) {
    const before = value.slice(0, start);
    const after = value.slice(end);
    const plus = /^\s*\+/.test(text) && !/^[+-]/.test(number) && /[\d.,)]\s*$/.test(before);
    const inserted = plus ? `+${number}` : number;
    const joinedBefore = /^[+-]/.test(inserted) ? "" : before.match(/[\d.,]*$/)[0];
    const joined = `${joinedBefore}${inserted}${after.match(/^[\d.,]*/)[0]}`;
    return fitsTypedNumber(joined) ? inserted : null;
  }

  // Finds the text a drop put in by comparing the field with its text before
  // the drop, and replaces it with its reading. False when the drop is not
  // found as dropped (the browser changed it, or moved text within the field).
  #replaceDroppedAmount({ raw, before, atCaret, whole: wholeText }) {
    const input = this.amountTarget;
    const start = this.#droppedAt(raw, before);
    if (start === undefined) return false;
    let refused = null;
    // Into an empty field the drop is the whole amount, as a paste there is.
    if (before.trim() === "") {
      input.value = wholeText;
    } else {
      const number = this.#caretText(atCaret, raw, before, start, start);
      // Without the calculator the text it leaves must still be one plain
      // number: "+1" dropped after "0.700" keeps its "+" as an operator,
      // which such a field does not take.
      const plain = number === null || this.#acceptsText(`${before.slice(0, start)}${number}${before.slice(start)}`);
      if (number === null || !plain) {
        // Not readable where it landed: the field is left as it was.
        input.value = before;
        input.setSelectionRange(start, start);
        refused = number === null ? this.invalidExpressionHintValue : this.rejectedNumberHintValue;
      } else {
        input.setRangeText(number, start, start + raw.length, "end");
      }
    }
    // Listeners that ran on the drop's own "input" saw the raw text.
    input.dispatchEvent(new Event("input", { bubbles: true }));
    // Named after that "input", which is an edit and clears a hint.
    if (refused) this.#showHint(refused);
    return true;
  }

  // Where the browser put dropped text, found by comparing the field with
  // its text before the drop; undefined when it is not there as dropped.
  #droppedAt(raw, before) {
    const after = this.amountTarget.value;
    if (after.length !== before.length + raw.length) return undefined;
    // The browser leaves the dropped text selected or the cursor after it;
    // any other place it fits is the same text.
    const fits = (at) =>
      at >= 0 && after.slice(at, at + raw.length) === raw && after.slice(0, at) + after.slice(at + raw.length) === before;
    const caret = (this.amountTarget.selectionEnd ?? after.length) - raw.length;
    return fits(caret) ? caret : [...Array(before.length + 1).keys()].find(fits);
  }

  // A drop kept for the pending lookup, as pasteAmount keeps a paste: the
  // whole amount when dropped into an empty field, else its place in the
  // text, read as a paste when the lookup lands (see #readKeptPaste).
  #keepDropForLookup({ raw, before }, event) {
    const start = this.#droppedAt(raw, before);
    if (start === undefined) return;
    if (before.trim() === "") {
      this.amountTarget.value = raw.trim();
      this.pastedDuringSwitch = this.amountTarget.value;
      this.#setKeptRanges([]);
    } else {
      // Pastes held before this drop move with the text it went into.
      this.#followKeptPaste();
      const held = this.#pasteAwaitingLookup() ? this.#keptRanges() : [];
      this.pastedDuringSwitch = this.amountTarget.value;
      this.#setKeptRanges([...held, [start, start + raw.length]]);
    }
    // The drop's own "input" is still on its way to updateValidity, which
    // would clear the kept text as an edit.
    this.keptDropEvent = event;
  }

  #withDecimal(text, decimal) {
    return decimal === "," ? text.replace(".", ",") : text;
  }

  #fieldPrecision() {
    if (this.amountTarget.step === "any") return null;

    if (this.hasPrecisionValue && Number.isInteger(this.precisionValue)) {
      return this.precisionValue;
    }

    return this.#withMinPrecision(precisionFromStep(this.amountTarget.step));
  }

  // A minimum precision (a saved amount's decimals) stays in force whatever
  // currency the field follows, which still adds its own decimals on top.
  // The server renders the field by the same rule
  // (ApplicationHelper#money_field_display_precision).
  #withMinPrecision(precision) {
    if (precision === null || precision === undefined) return precision;
    if (!this.hasMinPrecisionValue || !Number.isInteger(this.minPrecisionValue)) return precision;

    return Math.max(precision, this.minPrecisionValue);
  }
}
