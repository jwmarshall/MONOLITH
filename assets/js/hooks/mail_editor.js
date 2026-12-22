import {hydrate, RevisionWriter} from "./mail_editor_model.js"
import {MailFields} from "./mail_editor_fields.js"

const MB = 1_048_576
const error = code => Object.assign(new Error("Private mailbox request failed"), {code})
const safeReason = code => typeof code === "string" && /^[a-z_]{1,48}$/.test(code) ? code : "unavailable"
function sizeDetails(value) {
  const {actual_size,limit} = value || {}
  return Number.isSafeInteger(actual_size) && Number.isSafeInteger(limit) && actual_size > limit && limit > 0 ?
    {actual_size,limit} : {}
}
export async function privatePost(command, params, signal) {
  const token = document.querySelector('meta[name="csrf-token"]')?.content
  if (!token) throw error("forbidden")
  const body = JSON.stringify({command, params})
  if (new TextEncoder().encode(body).length > MB) throw error("too_large")
  let response
  try {
    response = await fetch("/mail/editor", {method:"POST", credentials:"same-origin", mode:"same-origin", redirect:"error", cache:"no-store", referrerPolicy:"no-referrer", signal,
      headers:{"content-type":"application/json", "x-csrf-token":token}, body})
  } catch { throw error("network") }
  if (!response.body || Number(response.headers.get("content-length")) > MB || !response.headers.get("content-type")?.startsWith("application/json")) throw error("unavailable")
  const reader = response.body.getReader(), decode = new TextDecoder("utf-8",{fatal:true})
  let size = 0, text = "", value
  try {
    for (;;) {
      const chunk = await reader.read()
      if (chunk.done) break
      size += chunk.value.byteLength
      if (size > MB) { await reader.cancel(); throw error("too_large") }
      text += decode.decode(chunk.value,{stream:true})
    }
    value = JSON.parse(text + decode.decode())
  } catch (e) { throw error(e.code === "too_large" ? "too_large" : "network") }
  finally { reader.releaseLock() }
  if (!response.ok || value?.error || !value || typeof value !== "object") {
    const code = safeReason(value?.error)
    throw Object.assign(error(code),code === "too_large" ? sizeDetails(value) : {})
  }
  return value
}

const messages = {
  conflict:"Conflict — copy your unsaved changes, then reopen.", stale:"Conflict — copy your unsaved changes, then reopen.",
  editor_busy:"Editor busy — changes not saved; try again.", busy:"Editor busy — changes not saved; try again.",
  gone:"This draft is no longer in Gmail. A missing draft does not confirm it was sent.",
  not_found:"This draft is unavailable. Check Drafts in Gmail.", edit_in_gmail:"Read-only: edit this draft in Gmail.",
  read_only:"Read-only: edit this draft in Gmail.", identity_review:"The saved sender is no longer verified. Review this draft in Gmail.",
  unavailable:"The draft is unavailable. Copy any unsaved changes, then reopen.",
  invalid_snapshot:"This version could not be verified. Copy your changes, then reopen.",
  invalid_request:"The draft could not be accepted. Review the recipients, message and files.",
  invalid_recipients:"Review the recipient addresses. Your changes have not been saved.",
  invalid_address:"Review the recipient addresses. Your changes have not been saved.",
  part_dependency:"The draft still refers to a removed inline file. Restore it before saving.",
  protected_body:"These protected Gmail alternatives cannot safely share the same body change. Edit the body in Gmail.",
  remove_required:"A retained file could not be included. Remove the affected file or reopen the original to retry.",
  invalid_part:"A retained file could not be included. Restore the file selection or remove the affected file.",
  too_large:"This draft exceeds the size limit. Shorten the message or remove a file.",
  save_unknown:"Save not confirmed. Send not attempted. Check Drafts in Gmail.",
  send_unknown:"Send not confirmed — check Sent.", expired:"Editor expired. Copy any unsaved changes, then reopen.",
  reader_expired:"Reader expired — copy unsaved changes, then reopen the conversation.",
  network:"Connection interrupted. No action was replayed. Copy any changes and check Gmail.",
  disabled:"Mail writing is disabled. Your conversation remains available to read."
}
function describe(code, data) {
  const size = code === "too_large" && sizeDetails(data)
  if (size?.actual_size) return `This draft is ${size.actual_size.toLocaleString()} bytes; the limit is ${size.limit.toLocaleString()} bytes. Shorten the message or remove a file.`
  return messages[code] || messages.unavailable
}
const privateGone = code => ["locked","revoked","invalid_binding","forbidden","unauthorized","write_disabled","disabled"].includes(code)
const terminal = state => ["confirmed","unknown","expired","stopped","rejected"].includes(state)
const titles = {reply:"Reply",reply_all:"Reply all",forward:"Forward",resume:"Gmail draft"}

export default {
  mounted() {
    this.host = this.el.closest("[data-mail-write-reader]"); this.doc = this.el.ownerDocument; this.win = this.doc.defaultView
    this.binding = this.el.dataset.binding; this.life = new AbortController(); this.session = 0; this.online = true
    this.routeLink = this.el.dataset.resumeLink || null
    this.panel = this.el.querySelector("[data-editor-panel]"); this.statusNode = this.el.querySelector("[data-editor-status]")
    const on = (target, name, fn, capture = false) => target?.addEventListener(name,fn,{capture,signal:this.life.signal})
    this.deadline = Number(this.el.dataset.sessionExpiresAtMs)
    this.monotonicDeadline = performance.now() + this.deadline - Date.now()
    const wake = () => this.checkDeadline()
    on(this.win,"pageshow",wake); on(this.win,"focus",wake); on(this.doc,"visibilitychange",wake); on(this.doc,"resume",wake)
    if (!this.armDeadline()) return
    on(this.host,"click", e => {
      const opener = e.target.closest("[data-mail-compose]")
      if (opener && !opener.disabled && this.host.contains(opener)) {
        const {mailCompose:kind,source,link} = opener.dataset
        if (Object.hasOwn(titles,kind) && this.mayLeave()) void this.open(kind,source,link,opener)
      }
    })
    on(this.el.querySelector("[data-editor-close]"),"click",() => {
      if (!this.mayLeave()) return
      const opener = this.opener
      this.close(true); this.location(null); this.focusConversation(opener)
    })
    on(this.el.querySelector("[data-editor-send]"),"click",e => {
      // Keyboard activation of this native button is a click too. Inputs and timers never call this path.
      if (e.isTrusted) void this.sendDraft()
    })
    on(this.el.querySelector("[data-editor-retry]"),"click",e => {
      if (!e.isTrusted || !this.writer?.live || !this.online || this.saving) return
      this.retryVisible(false); void this.save(true)
    })
    on(this.win,"beforeunload",e => { if (this.dirty) { e.preventDefault(); e.returnValue = "" } })
    on(this.doc,"submit",e => { if (e.target.id === "owner-lock-form") this.close(false) },true)
    // Modern history traversal can be cancelled before LiveView mutates its route.
    // For older browsers ordinary document and LiveView link navigation still prompt.
    on(this.win.navigation,"navigate",e => {
      if (e.navigationType === "traverse" && e.cancelable && this.dirty && !this.mayLeave()) e.preventDefault()
    })
    on(this.doc,"click",e => {
      const link = e.target.closest?.("a[href]")
      if (!this.dirty || !link || link.hasAttribute("download") || link.target === "_blank" || e.metaKey || e.ctrlKey || e.shiftKey || e.altKey) return
      if (!this.mayLeave()) { e.preventDefault(); e.stopImmediatePropagation() }
      else this.close(true)
    },true)
    on(this.win,"phx:page-loading-start",e => {
      if (e.detail?.to && new URL(e.detail.to, this.win.location.href).pathname === "/unlock") this.close(false)
    },true)
    on(this.win,"pagehide",() => this.close(false))
    if (this.binding && this.el.dataset.resumeLink) void this.open("resume",null,this.el.dataset.resumeLink,null)
  },
  checkDeadline() {
    if (this.expired) return false
    if (Number.isSafeInteger(this.deadline) && Date.now() < this.deadline && performance.now() < this.monotonicDeadline) return true
    this.expired = true; clearTimeout(this.expiryTimer); this.binding = null; this.handleBinding = null
    this.close(false); return false
  },
  armDeadline() {
    if (!this.checkDeadline()) return false
    const left = Math.min(this.deadline - Date.now(),this.monotonicDeadline - performance.now(),2_147_483_647)
    this.expiryTimer = setTimeout(() => this.armDeadline(),Math.max(1,Math.ceil(left))); return true
  },
  location(link) { this.pushEvent("mail:draft_location",{link_id:link}) },
  mayLeave() { return !this.dirty || this.win.confirm("Leave this draft? Changes not confirmed by Gmail may be lost.") },
  active(id) { return !this.expired && this.session === id && this.online && !this.life.signal.aborted },
  async post(command, params, id) {
    if (!this.checkDeadline()) throw error("detached")
    if (!this.binding || !this.active(id)) throw error("detached")
    const value = await privatePost(command,{binding:this.binding,...params},this.transport.signal)
    if (!this.checkDeadline()) throw error("detached")
    if (!this.active(id)) throw error("detached")
    return value
  },
  state(text) { if (text !== this.statusNode.textContent) this.statusNode.textContent = text },
  retryVisible(show) { this.el.querySelector("[data-editor-retry]").hidden = !show },
  focusConversation(opener) {
    const target = opener?.isConnected ? opener : this.doc.getElementById("mail-conversation-heading")
    if (this.doc.getElementById("workspace-pane")?.getAttribute("aria-pressed") !== "false") target?.focus()
  },
  async open(kind, source, link, opener) {
    if (!this.online || !this.binding) return
    this.close(true); this.transport = new AbortController(); this.dom = new AbortController(); const id = this.session
    this.kind = kind; this.opener = opener; this.linkId = kind === "resume" ? link : null
    if (kind !== "resume" && this.routeLink) this.location(null)
    this.panel.hidden = false; this.el.querySelector("[data-editor-heading]").textContent = titles[kind]
    this.focusConversation(this.el.querySelector("[data-editor-heading]")); this.state("Preparing the selected message…")
    try {
      const opened = await this.post("open_editor",kind === "resume" ? {kind,link} : {kind,source},id)
      if (!opened.handle || !opened.epoch || !opened.link_id || (kind === "resume" && link !== opened.link_id)) throw error("invalid_snapshot")
      this.openedLink = opened.link_id
      this.identity = {handle:opened.handle,epoch:opened.epoch}
      this.handleBinding = this.binding
      await this.prepare(id)
    } catch (e) { if (this.active(id)) this.failure(e) }
  },
  async prepare(id) {
    const info = await this.post("editor_status",this.identity,id)
    if (["preparing","pending","queued","opening"].includes(info.status)) {
      this.later(() => this.prepare(id),id); return
    }
    if (info.handle !== this.identity.handle || info.epoch !== this.identity.epoch || info.link_id !== this.openedLink) throw error("invalid_snapshot")
    if (!["ready","read_only"].includes(info.status)) throw Object.assign(error(safeReason(info.status)),sizeDetails(info))
    const manifest = await this.post("editor_presentation",this.identity,id)
    if (manifest.handle !== this.identity.handle || manifest.epoch !== this.identity.epoch || manifest.link_id !== this.openedLink ||
        typeof manifest.incarnation !== "string" || !manifest.incarnation || !Number.isSafeInteger(manifest.revision) || manifest.revision < 0 ||
        !Number.isSafeInteger(manifest.sequence) || manifest.sequence < 0 || typeof manifest.snapshot !== "string" || !manifest.snapshot ||
        !(manifest.observed_message_id === null || (typeof manifest.observed_message_id === "string" && manifest.observed_message_id))) throw error("invalid_snapshot")
    const model = await hydrate(manifest, (cursor,presentation) => this.post("editor_presentation",{...this.identity,cursor,presentation},id))
    if (!this.active(id)) return
    const listen = (target,name,fn) => target.addEventListener(name,fn,{signal:this.dom.signal})
    this.fields = new MailFields(this.el,model,titles[this.kind],() => this.changed(),listen,e => this.failure(e,true))
    this.writer = new RevisionWriter((command,params) => this.post(command,params,id),this.identity,manifest)
    this.writer.model = model; this.version = 0; this.dirty = false; this.retryVisible(false)
    if (this.kind === "resume" && this.linkId !== this.routeLink) this.location(this.linkId)
    this.fields.freeze(Boolean(manifest.read_only || info.status === "read_only"))
    if (this.fields.locked) { this.state("Read-only. Another editor has unconfirmed changes; reopen after they settle."); return }
    this.state(manifest.observed_message_id ? "Current draft from Gmail." : "Not saved to Gmail. Start editing to save a draft.")
    this.later(() => this.observe(id),id)
  },
  later(fn,id,delay=1000) {
    clearTimeout(this.poll)
    this.poll = setTimeout(() => { if (this.active(id)) void fn().catch(e => { if (this.active(id)) this.failure(e) }) },delay)
  },
  changed() {
    if (!this.writer?.live || this.writer.frozen || this.fields.locked) return
    if (this.saveRefused) {
      this.version++; this.dirty = true; this.clearFieldError()
      this.state("Changes not saved. Choose Try saving again to save this version."); return
    }
    this.version++; this.dirty = true; this.state("Changes not yet saved to Gmail."); this.retryVisible(false)
    this.clearFieldError()
    if (!this.saveTimer && !this.saving) this.saveTimer = setTimeout(() => { this.saveTimer = null; void this.save() },150)
  },
  async save(explicit = false) {
    if (!this.writer?.live || this.writer.frozen || this.fields.locked || this.saving || (this.saveRefused && !explicit)) return
    const id = this.session, version = this.version; this.saving = true
    try {
      const model = this.fields.snapshot(false)
      if (this.saveRefused) {
        await this.writer.retrySave(model,version)
        if (!this.active(id)) return
        this.saveRefused = false; this.el.querySelector("[data-editor-send]").disabled = false
      } else await this.writer.commit(model,version)
      if (this.active(id) && !this.writer.frozen && !this.fields.locked) {
        this.state("Changes pending Gmail confirmation."); this.later(() => this.observe(id),id)
        if (this.version !== version) this.saveTimer = setTimeout(() => { this.saveTimer = null; void this.save() },0)
      }
    } catch (e) {
      if (this.active(id) && this.writer?.live && !this.writer.frozen) {
        if (!this.awaitingSave && ["network","invalid_snapshot"].includes(e.code)) await this.recover(id)
        else { this.failure(e); if (this.saveRefused && !this.fields?.locked) this.retryVisible(true) }
      }
    } finally { if (this.active(id)) this.saving = false }
  },
  async sendDraft() {
    const writer = this.writer, id = this.session
    if (!writer?.live || writer.frozen || this.saveRefused || !this.online || this.fields.locked) return
    let model
    try { model = this.fields.snapshot(true) } catch (e) { this.failure(e,true); return }
    clearTimeout(this.saveTimer); this.saveTimer = null; clearTimeout(this.poll)
    this.fields.freeze(true); this.retryVisible(false); this.state("Checking the reviewed draft…")
    try {
      const result = await writer.send(model,this.version,crypto.randomUUID())
      if (!result?.attempt_id) throw error("network")
      this.attempt = result.attempt_id; this.state("Send accepted. Waiting for Gmail confirmation.")
      await this.observe(id)
    } catch (e) {
      if (this.active(id)) {
        if (privateGone(e.code) || this.attempt) this.failure(e)
        else if (!writer.frozen) { this.fields.freeze(false); this.failure(e,true) }
        else await this.recover(id,e)
      }
    }
  },
  async observe(id) {
    if (this.attempt) {
      const r = await this.receiptStatus(this.attempt,id)
      this.panel.hidden = false
      if (r.state === "expired" && !r.attempt_id) { this.state("Send not confirmed — check Sent."); return }
      if (r.attempt_id !== this.attempt || r.kind !== "send") throw error("unavailable")
      if (terminal(r.state)) {
        if (r.state === "confirmed") {
          this.close(true); this.location(null); this.panel.hidden = false
          // A confirmed send removes its Resume button during the next reader
          // patch. The original conversation heading survives that refetch.
          this.state("Sent. The original conversation is still open."); this.focusConversation()
        } else if (r.state === "unknown" || r.state === "expired") this.state("Send not confirmed — check Sent.")
        else if (r.reason === "prerequisite_failed") {
          this.state("Save not confirmed. Send not attempted. Check Drafts in Gmail.")
          if (this.writer?.live && this.identity) {
            const info = await this.post("editor_status",this.identity,id)
            if (!this.checkSaveOutcome(info,id,true) && info.status === "ready" && info.confirmed_revision !== this.writer.revision)
              this.later(() => this.observe(id),id)
          }
        } else this.state("Send was not accepted. Check the draft in Gmail before sending again.")
        return
      }
    } else if (this.saveAttempt) {
      const r = await this.receiptStatus(this.saveAttempt,id)
      this.panel.hidden = false
      if (r.state === "expired" && !r.attempt_id) { this.state("Save not confirmed. Copy unsaved changes and check Drafts in Gmail."); return }
      if (r.attempt_id !== this.saveAttempt || !["create","update"].includes(r.kind)) throw error("unavailable")
      if (terminal(r.state)) {
        this.saveAttempt = null
        if (r.state !== "confirmed") { this.state("Save not confirmed. Copy unsaved changes and check Drafts in Gmail."); return }
        this.linkId = this.openedLink; this.location(this.linkId)
        if (!this.dirty) { await this.open("resume",null,this.linkId,this.opener); return }
        await this.observeFreshDraft(id)
        this.state("The earlier save was confirmed. Copy any later changes here before reopening the current Gmail draft.")
        return
      }
    } else {
      const r = await this.post("editor_status",this.identity,id), w = this.writer
      if (!w?.live || w.frozen) return
      if (this.checkSaveOutcome(r,id,false)) return
      if (r.status !== "ready") {
        this.fields.freeze(true); this.writer.invalidate(); this.retryVisible(false)
        this.state(describe(r.status,r)); return
      }
      if (r.observed_message_id && r.sequence === w.sequence && r.snapshot === w.snapshot && r.revision === w.revision) w.gmail = r.observed_message_id
      if (r.confirmed_revision != null && r.confirmed_revision === w.revision && r.revision === w.revision && r.sequence === w.sequence && r.snapshot === w.snapshot &&
          this.version === w.acceptedVersion && !w.pending && this.dirty) {
        this.dirty = false; this.state("Saved to Gmail.")
        if (r.link_id && r.link_id !== this.linkId) { this.linkId = r.link_id; this.location(r.link_id) }
      }
    }
    this.later(() => this.observe(id),id,this.attempt || this.saveAttempt || this.dirty ? 1000 : 5000)
  },
  checkSaveOutcome(info,id,sendStopped) {
    const w = this.writer
    if (info.handle !== w.identity.handle || info.epoch !== w.identity.epoch || info.link_id !== this.openedLink) throw error("invalid_snapshot")
    if (info.status === "awaiting_save_outcome") {
      // The dependent save stopped first. Only the root's release can
      // distinguish a definite refusal from an ambiguous provider write.
      this.awaitingSave = true; clearTimeout(this.saveTimer); this.saveTimer = null
      this.fields.freeze(true); this.retryVisible(false)
      this.state(`${sendStopped ? "Send was not attempted. " : ""}Checking whether Gmail saved the draft.`)
      this.later(() => this.observe(id),id); return true
    }
    this.awaitingSave = false
    if (info.status === "save_refused") {
      if (!this.offerSaveRetry(info,sendStopped)) this.later(() => this.observe(id),id)
      return true
    }
    if (info.status === "save_unknown") {
      this.fields.freeze(true); w.invalidate(); this.retryVisible(false); this.state(messages.save_unknown)
      return true
    }
    return false
  },
  offerSaveRetry(info, sendStopped) {
    const w = this.writer
    if (!w?.live || w.pending || info.handle !== w.identity.handle || info.epoch !== w.identity.epoch ||
        info.link_id !== this.openedLink || info.revision !== w.revision || info.sequence !== w.sequence || info.snapshot !== w.snapshot) return false
    clearTimeout(this.saveTimer); this.saveTimer = null
    if (sendStopped) { this.attempt = null; w.click = null; w.frozen = false }
    this.saveRefused = true; this.dirty = true; this.fields.freeze(false)
    this.el.querySelector("[data-editor-send]").disabled = true; this.retryVisible(true)
    this.state(`Gmail did not save this draft. ${sendStopped ? "Send was not attempted. " : ""}Review your changes and choose Try saving again.`)
    return true
  },
  receiptStatus(attempt_id,id) {
    const attachment = this.identity || this.receiptIdentity
    if (!attachment?.handle || !attachment.epoch) throw error("invalid_binding")
    return this.post("status",{...attachment,attempt_id},id)
  },
  clearFieldError() {
    if (!this.invalidField) return
    this.invalidField.removeAttribute("aria-invalid"); this.invalidField.removeAttribute("aria-describedby"); this.invalidField = null
  },
  failure(e, focus = false) {
    if (e.code === "detached") return
    if (privateGone(e.code)) { this.close(false); return }
    if (this.awaitingSave && ["network","unavailable","busy","editor_busy"].includes(e.code)) {
      const id = this.session
      this.state("The save result is not available yet. Checking the same draft; nothing will be replayed.")
      this.later(() => this.observe(id),id,5000); return
    }
    if ((e.code === "network" || e.code === "unavailable" || e.code === "busy") && (this.attempt || this.saveAttempt)) {
      this.state(this.attempt ? "Send not confirmed — check Sent. Checking the existing send receipt." : "Save not confirmed. Checking the existing save receipt.")
      const id = this.session
      this.later(() => this.observe(id),id,5000); return
    }
    if (e.code === "reader_expired") {
      clearTimeout(this.poll); clearTimeout(this.saveTimer); this.saveTimer = null
      this.panel.hidden = false; this.fields?.freeze(true); this.writer?.invalidate(); this.retryVisible(false)
      this.state(this.attempt || this.writer?.click ? "Send not confirmed — check Sent. Reader expired; copy unsaved changes before reopening the conversation." : messages.reader_expired)
      return
    }
    if (e.code === "network" && this.identity && this.writer?.live) { void this.recover(this.session,e); return }
    this.clearFieldError()
    this.state(e.code === "field" ? e.message : describe(e.code,e))
    if (e.code === "field" && e.field) {
      this.invalidField = e.field; e.field.setAttribute("aria-invalid","true"); e.field.setAttribute("aria-describedby",this.statusNode.id)
      if (focus) e.field.focus()
    }
    if (["busy","editor_busy","too_large","invalid_request","invalid_address","invalid_recipients","part_dependency","remove_required","invalid_part"].includes(e.code) && this.fields && !this.fields.locked) this.retryVisible(true)
    else if (e.code !== "field" && this.fields) { this.fields.freeze(true); this.writer?.invalidate() }
  },
  async recover(old, cause) {
    if (!this.active(old) || this.recoveryId === old) return
    const writer = this.writer, identity = this.identity, click = writer?.click
    this.suspend(); const id = this.session; this.recoveryId = id; this.transport = new AbortController()
    this.state("Checking the previous request. Nothing will be replayed.")
    try {
      // An already admitted request needs observation, not another retirement.
      // Retain the exact attachment so natural reader expiry remains distinguishable
      // from navigation, revocation or a mismatched binding while polling.
      const correlation = {recover_receipt:true,...(click ? {click_id:click} : {})}
      if (this.handleBinding === this.binding) {
        if (!this.attempt && !this.saveAttempt) {
          const r = await this.post("editor_status",{...identity,...correlation},id)
          if (r.handle !== identity.handle || r.epoch !== identity.epoch || r.link_id !== this.openedLink) throw error("invalid_snapshot")
          if (click && r.attempt_id && r.kind === "send") this.attempt = r.attempt_id
          if (!click && r.pending_attempt_id) this.saveAttempt = r.pending_attempt_id
        }
        if (this.attempt || this.saveAttempt) { await this.observe(id); return }
      }
      const previous = this.handleBinding !== this.binding ? {previous_binding:this.handleBinding} : {}
      const r = await this.post("retire_editor",{...identity,...previous,...correlation},id)
      if (r.status !== "retired") throw error("unavailable")
      this.panel.hidden = false
      this.receiptIdentity = identity; this.identity = null
      if (r.attempt_id || this.attempt) {
        this.attempt ||= r.attempt_id; await this.observe(id); return
      }
      // Only an explicit, scoped retirement result can rule out an admission.
      if (click && r.state !== "not_sent") { this.state("Send not confirmed — check Sent."); return }
      if (r.disposition === "linked" && r.message_id && !this.linkId) { this.linkId = this.openedLink; this.location(this.linkId) }
      if (r.pending_attempt_id) {
        this.saveAttempt = r.pending_attempt_id; this.state("Checking the previously accepted draft save. Nothing will be replayed.")
        await this.observe(id); return
      }
      if (!this.dirty && !click && this.linkId) { await this.open("resume",null,this.linkId,this.opener); return }
      if (this.linkId) await this.observeFreshDraft(id)
      if (this.active(id)) this.state(`${cause && messages[cause.code] ? messages[cause.code] + " " : ""}${click ? "Send was not admitted. " : ""}Copy any unsaved changes, then close and reopen the draft.`)
    } catch (e) {
      if (!this.active(id)) return
      if (e.code === "expired" && this.handleBinding !== this.binding && this.openedLink && this.dirty) {
        // A reader refetch can outlive the handle. Its expiry proves nothing
        // about admission. Reauthorize the reader before revealing frozen
        // local fields; never hydrate over unsaved typing.
        await this.revealRetired(id); return
      }
      if (privateGone(e.code) || e.code === "reader_expired" || (e.code === "network" && (this.attempt || this.saveAttempt))) this.failure(e)
      else this.state(click || this.attempt ? "Send not confirmed — check Sent." : "Save not confirmed. Copy your changes and check Drafts in Gmail.")
    }
  },
  async observeFreshDraft(id) {
    // Acquire a fresh observation but never replace dirty local DOM on reconnect.
    const fresh = await this.post("open_editor",{kind:"resume",link:this.linkId},id)
    if (!fresh.handle || !fresh.epoch || fresh.link_id !== this.linkId) throw error("invalid_snapshot")
    this.observer = {handle:fresh.handle,epoch:fresh.epoch}
  },
  async revealRetired(id) {
    // The hook key survives only the same session/account/grant/membership/
    // conversation. Still require a fresh authorized read before revealing text.
    try {
      await this.post("links",{link_id:this.openedLink},id)
      this.panel.hidden = false
      this.state(this.attempt || this.writer?.click ? "Send not confirmed — check Sent. Your changes are here to copy." :
        "The previous editor is closed. Copy unsaved changes here before reopening the current draft.")
      if (this.attempt || this.saveAttempt) this.later(() => this.observe(id),id)
    } catch (e) {
      if (!this.active(id) || (this.panel.hidden && e.code === "reader_expired")) return
      this.failure(e)
    }
  },
  suspend() {
    this.session++; this.writer?.invalidate(); this.transport?.abort(); clearTimeout(this.poll); clearTimeout(this.saveTimer)
    this.saving = false; this.saveTimer = null; this.fields?.freeze(true)
  },
  disconnected() {
    this.online = false; this.suspend()
    if (!this.panel.hidden) {
      this.state(this.attempt || this.writer?.click ? "Send not confirmed — check Sent. Connection interrupted; your changes are kept here to copy." : "Connection interrupted. Changes are kept here to copy; nothing will be replayed.")
      // An authorized status read distinguishes network loss from a revoked session.
      // Polling neither touches the handle's activity deadline nor finishes a click.
      const id = this.session
      if (this.binding && this.identity) void privatePost("editor_status",{binding:this.binding,...this.identity}).catch(e => { if (id === this.session && privateGone(e.code)) this.close(false) })
    }
  },
  reconnected() {
    if (!this.checkDeadline()) return
    this.online = true
    if (this.el.dataset.binding !== this.binding) { this.updated(); return }
    if (!this.binding) return
    if (this.identity) void this.recover(this.session)
    else if (this.attempt || this.saveAttempt) { this.transport = new AbortController(); this.later(() => this.observe(this.session),this.session,0) }
    else if (this.dirty && this.openedLink) { this.transport = new AbortController(); void this.revealRetired(this.session) }
  },
  updated() {
    if (!this.checkDeadline()) return
    const binding = this.el.dataset.binding, route = this.el.dataset.resumeLink || null
    if (this.binding !== binding) {
      this.binding = binding
      if (this.identity) {
        this.suspend(); this.panel.hidden = true
        if (binding && this.online) void this.recover(this.session)
        return
      }
      if (this.attempt || this.saveAttempt || (this.dirty && this.openedLink)) {
        this.suspend(); this.panel.hidden = true
        if (binding && this.online) {
          this.transport = new AbortController()
          if (this.attempt || this.saveAttempt) this.later(() => this.observe(this.session),this.session,0)
          else void this.revealRetired(this.session)
        }
        return
      }
      this.close(false); this.routeLink = null
    }
    if (!binding || route === this.routeLink || !this.online) return
    this.routeLink = route
    if (route === this.linkId) return
    if (!this.mayLeave()) { this.location(this.linkId); return }
    if (route) void this.open("resume",null,route,null)
    else this.close(true)
  },
  close(retire) {
    if (retire && this.binding && this.online) for (const target of [this.identity,this.observer]) {
      const previous = target === this.identity && this.handleBinding !== this.binding ? {previous_binding:this.handleBinding} : {}
      if (target) void privatePost("retire_editor",{binding:this.binding,...previous,...target,...(this.writer?.click ? {click_id:this.writer.click} : {})}).catch(() => {})
    }
    this.suspend(); this.dom?.abort(); this.writer = null; this.fields = null; this.identity = null; this.observer = null; this.attempt = null
    this.clearFieldError(); this.openedLink = null; this.saveAttempt = null; this.receiptIdentity = null
    this.saveRefused = false; this.awaitingSave = false
    this.dirty = false; this.linkId = null; this.opener = null; this.panel.hidden = true
    this.el.querySelector("[data-editor-fields]").hidden = true; this.el.querySelector("[data-editor-link]").hidden = true
    this.el.querySelector("[data-link-url]").value = ""; this.statusNode.textContent = ""
    for (const part of ["body","envelope","files","context"]) this.el.querySelector(`[data-editor-${part}]`).replaceChildren()
  },
  destroyed() { clearTimeout(this.expiryTimer); this.close(!this.expired); this.life.abort() }
}
