import { Controller } from "@hotwired/stimulus"

const STORAGE_KEY = "sure.pinLock.v1"
const SESSION_KEY = "sure.pinLock.authenticated"
const MAX_ATTEMPTS = 5
const LOCKOUT_MS = 30_000
const MAX_PIN_LENGTH = 8

export default class extends Controller {
  static targets = [
    "overlay",
    "title",
    "message",
    "input",
    "inputLabel",
    "submitLabel",
    "error",
    "cancel",
    "settingsButton",
    "settingsStatus",
    "numpad",
    "digit",
    "backspace",
  ]

  connect() {
    this.mode = "unlock"
    this.locked = false
    this.attempts = 0

    try {
      this.config = JSON.parse(localStorage.getItem(STORAGE_KEY) || "null")
    } catch (_error) {
      this.config = null
    }

    this.mobile = window.matchMedia("(pointer: coarse)").matches
    this._onMobileChange = () => this.updateNumpadVisibility()
    this.mobileQuery = window.matchMedia("(pointer: coarse)")
    this.mobileQuery.addEventListener("change", this._onMobileChange)

    this.refreshSettings()
    if (this.enabled && !this.authenticatedForSession()) this.lock()
    this.updateNumpadVisibility()
  }

  disconnect() {
    if (this.mobileQuery) this.mobileQuery.removeEventListener("change", this._onMobileChange)
  }

  get enabled() {
    return Boolean(this.config?.salt && this.config?.hash)
  }

  manage() {
    if (this.locked) return
    this.resetForm()
    this.overlayTarget.classList.remove("hidden")
    this.overlayTarget.classList.add("flex")
    if (!this.mobile) this.inputTarget.focus()

    if (this.enabled) {
      this.mode = "manage"
      this.titleTarget.textContent = this.text("pin_lock")
      this.messageTarget.textContent = this.text("pin_disable_message")
      this.inputLabelTarget.textContent = this.text("pin_label")
      this.submitLabelTarget.textContent = this.text("disable_pin")
      this.cancelTarget.classList.remove("hidden")
    } else {
      this.mode = "setup"
      this.titleTarget.textContent = this.text("pin_setup_title")
      this.messageTarget.textContent = this.text("pin_setup_message")
      this.inputLabelTarget.textContent = this.text("pin_label")
      this.submitLabelTarget.textContent = this.text("enable_pin")
    }
  }

  async submit(event) {
    event.preventDefault()
    if (this.lockedOut()) return

    const pin = this.inputTarget.value
    if (!/^\d{4,8}$/.test(pin)) {
      this.showError(this.text("pin_invalid"))
      return
    }

    if (this.mode === "setup") {
      try {
        this.config = await this.createConfig(pin)
        localStorage.setItem(STORAGE_KEY, JSON.stringify(this.config))
        if (!this.authenticateSession()) return
        this.refreshSettings()
        this.hide()
      } catch (_error) {
        this.showError(this.text("storage_error"))
      }
    } else if (this.mode === "manage") {
      await this.disable(pin)
    } else {
      await this.unlock(pin)
    }
  }

  async unlock(pin) {
    try {
      const hash = await this.hashPin(pin, this.config.salt)
      if (hash === this.config.hash) {
        this.attempts = 0
        if (!this.authenticateSession()) return
        this.hide()
      } else {
        this.recordAttempt()
        this.showError(this.text("pin_incorrect"))
      }
    } catch (_error) {
      this.showError(this.text("storage_error"))
    }
  }

  async disable(pin) {
    try {
      const hash = await this.hashPin(pin, this.config.salt)
      if (hash !== this.config.hash) {
        this.recordAttempt()
        this.showError(this.text("pin_incorrect"))
        return
      }

      localStorage.removeItem(STORAGE_KEY)
      sessionStorage.removeItem(SESSION_KEY)
      this.config = null
      this.refreshSettings()
      this.hide()
    } catch (_error) {
      this.showError(this.text("storage_error"))
    }
  }

  clearError() {
    this.errorTarget.classList.add("hidden")
  }

  cancel() {
    this.hide()
  }

  lock() {
    if (!this.enabled) return
    this.mode = "unlock"
    this.locked = true
    this.resetForm()
    this.titleTarget.textContent = this.text("pin_lock")
    this.messageTarget.textContent = this.text("pin_prompt")
    this.inputLabelTarget.textContent = this.text("pin_label")
    this.submitLabelTarget.textContent = this.text("unlock")
    this.cancelTarget.classList.add("hidden")
    this.overlayTarget.classList.remove("hidden")
    this.overlayTarget.classList.add("flex")
    document.body.style.overflow = "hidden"
    if (!this.mobile) requestAnimationFrame(() => this.inputTarget.focus())
  }

  hide() {
    this.locked = false
    this.overlayTarget.classList.add("hidden")
    this.overlayTarget.classList.remove("flex")
    document.body.style.overflow = ""
  }

  resetForm() {
    this.inputTarget.value = ""
    this.errorTarget.classList.add("hidden")
    this.cancelTarget.classList.add("hidden")
  }

  appendDigit(event) {
    if (this.lockedOut()) return
    const digit = event.currentTarget.dataset.pinLockDigit
    if (!digit) return
    const input = this.inputTarget
    if (input.value.length >= MAX_PIN_LENGTH) return
    input.value = input.value + digit
    this.clearError()
    this.maybeAutoUnlock(input.value)
  }

  onInput() {
    this.clearError()
    this.maybeAutoUnlock(this.inputTarget.value)
  }

  maybeAutoUnlock(pin) {
    if (this.mode !== "unlock") return
    if (pin.length !== 4 && pin.length !== 6) return
    this.autoUnlock(pin)
  }

  async autoUnlock(pin) {
    try {
      const hash = await this.hashPin(pin, this.config.salt)
      if (hash === this.config.hash) {
        this.attempts = 0
        if (!this.authenticateSession()) return
        this.hide()
      }
      // A wrong PIN at 4 or 6 digits is intentionally silent: the code may
      // simply be longer. Validation errors only surface on explicit submit.
    } catch (_error) {
      // silently ignore
    }
  }

  deleteDigit() {
    if (this.lockedOut()) return
    this.inputTarget.value = this.inputTarget.value.slice(0, -1)
    this.clearError()
  }

  updateNumpadVisibility() {
    if (!this.hasNumpadTarget) return
    if (this.mobile) this.numpadTarget.classList.remove("hidden")
    else this.numpadTarget.classList.add("hidden")
  }

  async createConfig(pin) {
    const salt = crypto.getRandomValues(new Uint8Array(16))
    const saltHex = Array.from(salt, (byte) => byte.toString(16).padStart(2, "0")).join("")
    const iterations = 210_000
    return { salt: saltHex, hash: await this.hashPin(pin, saltHex, iterations), iterations }
  }

  async hashPin(pin, saltHex, iterations = this.config?.iterations || 210_000) {
    const salt = Uint8Array.from(saltHex.match(/.{2}/g), (byte) => Number.parseInt(byte, 16))
    const key = await crypto.subtle.importKey("raw", new TextEncoder().encode(pin), "PBKDF2", false, ["deriveBits"])
    const bits = await crypto.subtle.deriveBits({ name: "PBKDF2", hash: "SHA-256", salt, iterations }, key, 256)
    return Array.from(new Uint8Array(bits), (byte) => byte.toString(16).padStart(2, "0")).join("")
  }

  authenticatedForSession() {
    try {
      return sessionStorage.getItem(SESSION_KEY) === "true"
    } catch (_error) {
      return false
    }
  }

  authenticateSession() {
    try {
      sessionStorage.setItem(SESSION_KEY, "true")
      return true
    } catch (_error) {
      this.showError(this.text("storage_error"))
      return false
    }
  }

  refreshSettings() {
    if (!this.hasSettingsButtonTarget) return

    this.settingsButtonTarget.textContent = this.enabled ? this.text("disable_pin") : this.text("enable_pin")
    this.settingsStatusTarget.textContent = this.enabled ? this.text("pin_status_enabled") : this.text("pin_status_disabled")
  }

  recordAttempt() {
    this.attempts = (this.attempts || 0) + 1
    if (this.attempts >= MAX_ATTEMPTS) this.lockoutUntil = Date.now() + LOCKOUT_MS
  }

  lockedOut() {
    if (!this.lockoutUntil || Date.now() >= this.lockoutUntil) return false
    this.showError(this.text("pin_try_later"))
    return true
  }

  showError(message) {
    this.errorTarget.textContent = message
    this.errorTarget.classList.remove("hidden")
    this.inputTarget.select()
  }

  text(key) {
    return this.element.dataset[`pinLock${key.replace(/(^|_)(.)/g, (_match, _prefix, char) => char.toUpperCase())}Value`]
  }
}
