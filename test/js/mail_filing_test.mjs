import test from "node:test"
import assert from "node:assert/strict"
import MailFiling from "../../assets/js/hooks/mail_filing.js"

function node() {
  return {
    dataset: {}, children: [], listeners: {}, textContent: "", value: "", hidden: true,
    addEventListener(key, fn) { this.listeners[key] = fn },
    removeEventListener(key) { delete this.listeners[key] },
    replaceChildren(...children) { this.children = children; this.textContent = "" },
    append(child) { this.children.push(child) },
    contains(element) { return element === this || this.children.some(child => child.contains(element)) },
    focus() { this.focused = true },
    closest() { return this },
  }
}

function mount(t, answer) {
  const reader = node(), doc = node(), view = node(), el = node()
  const nodes = new Map(), calls = [], events = []
  Object.assign(doc, {createElement: node, createDocumentFragment: node, defaultView: view})
  Object.assign(view, {confirm: () => false})
  const labelsButton = node()
  Object.assign(reader, {contains: () => true, querySelector: selector => selector === '[data-filing="labels"]' ? labelsButton : null})
  Object.assign(el, {ownerDocument: doc, closest: () => reader, querySelector(selector) {
    if (!nodes.has(selector)) nodes.set(selector, node())
    return nodes.get(selector)
  }})
  const hook = {...MailFiling, el, pushEvent(...args) { events.push(args) }, async post(cmd, params) {
    calls.push([cmd, params]); return answer(cmd, params)
  }}
  hook.mounted(); t.after(() => hook.destroyed())
  hook.picker.append(hook.options)
  const click = attrs => hook.onClick({target: Object.assign(node(), {dataset: attrs})})
  return {hook, calls, events, view, click, labelsButton}
}
const tick = () => new Promise(resolve => setImmediate(resolve))

test("admission alone never confirms the older selected message’s desired star", async t => {
  let finish
  const f = mount(t, cmd => cmd === "star" ? {attempt_id:"a", state:"claimed"} : new Promise(resolve => { finish = resolve }))
  f.click({filing:"star", source:"older", desired:"false"}); await tick()
  assert.deepEqual(f.calls, [["star", {message_id:"older", desired:false}], ["status", {attempt_id:"a"}]])
  assert.deepEqual(f.events, []); assert.doesNotMatch(f.hook.status.textContent, /confirmed/)
  f.click({filing:"star", source:"later", desired:"true"}); assert.equal(f.calls.length, 2)
  finish({attempt_id:"a", state:"confirmed"}); await tick()
  assert.match(f.hook.status.textContent, /confirmed by Gmail/)
  assert.deepEqual(f.events, [["mail:refocus", {}]])
})

test("label matching is local, preserves case and picks by ID rather than display name", async t => {
  const labels = [{id:"opaque-A", name:"Travel"}, {id:"opaque-B", name:"TRAVEL"}]
  // Both synthetic labels have the same folded spelling but different provider IDs.
  const f = mount(t, cmd => cmd === "status" ? {attempt_id:"L", state:"confirmed", labels} : {attempt_id:"L"})
  f.click({filing:"labels"}); await tick(); assert.equal(f.hook.picker.hidden, false)
  f.hook.search.value = "trAvEL"; f.hook.filter()
  const [a,b] = f.hook.options.children[0].children
  assert.equal(a.children[0].textContent, "Apply Travel"); assert.equal(b.children[0].textContent, "Apply TRAVEL")
  assert.equal(f.hook.create.disabled, true); assert.equal(f.calls.length, 2)
  f.hook.el.ownerDocument.activeElement = b.children[1]
  f.hook.onClick({target:b.children[1]}); await tick()
  assert.equal(f.labelsButton.focused, true)
  assert.deepEqual(f.calls[2], ["apply_label", {label_id:"opaque-B", label_source:"L", desired:false}])
  assert.deepEqual(f.events, [["mail:refocus", {}]])
  assert.equal(f.hook.search.value, ""); assert.deepEqual(f.hook.labels, [])
})

test("create and apply recovery never repeats a creation or claims a failed application", async t => {
  for (const info of [{state:"rejected", label_id:"existing"}, {state:"stopped", reason:"prerequisite_failed"}]) {
    const f = mount(t, cmd => cmd === "status" ? {attempt_id:"A", ...info} : {attempt_id:"A"})
    await f.hook.start("create_apply", {name:"Private test label"})
    assert.equal(f.calls.length, 2); assert.deepEqual(f.events, [])
    if (info.label_id) {
      assert.match(f.hook.status.textContent, /Label created\. Application .* not confirmed/)
      assert.deepEqual(f.hook.recovery.children[0].dataset, {filing:"apply_label",labelId:"existing",labelSource:"A",desired:"true"})
    } else {
      assert.match(f.hook.status.textContent, /creation not confirmed/)
      assert.equal(f.hook.recovery.children[0].dataset.filing, "labels")
    }
  }
})

test("Trash requires deliberate confirmation, and a disconnect discards late private results", async t => {
  let finish
  const f = mount(t, () => new Promise(resolve => { finish = resolve }))
  f.click({filing:"trash"}); assert.deepEqual(f.calls, [])
  f.view.confirm = () => true; f.click({filing:"trash"}); await tick()
  f.hook.search.value = "private sentinel"; f.hook.disconnected()
  finish({attempt_id:"late", state:"confirmed"}); await tick()
  assert.deepEqual(f.calls, [["trash", {}]]); assert.deepEqual(f.events, [])
  assert.equal(f.hook.search.value, ""); assert.equal(f.hook.status.textContent, "")
})
