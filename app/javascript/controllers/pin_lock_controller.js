import { Controller } from "@hotwired/stimulus"

const STORAGE_KEY = "sure.pinLock.v1"
const MAX_ATTEMPTS = 5
const LOCKOUT_MS = 30_000

export default class extends Controller {
  static targets = ["overlay", "title", "message", "input", "inputLabel", "submitLabel", "error", "cancel"]

  connect() {
    this.mode = "unlock"
    this.locked = false
    this.attempts = 0
    this.onVisibilityChange = this.onVisibilityChange.bind(this)

    try {
      this.config = JSON.parse(localStorage.getItem(STORAGE_KEY) || "null")
    } catch (_error) {
      this.config = null
    }

    if (this.enabled) this.lock()
    document.addEventListener("visibilitychange", this.onVisibilityChange)
  }

  disconnect() {
    document.removeEventListener("visibilitychange", this.onVisibilityChange)
  }

  get enabled() {
    return Boolean(this.config?.salt && this.config?.hash)
  }

  manage() {
    if (this.locked) return
    this.resetForm()
    this.overlayTarget.classList.remove("hidden")
    this.overlayTarget.classList.add("flex")
    this.inputTarget.focus()

    if (this.enabled) {
      this.mode = "manage"
      this.titleTarget.textContent = this.text("pin_lock")
      this.messageTarget.textContent = this.text("pin_enabled_message")
      this.inputLabelTarget.textContent = this.text("pin_label")
      this.submitLabelTarget.textContent = this.text("lock_now")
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
        this.hide()
      } catch (_error) {
        this.showError(this.text("storage_error"))
      }
    } else if (this.mode === "manage") {
      await this.unlockForManagement(pin)
    } else {
      await this.unlock(pin)
    }
  }

  async unlock(pin) {
    try {
      const hash = await this.hashPin(pin, this.config.salt)
      if (hash === this.config.hash) {
        this.attempts = 0
        this.hide()
      } else {
        this.recordAttempt()
        this.showError(this.text("pin_incorrect"))
      }
    } catch (_error) {
      this.showError(this.text("storage_error"))
    }
  }

  async unlockForManagement(pin) {
    try {
      const hash = await this.hashPin(pin, this.config.salt)
      if (hash !== this.config.hash) {
        this.recordAttempt()
        this.showError(this.text("pin_incorrect"))
        return
      }

      this.lock()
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
    requestAnimationFrame(() => this.inputTarget.focus())
  }

  onVisibilityChange() {
    if (document.visibilityState === "hidden" && this.enabled) this.lock()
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
