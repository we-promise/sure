import { Controller } from "@hotwired/stimulus"

const STORAGE_KEY = "sure.pinLock.v1"
const SESSION_KEY = "sure.pinLock.authenticated"
const ATTEMPTS_KEY = "sure.pinLock.attempts"
const LOCKOUT_KEY = "sure.pinLock.lockoutUntil"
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

    try {
      this.attempts = parseInt(sessionStorage.getItem(ATTEMPTS_KEY) || "0", 10)
    } catch (_error) {
      this.attempts = 0
    }
    this.lockGeneration = 0
    this.pendingAutoUnlockPin = null

    try {
      const storedLockout = sessionStorage.getItem(LOCKOUT_KEY)
      this.lockoutUntil = storedLockout ? parseInt(storedLockout, 10) : null
    } catch (_error) {
      this.lockoutUntil = null
    }

    try {
      this.config = JSON.parse(localStorage.getItem(STORAGE_KEY) || "null")
    } catch (_error) {
      this.config = null
    }

    this.mobile = window.matchMedia("(pointer: coarse)").matches
    this._onMobileChange = (event) => {
      this.mobile = event.matches
      this.updateNumpadVisibility()
    }
    this.mobileQuery = window.matchMedia("(pointer: coarse)")
    this.mobileQuery.addEventListener("change", this._onMobileChange)

    this.overlayTarget.addEventListener("keydown", this._onDialogKeydown, { capture: true })
    this.overlayTarget.addEventListener("cancel", this._onCancel)
    window.addEventListener("storage", this._onStorage)

    this.refreshSettings()
    if (this.enabled && !this.authenticatedForSession()) this.lock()
    this.updateNumpadVisibility()
  }

  disconnect() {
    if (this.mobileQuery) this.mobileQuery.removeEventListener("change", this._onMobileChange)
    this.overlayTarget.removeEventListener("keydown", this._onDialogKeydown, { capture: true })
    this.overlayTarget.removeEventListener("cancel", this._onCancel)
    window.removeEventListener("storage", this._onStorage)
  }

  get enabled() {
    return Boolean(this.config?.salt && this.config?.hash)
  }

  manage() {
    if (this.locked) return
    this._previousActiveElement = document.activeElement
    this.resetForm()
    this.overlayTarget.showModal()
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
      this.setupPin = null
      this.titleTarget.textContent = this.text("pin_setup_title")
      this.messageTarget.textContent = this.text("pin_setup_message")
      this.inputLabelTarget.textContent = this.text("pin_label")
      this.submitLabelTarget.textContent = this.text("enable_pin")
      this.cancelTarget.classList.remove("hidden")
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
      if (this.setupPin) {
        if (pin !== this.setupPin) {
          this.showError(this.text("pin_incorrect"))
          this.inputTarget.value = ""
          this.setupPin = null
          this.messageTarget.textContent = this.text("pin_setup_message")
          this.submitLabelTarget.textContent = this.text("enable_pin")
          return
        }
        try {
          const config = await this.createConfig(pin)
          localStorage.setItem(STORAGE_KEY, JSON.stringify(config))
          this.config = config
          if (!this.authenticateSession()) {
            localStorage.removeItem(STORAGE_KEY)
            this.config = null
            this.setupPin = null
            return
          }
          this.refreshSettings()
          this.hide()
        } catch (_error) {
          this.showError(this.text("storage_error"))
        }
        this.setupPin = null
      } else {
        this.setupPin = pin
        this.inputTarget.value = ""
        this.messageTarget.textContent = this.text("pin_setup_confirm_message")
        this.submitLabelTarget.textContent = this.text("confirm_pin")
      }
    } else if (this.mode === "manage") {
      await this.disable(pin)
    } else {
      await this.unlock(pin)
    }
  }

  async unlock(pin) {
    const generation = this.lockGeneration
    try {
      const hash = await this.hashPin(pin, this.config.salt)
      if (this.constantTimeEqual(hash, this.config.hash)) {
        if (generation !== this.lockGeneration) return
        this.attempts = 0
        this.lockoutUntil = null
        sessionStorage.removeItem(ATTEMPTS_KEY)
        sessionStorage.removeItem(LOCKOUT_KEY)
        if (!this.authenticateSession()) return
        this.hide()
      } else if (pin !== this.pendingAutoUnlockPin) {
        this.recordAttempt()
        this.showError(this.text("pin_incorrect"))
      } else {
        this.pendingAutoUnlockPin = null
        this.showError(this.text("pin_incorrect"))
      }
    } catch (_error) {
      this.showError(this.text("storage_error"))
    }
  }

  async disable(pin) {
    try {
      const hash = await this.hashPin(pin, this.config.salt)
      if (!this.constantTimeEqual(hash, this.config.hash)) {
        this.recordAttempt()
        this.showError(this.text("pin_incorrect"))
        return
      }

      localStorage.removeItem(STORAGE_KEY)
      sessionStorage.removeItem(SESSION_KEY)
      sessionStorage.removeItem(ATTEMPTS_KEY)
      sessionStorage.removeItem(LOCKOUT_KEY)
      this.config = null
      this.attempts = 0
      this.lockoutUntil = null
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
    this.lockGeneration += 1
    this.mode = "unlock"
    this.locked = true
    this.resetForm()
    this.titleTarget.textContent = this.text("pin_lock")
    this.messageTarget.textContent = this.text("pin_prompt")
    this.inputLabelTarget.textContent = this.text("pin_label")
    this.submitLabelTarget.textContent = this.text("unlock")
    this.cancelTarget.classList.add("hidden")
    this.overlayTarget.showModal()
    document.body.style.overflow = "hidden"
    if (!this.mobile) requestAnimationFrame(() => this.inputTarget.focus())
  }

  hide() {
    this.locked = false
    this.overlayTarget.close()
    document.body.style.overflow = ""
    if (this._previousActiveElement) {
      this._previousActiveElement.focus()
      this._previousActiveElement = null
    }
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
    if (this.lockedOut()) return
    const expectedLength = this.config?.pin_length
    const isComplete = expectedLength !== undefined ? pin.length === expectedLength : pin.length === 4 || pin.length === 6
    if (!isComplete) return
    this.autoUnlock(pin)
  }

  async autoUnlock(pin) {
    this.pendingAutoUnlockPin = pin
    try {
      const hash = await this.hashPin(pin, this.config.salt)
      if (this.constantTimeEqual(hash, this.config.hash)) {
        this.pendingAutoUnlockPin = null
        this.attempts = 0
        this.attempts = 0
        this.lockoutUntil = null
        sessionStorage.removeItem(ATTEMPTS_KEY)
        sessionStorage.removeItem(LOCKOUT_KEY)
        if (!this.authenticateSession()) return
        this.hide()
      } else {
        this.recordAttempt()
      }
      // A wrong PIN at the configured length is recorded so repeated guesses
      // reach the existing five-attempt lockout. Incomplete prefixes stay
      // silent; validation errors only surface on explicit submit.
    } catch (_error) {
      this.pendingAutoUnlockPin = null
    }
  }

  _onDialogKeydown = (event) => {
    if (this.locked && event.key === "Escape") {
      event.preventDefault()
      event.stopImmediatePropagation()
    }
  }

  _onCancel = (event) => {
    if (this.locked && event.cancelable) {
      event.preventDefault()
    }
  }

  _onStorage = (event) => {
    if (event.key !== STORAGE_KEY) return
    try {
      this.config = JSON.parse(localStorage.getItem(STORAGE_KEY) || "null")
    } catch (_error) {
      this.config = null
    }
    if (this.enabled && !this.authenticatedForSession()) this.lock()
    this.refreshSettings()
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
    return { salt: saltHex, hash: await this.hashPin(pin, saltHex, iterations), iterations, pin_length: pin.length }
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
    try {
      sessionStorage.setItem(ATTEMPTS_KEY, String(this.attempts))
      sessionStorage.setItem(LOCKOUT_KEY, String(this.lockoutUntil))
    } catch (_error) {
      // storage unavailable, continue in-memory only
    }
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

  constantTimeEqual(a, b) {
    if (a.length !== b.length) return false
    let result = 0
    for (let i = 0; i < a.length; i++) {
      result |= a.charCodeAt(i) ^ b.charCodeAt(i)
    }
    return result === 0
  }
}
