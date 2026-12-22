import {splitText, validDestination, validateModel} from "./mail_editor_model.js"

function fieldError(message, field) {
  // Validation also runs during background saves. Only an explicit action may focus.
  return Object.assign(new Error(message), {code:"field", field})
}
const ownerElement = n => n?.nodeType === 1 ? n : n?.parentElement
const inlineTags = {bold:"strong", italic:"em", link:"span", br:"br"}
const recipientFields = ["to", "cc", "bcc"]
const caption = name => ({to:"To",cc:"Cc",bcc:"Bcc"})[name]

// Native inputs edit the envelope. Each paragraph/list item is a separate editing
// boundary: selection, paste, keyboard formatting and deletion cannot swallow an anchor.
export class MailFields {
  constructor(host, model, title, change, listen, notice) {
    this.host = host; this.doc = host.ownerDocument; this.model = model
    this.change = change; this.notice = notice; this.locked = false
    this.fields = host.querySelector("[data-editor-fields]")
    this.body = host.querySelector("[data-editor-body]"); this.envelope = host.querySelector("[data-editor-envelope]")
    this.files = host.querySelector("[data-editor-files]"); this.link = host.querySelector("[data-editor-link]")
    this.anchors = new WeakMap(); this.fileHandles = new Map(); this.group = new Map()
    const ctx = host.querySelector("[data-editor-context]")
    ctx.replaceChildren()
    for (const [name, value] of [["From",model.from],["Selected message",model.source],["Subject",model.subject]]) {
      ctx.append(this.el("dt",name),this.el("dd",value))
    }
    host.querySelector("[data-editor-heading]").textContent = title
    this.envelope.replaceChildren()
    for (const k of recipientFields) {
      const set = this.el("fieldset"), legend = this.el("legend",caption(k)), rows = this.el("div"), add = this.button(`Add ${caption(k)} recipient`)
      add.dataset.addRecipient = k
      this.group.set(k,rows); set.append(legend, rows, add); this.envelope.append(set)
      for (const address of model[k]) this.recipient(k, address)
    }
    this.body.replaceChildren()
    for (const b of model.body) this.body.append(this.block(b))
    this.files.replaceChildren(this.el("legend","Retained files")); this.files.hidden = !model.files.length
    for (const [index,f] of model.files.entries()) {
      const label = this.el("label"), box = this.el("input"); box.type = "checkbox"; box.checked = !f.removed
      this.fileHandles.set(f.handle,box)
      const note = f.blocked ? " · Cannot be safely included. Remove this file or reopen the source to retry." : ""
      label.append(box,this.doc.createTextNode(`Include file ${index + 1}: ${f.name} · ${Intl.NumberFormat().format(f.size)} bytes${note}`)); this.files.append(label)
    }
    this.fields.hidden = false
    listen(this.fields, "input", e => {
      if (this.locked || e.target.closest("[data-editor-link]")) return
      this.change()
    })
    listen(this.fields, "click", e => { try { this.click(e) } catch (err) { this.notice(err) } })
    listen(this.body,"compositionstart",() => { this.composing = true })
    listen(this.body,"compositionend",() => { this.composing = false })
    listen(this.envelope,"compositionstart",() => { this.composing = true })
    listen(this.envelope,"compositionend",() => { this.composing = false })
    listen(this.body,"beforeinput",e => {
      if (this.locked) { e.preventDefault(); return }
      if (["insertParagraph","insertLineBreak"].includes(e.inputType)) {
        e.preventDefault(); this.modify(() => this.newline(e.inputType === "insertParagraph"))
      } else if (!/^(insertText|insertCompositionText|insertReplacementText|delete\w+|historyUndo|historyRedo)$/.test(e.inputType)) {
        // Never ask the browser to parse rich paste, arbitrary styles or dropped resources.
        e.preventDefault()
      }
    })
    listen(this.body,"paste",e => {
      e.preventDefault(); if (!this.locked) this.modify(() => this.insertText(e.clipboardData.getData("text/plain")))
    })
    listen(this.body,"drop",e => e.preventDefault())
    listen(this.body,"dragstart",e => e.preventDefault())
    listen(this.doc,"selectionchange",() => { const range = this.selection(); if (range) this.saved = range.cloneRange() })
    listen(this.body,"focusin",e => { if (e.target.hasAttribute("data-edit-line")) this.lastLine = e.target })
  }
  modify(fn) { try { fn() } catch (err) { this.notice(err) } }
  el(tag, text) { const el = this.doc.createElement(tag); if (text !== undefined) el.textContent = text; return el }
  button(name) { const b = this.el("button",name); b.type = "button"; b.className = "workspace-action"; return b }
  recipient(k, address) {
    const row = this.el("div"), input = this.el("input"), remove = this.button("Remove")
    row.className = "mail-editor-recipient"; input.type = "text"; input.inputMode = "email"
    input.autocomplete = "off"; input.setAttribute("autocapitalize","none"); input.spellcheck = false
    input.value = address; remove.dataset.removeRecipient = k; row.append(input,remove); this.group.get(k).append(row); this.labelRows(k)
    return input
  }
  labelRows(k) {
    Array.from(this.group.get(k).children).forEach((row,i) => {
      const name = `${caption(k)} recipient ${i + 1}`
      row.firstChild.setAttribute("aria-label",name); row.lastChild.setAttribute("aria-label",`Remove ${name}`)
    })
  }
  inline(n) {
    if (n.type === "text") return this.doc.createTextNode(n.text)
    const node = this.el(inlineTags[n.type])
    if (n.type === "link") { node.dataset.linkText = n.href; node.title = n.href }
    for (const child of n.children || []) node.append(this.inline(child))
    return node
  }
  line(tag, nodes) {
    const line = this.el(tag); line.contentEditable = "true"; line.spellcheck = false; line.dataset.editLine = ""
    line.setAttribute("role","textbox"); line.setAttribute("aria-multiline","true"); line.setAttribute("aria-label",tag === "li" ? "List item" : "Message paragraph")
    for (const n of nodes) line.append(this.inline(n))
    return line
  }
  block(b) {
    if (b.type === "protected") {
      const a = this.el("p","Read-only Gmail content · preserved in this draft")
      a.dataset.protectedBlock = ""; this.anchors.set(a,b); return a
    }
    if (b.type === "p") return this.line("p", b.children)
    const list = this.el(b.type)
    for (const item of b.children) list.append(this.line("li",item.children))
    return list
  }
  selection() {
    const s = this.doc.getSelection(); if (!s?.rangeCount) return null
    const range = s.getRangeAt(0), line = this.lineOf(range.startContainer)
    if (!line || !line.contains(range.endContainer)) return null
    return range
  }
  lineOf(n) { const line = ownerElement(n)?.closest("[data-edit-line]"); return line && this.body.contains(line) ? line : null }
  range() {
    const r = this.selection() || this.saved
    if (r && this.lineOf(r.startContainer)?.contains(r.endContainer)) return r.cloneRange()
    throw fieldError("Choose text or a paragraph in the message first.",this.body.querySelector("[data-edit-line]"))
  }
  select(r) { const s = this.doc.getSelection(); s.removeAllRanges(); s.addRange(r); this.saved = r.cloneRange() }
  caret(line) { line.focus(); const r = this.doc.createRange(); r.selectNodeContents(line); r.collapse(true); this.select(r) }
  click(event) {
    if (this.locked) return
    const b = event.target.closest("button"); if (!b || !this.fields.contains(b)) return
    if (b.dataset.addRecipient) { this.recipient(b.dataset.addRecipient, "").focus(); return }
    if (b.dataset.removeRecipient) {
      const k = b.dataset.removeRecipient, row = b.parentElement
      const next = row.nextElementSibling?.firstChild || row.previousElementSibling?.firstChild || this.group.get(k).nextElementSibling
      row.remove(); this.labelRows(k); next.focus(); this.change(); return
    }
    if (b.hasAttribute("data-link-cancel")) { this.closeLink(); this.lastLine?.focus(); return }
    if (b.hasAttribute("data-link-apply")) {
      const field = this.link.querySelector("input"), href = field.value
      if (!validDestination(href)) throw fieldError("Enter an absolute http or https address.",field)
      this.formatInline("link",this.linkSelection,href); this.closeLink(); return
    }
    if (!b.dataset.format) return
    const kind = b.dataset.format
    if (kind === "add") {
      const line = this.line("p",[]), current = this.lastLine?.closest("p,ul,ol")
      if (current && this.body.contains(current)) current.after(line); else this.body.append(line)
      this.caret(line); this.change(); return
    }
    const range = this.range()
    if (["p","ul","ol"].includes(kind)) { this.formatList(kind,range); return }
    if (range.collapsed) throw fieldError("Select the text you want to format.",this.lineOf(range.startContainer))
    if (kind === "link") {
      this.linkSelection = range; this.link.hidden = false; this.link.querySelector("input").focus(); return
    }
    this.formatInline(kind,range)
  }
  closeLink() { this.link.hidden = true; this.link.querySelector("input").value = ""; this.linkSelection = null }
  formatInline(kind,r,href) {
    if (!r || !this.lineOf(r.startContainer)?.contains(r.endContainer) || r.collapsed) throw fieldError("Select the text you want to format.")
    if (kind === "link" && (ownerElement(r.startContainer).closest("[data-link-text]") || r.cloneContents().querySelector("[data-link-text]"))) throw fieldError("Choose text that doesn't already contain a link.")
    const wrap = this.el(inlineTags[kind]), line = this.lineOf(r.startContainer)
    if (kind === "link") { wrap.dataset.linkText = href; wrap.title = href }
    wrap.append(r.extractContents()); r.insertNode(wrap); line.focus(); r.selectNodeContents(wrap); this.select(r); this.change()
  }
  formatList(kind,r) {
    const line = this.lineOf(r.startContainer), list = line.tagName === "LI" ? line.parentElement : null
    if (kind === "p" && !list) return
    if (list && kind === list.localName) return
    const source = list ? Array.from(list.children) : [line]
    const output = kind === "p" ? this.doc.createDocumentFragment() : this.el(kind)
    let focus
    for (const old of source) {
      const next = this.line(kind === "p" ? "p" : "li",[])
      while (old.firstChild) next.append(old.firstChild)
      output.append(next); if (old === line) focus = next
    }
    ;(list || line).replaceWith(output); this.caret(focus); this.change()
  }
  newline(paragraph) {
    const r = this.range(), line = this.lineOf(r.startContainer); r.deleteContents()
    if (!paragraph) { const br = this.el("br"); r.insertNode(br); r.setStartAfter(br); r.collapse(true); this.select(r) }
    else { const next = this.line(line.localName,[]); r.setEnd(line,line.childNodes.length); next.append(r.extractContents()); line.after(next); this.caret(next) }
    this.change()
  }
  insertText(text) {
    if (!text) return
    const r = this.range(), fragment = this.doc.createDocumentFragment()
    text.replace(/\r\n?/g,"\n").split("\n").forEach((s,i) => { if (i) fragment.append(this.el("br")); if (s) fragment.append(this.doc.createTextNode(s)) })
    const last = fragment.lastChild; r.deleteContents(); r.insertNode(fragment); r.setStartAfter(last); r.collapse(true); this.select(r); this.change()
  }
  readLine(parent, depth = 0) {
    if (depth > 32) throw fieldError("This paragraph is too deeply formatted.",parent)
    const out = []
    for (const n of parent.childNodes) {
      if (n.nodeType === 3) { for (const leaf of splitText(n.data)) out.push(leaf); continue }
      if (n.nodeType !== 1) throw fieldError("Unsupported message content. Remove it before saving.",parent)
      const type = ({STRONG:"bold", B:"bold", EM:"italic", I:"italic", BR:"br", SPAN:"link"})[n.tagName]
      if (type === "br") out.push({type})
      else if (type && (type !== "link" || validDestination(n.dataset.linkText))) {
        const node = {type,children:this.readLine(n,depth + 1)}; if (type === "link") node.href = n.dataset.linkText; out.push(node)
      } else throw fieldError("Unsupported formatting. Paste plain text instead.",parent)
    }
    return out
  }
  snapshot(forSend) {
    if (this.composing) throw fieldError("Finish entering the current text first.")
    if (!this.link.hidden) throw fieldError("Apply or cancel the link first.",this.link.querySelector("input"))
    const model = {...this.model, body:[]}
    for (const k of recipientFields) {
      model[k] = []
      for (const input of this.group.get(k).querySelectorAll("input")) {
        const v = input.value
        // The server parses addresses. Never trim/rewrite a visible recipient to make a failing edit sendable.
        if (!v || /[\r\n]/.test(v) || !v.includes("@")) throw fieldError(`Enter a ${caption(k)} address or remove its row.`,input)
        model[k].push(v)
      }
    }
    if (forSend && !recipientFields.some(k => model[k].length)) throw fieldError("Add at least one recipient before sending.", this.group.get("to").nextElementSibling)
    let gap = 0
    for (const block of this.body.children) {
      const anchor = this.anchors.get(block)
      if (anchor) { model.body.push(anchor); gap++ }
      else if (block.tagName === "P") model.body.push({type:"p", gap, children:this.readLine(block)})
      else if (["UL","OL"].includes(block.tagName)) model.body.push({type:block.localName, gap, children:Array.from(block.children, li => ({type:"li", children:this.readLine(li)}))})
      else throw fieldError("Unknown message block. Reopen the draft.")
    }
    model.files = this.model.files.map(f => ({...f,removed:!this.fileHandles.get(f.handle).checked}))
    const blocked = model.files.find(f => f.blocked && !f.removed)
    if (blocked) throw fieldError("A file cannot be included. Remove the marked file or reopen the source to retry.",this.fileHandles.get(blocked.handle))
    return validateModel(model)
  }
  freeze(value) {
    this.locked = value
    for (const input of this.fields.querySelectorAll("button,input")) {
      if (input.matches("input:not([type=checkbox])")) input.readOnly = value
      else input.disabled = value
    }
    for (const line of this.body.querySelectorAll("[data-edit-line]")) { line.contentEditable = String(!value); line.setAttribute("aria-readonly",String(value)) }
  }
}
