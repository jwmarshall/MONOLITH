import {privatePost} from "./mail_editor.js"

const pending = new Set(["queued", "preparing", "claimed", "blocked"])
const commands = new Set(["labels", "apply_label", "create_apply", "important", "spam", "trash", "star"])
const confirmed = {
  apply_label: "Label change confirmed by Gmail.", create_apply: "Label created and applied in Gmail.",
  important: "Importance change confirmed by Gmail.", spam: "Spam change confirmed by Gmail.",
  trash: "Moved to Trash in Gmail.", star: "Star change confirmed by Gmail.",
}

// Only text nodes contain label names; this subtree never participates in a
// LiveView form, history, storage, telemetry or event. The request is never replayed.
export default {
  mounted() {
    this.reader = this.el.closest("[data-mail-write-reader]")
    this.picker = this.el.querySelector("[data-label-picker]")
    this.search = this.el.querySelector("[data-label-search]")
    this.options = this.el.querySelector("[data-label-options]")
    this.create = this.el.querySelector('[data-filing="create_apply"]')
    this.status = this.el.querySelector("[data-filing-status]")
    this.recovery = this.el.querySelector("[data-filing-recovery]")
    this.labels = []
    this.epoch = 0
    this.onClick = event => {
      const button = event.target.closest?.("button[data-filing]")
      if (!button || !this.reader.contains(button) || button.disabled) return
      const command = button.dataset.filing
      if (command === "close_labels") { this.closePicker(true); return }
      if (!commands.has(command)) return
      if (this.busy) { this.status.textContent = "Another filing request is pending."; return }
      if (command === "trash" && !this.el.ownerDocument.defaultView.confirm("Move this conversation to Trash in Gmail?")) return
      const params = {}
      if (command === "create_apply") {
        if (this.create.disabled) return
        params.name = this.search.value.trim()
      }
      if (command === "star") params.message_id = button.dataset.source
      if (["important", "spam", "star", "apply_label"].includes(command)) {
        if (!["true", "false"].includes(button.dataset.desired)) return
        params.desired = button.dataset.desired === "true"
      }
      if (command === "apply_label") {
        params.label_id = button.dataset.labelId
        params.label_source = button.dataset.labelSource
      }
      this.closePicker(true)
      this.start(command, params)
    }
    this.filter = () => this.showMatches()
    this.scrubOnLock = event => { if (event.target.id === "owner-lock-form") this.clearPrivate() }
    this.onPageHide = () => this.clearPrivate()
    this.reader.addEventListener("click", this.onClick)
    this.search.addEventListener("input", this.filter)
    this.el.ownerDocument.addEventListener("submit", this.scrubOnLock, true)
    this.el.ownerDocument.defaultView.addEventListener("pagehide", this.onPageHide)
  },

  async start(command, params) {
    const epoch = ++this.epoch
    this.controller = new AbortController()
    this.busy = true
    this.attempt = null
    this.command = command
    this.recovery.replaceChildren()
    this.status.textContent = command === "labels" ? "Requesting labels…" : "Requesting change…"
    try {
      const result = await this.post(command, params)
      if (epoch !== this.epoch) return
      if (typeof result.attempt_id !== "string") throw new Error()
      this.attempt = result.attempt_id
      // Admission is not a provider result. Read status even for a fast worker.
      await this.observe(epoch, 0)
    } catch (error) {
      if (epoch !== this.epoch) return
      this.busy = false
      if (this.authorityLost(error)) { this.clearPrivate(); this.status.textContent = "Gmail actions are unavailable."; return }
      this.status.textContent = ["filing_busy", "busy"].includes(error.code) ? "Filing busy — change not accepted." :
        error.code === "network" ? "Request not confirmed. Check Gmail before making another change." :
        "Request unavailable. Refresh this reader and check Gmail."
    }
  },

  post(command, params) {
    return privatePost(command, {...params, binding: this.el.dataset.binding}, this.controller.signal)
  },

  async observe(epoch, round) {
    try {
      const result = await this.post("status", {attempt_id: this.attempt})
      if (epoch !== this.epoch) return
      if (result.state === "expired") {
        this.busy = false
        this.status.textContent = "Outcome unavailable. Check Gmail."
        return
      }
      if (result.attempt_id !== this.attempt) throw new Error()
      if (pending.has(result.state)) {
        this.status.textContent = this.command === "labels" ? "Loading labels…" : "Filing pending — waiting for Gmail."
        if (round < 90) this.timer = setTimeout(() => this.observe(epoch, round + 1), 800)
        else this.checkAgain(epoch)
        return
      }
      this.busy = false
      this.recovery.replaceChildren()
      if (result.state === "confirmed" && this.command === "labels" && Array.isArray(result.labels)) {
        this.labels = result.labels.filter(label => typeof label.id === "string" && typeof label.name === "string")
        this.picker.hidden = false
        this.status.textContent = "Labels loaded for this account."
        this.showMatches()
        this.search.focus()
      } else if (result.state === "confirmed" && confirmed[this.command]) {
        this.status.textContent = confirmed[this.command]
        this.pushEvent("mail:refocus", {})
      } else if (this.command === "create_apply" && typeof result.label_id === "string") {
        this.status.textContent = "Label created. Application to this conversation was not confirmed."
        this.addChoice(this.recovery, "Apply existing label", result.label_id, true)
      } else if (this.command === "create_apply" && (result.state === "unknown" || result.reason === "prerequisite_failed")) {
        this.status.textContent = "Label creation not confirmed. Reload labels and choose the existing label if present."
        const button = this.makeButton("Reload labels"); button.dataset.filing = "labels"; this.recovery.append(button)
      } else {
        this.status.textContent = result.state === "unknown" ? "Change not confirmed. Check Gmail." :
          "Change not completed. Check Gmail before trying again."
      }
    } catch (error) {
      if (epoch !== this.epoch) return
      if (this.authorityLost(error)) { this.clearPrivate(); this.status.textContent = "Gmail actions are unavailable."; return }
      this.checkAgain(epoch)
    }
  },

  authorityLost(error) {
    return ["forbidden", "locked", "unauthorized", "invalid_binding", "stale_authority", "revoked"].includes(error.code)
  },

  checkAgain(epoch) {
    // Only repeat the protected observation, never the accepted command.
    this.busy = false
    this.status.textContent = "Outcome not available yet. Check status or review Gmail."
    const button = this.makeButton("Check filing status")
    button.addEventListener("click", () => {
      if (epoch !== this.epoch || this.busy) return
      this.busy = true
      this.recovery.replaceChildren()
      this.observe(epoch, 0)
    }, {once: true})
    this.recovery.replaceChildren(button)
  },

  makeButton(text) {
    const button = this.el.ownerDocument.createElement("button")
    button.type = "button"
    button.className = "workspace-action"
    button.textContent = text
    return button
  },

  addChoice(parent, text, id, desired) {
    const button = this.makeButton(text)
    Object.assign(button.dataset, {filing: "apply_label", labelId: id, labelSource: this.attempt, desired: String(desired)})
    parent.append(button)
  },

  showMatches() {
    const needle = this.search.value.trim().toLocaleLowerCase()
    const matches = this.labels.filter(label => label.name.toLocaleLowerCase().includes(needle))
    const fragment = this.el.ownerDocument.createDocumentFragment()
    for (const label of matches) {
      const row = this.el.ownerDocument.createElement("div")
      row.className = "mail-actions"
      this.addChoice(row, `Apply ${label.name}`, label.id, true)
      this.addChoice(row, `Remove ${label.name}`, label.id, false)
      fragment.append(row)
    }
    this.options.replaceChildren(fragment)
    if (matches.length === 0) this.options.textContent = "No matching labels."
    this.create.disabled = !needle || matches.some(label => label.name.toLocaleLowerCase() === needle)
  },

  closePicker(restoreFocus = false) {
    const returnToLabels = restoreFocus && this.picker.contains(this.el.ownerDocument.activeElement)
    this.labels = []
    this.search.value = ""
    this.options.replaceChildren()
    this.picker.hidden = true
    if (returnToLabels) this.reader.querySelector('[data-filing="labels"]')?.focus()
  },

  clearPrivate() {
    ++this.epoch
    clearTimeout(this.timer)
    this.controller?.abort()
    this.busy = false
    this.closePicker()
    this.attempt = null
    this.command = null
    this.status.textContent = ""
    this.recovery.replaceChildren()
  },

  disconnected() { this.clearPrivate() },
  destroyed() {
    this.clearPrivate()
    this.reader.removeEventListener("click", this.onClick)
    this.search.removeEventListener("input", this.filter)
    this.el.ownerDocument.removeEventListener("submit", this.scrubOnLock, true)
    this.el.ownerDocument.defaultView.removeEventListener("pagehide", this.onPageHide)
  },
}
