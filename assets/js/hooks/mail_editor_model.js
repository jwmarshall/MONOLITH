// The private wire format is a paged token stream, never MIME or browser HTML.
const utf8 = new TextEncoder()
const LEAF = 65_536, PAGE = 768 * 1024, TYPED = 40 * 1024 * 1024, INDEX = 16 * 1024 * 1024
// JSON quoting can use six bytes for one scalar byte. Never confuse the
// transport allowance with the amount of typed content a revision may hold.
const WIRE = 6 * TYPED + INDEX
const bad = () => { throw Object.assign(new Error("Invalid draft"), {code: "invalid_snapshot"}) }
const isMap = x => x !== null && typeof x === "object" && !Array.isArray(x)
const scalar = v => v === null || typeof v === "boolean" || Number.isSafeInteger(v) ||
  (typeof v === "string" && utf8.encode(v).length <= LEAF)
const exact = (v, keys) => Object.keys(v).length === keys.length && keys.every(k => Object.hasOwn(v, k))

export function splitText(text) {
  const result = []
  let start = 0, bytes = 0
  for (let i = 0; i < text.length;) {
    const cp = text.codePointAt(i)
    if (cp >= 0xd800 && cp <= 0xdfff) bad()
    const size = cp < 128 ? 1 : cp < 2048 ? 2 : cp < 65536 ? 3 : 4
    if (bytes + size > LEAF) {
      result.push({type: "text", text: text.slice(start, i)})
      start = i; bytes = 0
    }
    bytes += size; i += cp > 65535 ? 2 : 1
  }
  if (start < text.length) result.push({type: "text", text: text.slice(start)})
  return result
}

export function validDestination(raw) {
  if (typeof raw !== "string" || !/^https?:\/\//i.test(raw) || /[\s\u0000-\u001f\u007f\\]/.test(raw)) return false
  try { const u = new URL(raw); return Boolean(u.hostname && !u.username && !u.password) } catch { return false }
}

export function validateModel(m) {
  const keys = ["from", "to", "cc", "bcc", "source", "subject", "body", "files"]
  if (!isMap(m) || Object.keys(m).length !== keys.length || !keys.every(k => Object.hasOwn(m,k))) bad()
  for (const k of ["from", "subject"]) if (typeof m[k] !== "string" || !scalar(m[k])) bad()
  if (typeof m.source !== "string" || !m.source || m.source.length > 320 || utf8.encode(m.source).length > 320) bad()
  for (const k of ["to", "cc", "bcc"]) {
    if (!Array.isArray(m[k]) || m[k].length > 256 || !m[k].every(v => typeof v === "string" && scalar(v))) bad()
  }
  if (!Array.isArray(m.files) || m.files.length > 512 || !Array.isArray(m.body)) bad()
  const fileIds = new Set()
  for (const f of m.files) {
    if (!isMap(f) || !f.handle || fileIds.has(f.handle) || typeof f.handle !== "string" || typeof f.name !== "string" ||
        !scalar(f.handle) || !scalar(f.name) || typeof f.removed !== "boolean" || !Number.isSafeInteger(f.size) || f.size < 0 ||
        !exact(f, f.blocked === true ? ["handle","name","size","removed","blocked"] : ["handle","name","size","removed"])) bad()
    fileIds.add(f.handle)
  }
  let nodes = 0, gap = 0
  const anchors = new Set()
  const visit = (n, allowed, depth, insideLink = false) => {
    if (!isMap(n) || !allowed.includes(n.type) || ++nodes > 32768 || depth > 32) bad()
    const keys = n.type === "text" ? ["type","text"] : n.type === "br" ? ["type"] : n.type === "protected" ? ["type","handle"] :
      n.type === "link" ? ["type","children","href"] : depth === 1 ? ["type","children","gap"] : ["type","children"]
    if (!exact(n, keys)) bad()
    if (n.type === "text") { if (typeof n.text !== "string" || !scalar(n.text)) bad(); return }
    if (n.type === "br") return
    if (n.type === "protected") {
      if (!n.handle || typeof n.handle !== "string" || !scalar(n.handle) || anchors.has(n.handle)) bad()
      anchors.add(n.handle); return
    }
    if (!Array.isArray(n.children) || (n.type === "link" && (insideLink || !validDestination(n.href)))) bad()
    const children = ["ol", "ul"].includes(n.type) ? ["li"] : ["text", "br", "bold", "italic", "link"]
    for (const child of n.children) visit(child, children, depth + 1, insideLink || n.type === "link")
  }
  for (const block of m.body) {
    visit(block, ["p", "ol", "ul", "protected"], 1)
    if (block.type === "protected") gap++
    else if (block.gap !== gap) bad()
  }
  return m
}

function* tokens(value) {
  if (Array.isArray(value)) {
    yield ["array"]
    for (const item of value) yield* tokens(item)
  } else if (isMap(value)) {
    yield ["object"]
    for (const [k,v] of Object.entries(value)) { yield ["key", k]; yield* tokens(v) }
  } else { if (!scalar(value)) bad(); yield ["value", value]; return }
  yield ["end"]
}

function charge(usage, [op,arg]) {
  if (op === "key" || (op === "value" && typeof arg === "string")) {
    if (typeof arg !== "string") return false
    const n = utf8.encode(arg).byteLength
    if (op === "key" ? n < 1 || n > 64 : n > LEAF) return false
    usage.typed += n; usage.index += op === "value" && n >= 4096 ? 256 : 96
  } else usage.index += op === "value" ? 32 : 64
  return usage.typed <= TYPED && usage.index <= INDEX
}

export function pack(model) {
  const pages = [], usage = {typed:0,index:0}; let bytes = 0, items = [], length = 2
  const flush = () => { pages.push(items); bytes += length; items = []; length = 2 }
  for (const item of tokens(model)) {
    const size = utf8.encode(JSON.stringify(item)).length
    if (items.length >= 4096 || length + size + 1 > PAGE) flush()
    length += size + (items.length ? 1 : 0); items.push(item)
    if (!charge(usage,item) || bytes + length > WIRE) throw Object.assign(new Error("Draft is too large"), {code: "too_large"})
  }
  if (items.length) flush()
  return {pages, bytes}
}

export async function hydrate(manifest, pageRequest) {
  const {presentation, pages} = manifest
  if (typeof presentation !== "string" || !presentation || !Number.isInteger(pages) || pages < 1 || pages > 1024 ||
      !Number.isSafeInteger(manifest.bytes) || manifest.bytes > WIRE || manifest.bytes < 1) bad()
  const stack = [], cursors = new Set(), usage = {typed:0,index:0}; let root, cursor = manifest.cursor, bytes = 0
  const add = value => {
    const parent = stack.at(-1)
    if (!parent) { if (root !== undefined) bad(); root = value }
    else if (Array.isArray(parent.v)) parent.v.push(value)
    else { if (parent.k == null) bad(); parent.v[parent.k] = value; parent.k = null }
  }
  for (let i = 0; i < pages; i++) {
    if (typeof cursor !== "string" || !cursor || cursors.has(cursor)) bad()
    cursors.add(cursor)
    const p = await pageRequest(cursor, presentation)
    if (p.presentation !== presentation || p.page !== i || !Array.isArray(p.items) || p.items.length > 4096 || !p.items.length) bad()
    const pageBytes = utf8.encode(JSON.stringify(p.items)).length
    bytes += pageBytes
    if (pageBytes > PAGE || bytes > manifest.bytes) bad()
    for (const item of p.items) {
      if (!Array.isArray(item) || !charge(usage,item)) bad()
      const [op, arg] = item, row = stack.at(-1)
      if ((op === "key" || op === "value" ? 2 : 1) !== item.length) bad()
      if (op === "object" || op === "array") {
        if (stack.length >= 72) bad()
        const v = op === "array" ? [] : Object.create(null)
        add(v); stack.push({v, k: null})
      } else if (op === "key") {
        if (!row || Array.isArray(row.v) || row.k != null || typeof arg !== "string" || arg.length > 64 || Object.hasOwn(row.v,arg)) bad()
        row.k = arg
      } else if (op === "value" && scalar(arg)) add(arg)
      else if (op === "end" && row && row.k == null) stack.pop()
      else bad()
    }
    cursor = p.cursor
  }
  if (cursor != null || stack.length || !root || bytes !== manifest.bytes) bad()
  return validateModel(root)
}

// One continuation per mounted attachment. An ordinary ack only advances our own
// sequence and base; it never marks a Gmail save or authorizes delivery.
function sameModel(a,b) {
  if (a === b) return true
  if (!a || !b || typeof a !== "object" || typeof b !== "object" || Array.isArray(a) !== Array.isArray(b)) return false
  const keys = Object.keys(a)
  return keys.length === Object.keys(b).length && keys.every(k => Object.hasOwn(b,k) && sameModel(a[k],b[k]))
}

export class RevisionWriter {
  constructor(request, identity, manifest) {
    this.request = request; this.identity = identity; this.live = true; this.frozen = false
    this.sequence = manifest.sequence; this.revision = manifest.revision
    this.snapshot = manifest.snapshot; this.gmail = manifest.observed_message_id
    this.acceptedVersion = 0; this.pending = null; this.click = null
  }
  check() { if (!this.live) throw Object.assign(new Error("Detached"), {code:"detached"}) }
  async call(command, params) {
    this.check()
    const result = await this.request(command, {...this.identity, ...params})
    this.check(); return result
  }
  async commit(model, version) {
    this.check()
    if (this.pending) await this.pending
    this.check()
    if (version === this.acceptedVersion && sameModel(model,this.model)) return
    if (version < this.acceptedVersion) bad()
    const submission = this.submit(model, version)
    this.pending = submission
    try { await submission } finally { if (this.pending === submission) this.pending = null }
  }
  async submit(model, version) {
    const {pages, bytes} = pack(model), sequence = this.sequence + 1
    const started = await this.call("begin_edit", {sequence, base_revision: this.revision, observed_message_id: this.gmail, pages: pages.length, bytes})
    const {snapshot} = started
    if (started.status !== "staging" || started.handle !== this.identity.handle || started.epoch !== this.identity.epoch ||
        started.sequence !== sequence || !snapshot || typeof snapshot !== "string") bad()
    for (let page = 0; page < pages.length; page++) {
      const staged = await this.call("edit_page", {snapshot, page, items: pages[page]})
      if (staged.status !== "staged" || staged.page !== page || staged.snapshot !== snapshot) bad()
    }
    const ack = await this.call("seal_edit", {snapshot, sequence})
    if (ack.status !== "acknowledged" || ack.handle !== this.identity.handle || ack.epoch !== this.identity.epoch ||
        ack.sequence !== sequence || ack.snapshot !== snapshot || !Number.isSafeInteger(ack.revision) ||
        (ack.revision !== this.revision && ack.revision !== this.revision + 1)) bad()
    this.revision = ack.revision; this.sequence = sequence; this.snapshot = snapshot; this.acceptedVersion = version
    this.model = model
  }
  async retrySave(model,version) {
    this.check()
    if (this.frozen || this.pending || version < this.acceptedVersion) bad()
    // A changed correction is a new edit. Only retry a previously sealed revision
    // when every currently visible field still equals that snapshot.
    if (!sameModel(model,this.model)) return this.commit(model,version)
    const {revision,sequence,snapshot} = this
    const ack = await this.call("retry_save",{revision,sequence,snapshot})
    if (ack.status !== "acknowledged" || ack.handle !== this.identity.handle || ack.epoch !== this.identity.epoch ||
        ack.revision !== revision || ack.sequence !== sequence || ack.snapshot !== snapshot) bad()
    this.acceptedVersion = version
  }
  async send(model, version, click) {
    this.check(); if (this.frozen) return null
    this.frozen = true; this.click = click
    try {
      await this.commit(model, version)
    } catch (e) {
      // Finite pre-gesture rejection: no prepare/consume request was made.
      // Keep the reviewed text editable; a later Send still requires a fresh click.
      if (this.live && ["invalid_recipients","invalid_address","part_dependency","remove_required","invalid_part","too_large"].includes(e.code)) {
        this.frozen = false; this.click = null
      }
      throw e
    }
    this.check()
    const ack = {click_id:click, revision:this.revision, sequence:this.sequence, snapshot:this.snapshot}
    const {intent, click_id, revision, status} = await this.call("prepare_send", ack)
    if (status !== "issued" || revision !== this.revision || click_id !== click || typeof intent !== "string" || !intent) bad()
    return this.call("accept_send", {click_id:click,intent})
  }
  invalidate() { this.live = false }
}
