import assert from 'node:assert/strict'
import test from 'node:test'
import MailEditor, {privatePost} from '../../assets/js/hooks/mail_editor.js'
import {MailFields} from '../../assets/js/hooks/mail_editor_fields.js'
import {hydrate, pack, RevisionWriter, splitText, validateModel, validDestination} from '../../assets/js/hooks/mail_editor_model.js'

const identity = {handle:'editor-one', epoch:'tab-one'}
const manifest = {...identity, revision:4, sequence:0, snapshot:'from-gmail', observed_message_id:'current-message'}
const text = value => ({type:'text',text:value})
const model = () => ({from:'sender@example.test', to:['to@example.test'], cc:['last@example.test'], bcc:['new-bcc@example.test'],
  source:'Message 2 · alice@example.test',subject:'Synthetic', body:[{type:'p',gap:0,children:[text('Intro')]},{type:'protected',handle:'opaque-block'},
    {type:'ul',gap:1,children:[{type:'li',children:[{type:'italic',children:[text('Review')]}]}]}],
  files:[{handle:'part-a',name:'same.txt',size:1,removed:false},{handle:'part-b',name:'same.txt',size:2,removed:true}]})
const invalid = {code:'invalid_snapshot'}
function transmission(input) {
  const {pages,bytes} = pack(input)
  return {info:{pages:pages.length, bytes, cursor:'p0', presentation:'presentation'},
    page:async (cursor,presentation) => { const i = Number(cursor.slice(1)); return {page:i,items:pages[i],presentation,cursor:i+1<pages.length ? `p${i+1}` : null} }}
}
function deferred() { let resolve; const promise = new Promise(r => {resolve = r}); return {promise,resolve} }
function writerHarness(intercept = async (_c,_p,r) => r) {
  const calls = []; let revision = manifest.revision
  const writer = new RevisionWriter(async (c,p) => {
    calls.push([c,p]); let result
    switch (c) {
      case 'begin_edit': result = {...identity,sequence:p.sequence,status:'staging',snapshot:`snap-${p.sequence}`}; break
      case 'edit_page': result = {snapshot:p.snapshot,page:p.page,status:'staged'}; break
      case 'seal_edit': result = {...identity,sequence:p.sequence,snapshot:p.snapshot,status:'acknowledged',revision:++revision}; break
      case 'retry_save': result = {...p,status:'acknowledged'}; break
      case 'prepare_send': result = {intent:'one-use',click_id:p.click_id,revision:p.revision,status:'issued'}; break
      case 'accept_send': result = {attempt_id:'receipt'}; break
      default: assert.fail(`Unexpected request: ${c}`)
    }
    return intercept(c,p,result)
  },identity,manifest)
  writer.model = model()
  return {writer,calls}
}

test('paged typed hydration preserves exact recipient order, gap boundaries, identically named parts and Unicode',async () => {
  const m = model(), long = 'a'.repeat(65535) + '🧪'.repeat(320_000)
  const leaves = splitText(long)
  assert.equal(leaves.map(l => l.text).join(''),long)
  assert.ok(leaves.every(l => Buffer.byteLength(l.text) <= 65536 && !l.text.includes('\ufffd')))
  m.body[0].children = leaves
  const {info,page} = transmission(m)
  assert.ok(info.pages >= 2)
  assert.deepEqual(JSON.parse(JSON.stringify(await hydrate(info,page))),m)
  await assert.rejects(hydrate({...info,bytes:info.bytes+1},page),invalid)
  await assert.rejects(hydrate(info,async (...args) => ({...await page(...args), presentation:'old'})),invalid)
  await assert.rejects(hydrate(info,async (...args) => ({...await page(...args), cursor:'p0'})),invalid)
  await assert.rejects(hydrate(info,async (...args) => ({...await page(...args), page:1})),invalid)
  assert.throws(() => splitText('\ud800'),invalid)
})

test('same-subject messages retain distinct source descriptors and a changed draft subject cannot replace its source',async () => {
  const earlier = model(), later = {...earlier,source:'Message 3 · alice@example.test'}
  for (const m of [earlier,later,{...earlier,subject:'Edited in Gmail'}]) {
    const {info,page} = transmission(m), decoded = await hydrate(info,page)
    assert.equal(decoded.source,m.source); assert.equal(decoded.subject,m.subject)
    const nodes = new Map()
    const el = () => ({children:[],dataset:{},append(...children){this.children.push(...children)},replaceChildren(...children){this.children=children}})
    const host = {ownerDocument:{createElement:el},querySelector:key=>{if (!nodes.has(key)) nodes.set(key,el()); return nodes.get(key)}}
    new MailFields(host,{...decoded,to:[],cc:[],bcc:[],body:[],files:[]},'Reply',()=>{},()=>{},()=>{})
    assert.deepEqual(nodes.get('[data-editor-context]').children.map(n=>n.textContent),['From',decoded.from,'Selected message',m.source,'Subject',m.subject])
  }
  assert.notEqual(earlier.source,later.source)
  for (const source of ['', '😀'.repeat(81)]) assert.throws(() => validateModel({...earlier,source}),invalid)
})

test('JSON escaping consumes transport bytes, not the typed model budget',async () => {
  const draft = model(), leaf = text('"'.repeat(65536))
  draft.body[0].children = Array(321).fill(leaf)
  const {info,page} = transmission(draft)
  assert.ok(info.bytes > 40 * 1024 * 1024)
  const restored = await hydrate(info,page)
  assert.equal(restored.body[0].children.length,321)
  assert.ok(restored.body[0].children.every(l => l.text === leaf.text))
  draft.body[0].children = Array(640).fill(leaf) // keys and envelope also count
  assert.throws(() => pack(draft),{code:'too_large'})
})

test('typed parser rejects executable attributes, malformed lists, nested links, duplicate handles and gap forgery',() => {
  for (const change of [m => m.body[0].style = 'url(...)',m => m.body[0].children = [{type:'img'}],m => m.body[2].gap = 0,
    m => m.body[2].children = [text('not an item')],m => m.body.push(m.body[1]),m => m.files[1].handle = 'part-a',
    m => m.body[0].children = [{type:'link',href:'https://test.invalid',children:[{type:'link',href:'https://test.invalid',children:[]}]}]]) {
    const m = model(); change(m); assert.throws(() => validateModel(m),invalid)
  }
  for (const url of ['javascript:void(0)','//example.test','https://me:secret@example.test','https://a.test/\\b','http://x.test/\n']) assert.equal(validDestination(url),false)
  assert.equal(validDestination('https://example.test/path?q=abc'),true)
})

test('ordinary ack cannot satisfy changed visible freeze; exact final Cc, file and formatted body precede the only intent',async () => {
  const atSeal = deferred(), release = deferred()
  const {writer,calls} = writerHarness(async (c,p,r) => { if (c === 'seal_edit' && p.sequence === 1) { atSeal.resolve(); await release.promise } return r })
  const older = model(); older.to.push('new@example.test')
  const save = writer.commit(older,1); await atSeal.promise
  const frozen = structuredClone(older); frozen.cc = []; frozen.files[0].removed = true
  frozen.body[0].children = [{type:'bold',children:[text('Reviewed')]}]
  // Deliberately same local event counter: snapshot equality, not an input event, is authoritative.
  const send = writer.send(frozen,1,'one-click')
  assert.equal(await writer.send(older,1,'duplicate'),null)
  assert.equal(calls.some(([c]) => c === 'prepare_send'),false)
  release.resolve(); await save; assert.deepEqual(await send,{attempt_id:'receipt'})
  const edits = calls.filter(([c]) => c === 'begin_edit')
  assert.deepEqual(edits.map(([,p]) => [p.sequence,p.base_revision]),[[1,4],[2,5]])
  const rows = calls.find(([c,p]) => c === 'edit_page' && p.snapshot === 'snap-2')[1].items
  const decoded = await hydrate({cursor:'x',presentation:'f',pages:1,bytes:Buffer.byteLength(JSON.stringify(rows))},async () => ({presentation:'f',page:0,cursor:null,items:rows}))
  assert.deepEqual(JSON.parse(JSON.stringify(decoded)),frozen)
  assert.deepEqual(calls.slice(-2),[['prepare_send',{...identity,click_id:'one-click',revision:6,sequence:2,snapshot:'snap-2'}],['accept_send',{...identity,click_id:'one-click',intent:'one-use'}]])
})

for (const [stage,corrupt] of [['begin_edit',{epoch:'other'}],['edit_page',{page:1}],['seal_edit',{handle:'other'}],['prepare_send',{click_id:'other'}]]) {
  test(`mismatched ${stage} cannot reach consume`,async () => {
    const {writer,calls} = writerHarness(async(c,_,r) => c === stage ? {...r,...corrupt} : r)
    const m = model(); m.cc = []
    await assert.rejects(writer.send(m,1,'intentional'),invalid)
    assert.equal(calls.some(([c]) => c === 'accept_send'),false)
  })
}
for (const stage of ['seal_edit','prepare_send','accept_send']) {
  test(`suspended continuation at ${stage} cannot advance or replay`,async () => {
    const entered = deferred(), release = deferred()
    const {writer,calls} = writerHarness(async(c,_,r) => { if (c === stage) { entered.resolve(); await release.promise } return r })
    const m = model(); m.cc = []
    const sending = writer.send(m,1,'click'); await entered.promise; writer.invalidate(); release.resolve()
    await assert.rejects(sending,{code:'detached'}); assert.equal(calls.at(-1)[0],stage)
    assert.equal(calls.filter(([c]) => c === 'accept_send').length,stage === 'accept_send' ? 1 : 0)
  })
}

test('retiring an uncertain click observes the already-admitted receipt without replay; unavailable is not rejection',async () => {
  for (const outcome of [{status:'retired',attempt_id:'prior'}, {status:'retired',state:'not_sent'}, {status:'retired'}, null]) {
    const calls = [], messages = []
    const ctx = {...MailEditor, session:2, online:true, life:new AbortController(), transport:new AbortController(), panel:{hidden:false},
      binding:'new', handleBinding:'prior-binding', identity, writer:{click:'old-click',invalidate() {}}, dirty:true,
      fields:{locked:false,freeze(v) {this.locked = v}}, state:m => messages.push(m),
      async post(c,p) {
        calls.push([c,p]); if (c === 'retire_editor') { if (!outcome) throw Object.assign(new Error(),{code:'network'}); return outcome }
        if (c === 'status') return {kind:'send',attempt_id:'prior',state:'unknown'}
        assert.fail(c)
      }}
    await ctx.recover(2)
    assert.deepEqual(calls[0],['retire_editor',{...identity,previous_binding:'prior-binding',recover_receipt:true,click_id:'old-click'}])
    assert.deepEqual(calls.map(([c]) => c),outcome?.attempt_id ? ['retire_editor','status'] : ['retire_editor'])
    assert.match(messages.at(-1),outcome?.state === 'not_sent' ? /not admitted/ : /Send not confirmed/)
    assert.equal(ctx.fields.locked,true); assert.equal(ctx.dirty,true)
  }
})
test('a fresh binding reauthorizes a retired dirty editor before revealing the same frozen fields',async () => {
  for (const response of ['authorized','revoked','reader_expired']) {
    const entered = deferred(), release = deferred(), calls=[], states=[]
    const fields = {body:'synthetic unsaved typing',freeze(v){this.locked=v}}
    const ctx = {...MailEditor,life:new AbortController(),session:1,online:true,binding:'prior',handleBinding:'prior',
      identity,openedLink:'local-link',dirty:true,writer:{invalidate(){}},fields,panel:{hidden:false},retryVisible(){},
      checkDeadline:()=>true,el:{dataset:{binding:'fresh'}},state:s=>states.push(s),
      close(){this.fields.body='';this.dirty=false;this.panel.hidden=true},
      async post(c,p){
        assert.equal(this.binding,'fresh'); calls.push(c)
        if (c==='retire_editor') {
          assert.deepEqual(p,{...identity,previous_binding:'prior',recover_receipt:true}); throw {code:'expired'}
        }
        assert.equal(c,'links'); assert.deepEqual(p,{link_id:'local-link'}); entered.resolve(); await release.promise
        if (response!=='authorized') throw {code:response}
        return {links:[]}
      }}
    ctx.failure({code:'reader_expired'}); ctx.updated()
    await entered.promise; assert.equal(ctx.panel.hidden,true); assert.equal(ctx.fields.locked,true)
    release.resolve(); await new Promise(resolve=>setImmediate(resolve))
    assert.deepEqual(calls,['retire_editor','links']); assert.equal(ctx.panel.hidden,response!=='authorized')
    assert.equal(ctx.fields.body,response==='revoked'?'':'synthetic unsaved typing')
    if (response==='authorized') assert.match(states.at(-1),/Copy unsaved/)
  }
})

test('confirmed Send returns focus to the persistent conversation heading, never the outgoing Resume button',async () => {
  const focused=[]
  const target = name => ({isConnected:true,focus(){focused.push(name)}})
  const heading=target('conversation'), opener=target('resume')
  const ctx={...MailEditor,attempt:'admitted',opener,panel:{},close(){},location(){},state(){},
    receiptStatus:async()=>({attempt_id:'admitted',kind:'send',state:'confirmed'}),
    doc:{getElementById:id=>id==='mail-conversation-heading'?heading:null}}
  await ctx.observe(1); opener.isConnected=false
  assert.deepEqual(focused,['conversation'])
})


test('an uncommitted IME, a missing recipient and an invalid recipient stop before any send or freeze',async () => {
  const rows = k => ({querySelectorAll: () => k === 'cc' ? [{value:'incomplete',focus(){}}] : [],nextElementSibling:{focus(){}}})
  const field = {snapshot:MailFields.prototype.snapshot, model:model(), link:{hidden:true}, group:new Map(['to','cc','bcc'].map(k=>[k,rows(k)]))}
  for (const mode of ['composition','invalid','absent']) {
    field.composing = mode === 'composition'
    if (mode === 'absent') field.group.set('cc', rows('empty'))
    const errors = []; let sends = 0
    await MailEditor.sendDraft.call({writer:{live:true,send(){sends++}},session:1,online:true,fields:field,failure:e=>errors.push(e)})
    assert.equal(errors[0].code,'field'); assert.equal(sends,0)
  }
})

test('an autosave validation error is associated without stealing focus; an explicit Send may focus the field',async () => {
  const attrs = new Map(); let focused = 0
  const input = {value:'unfinished',focus:() => focused++,setAttribute:(k,v)=>attrs.set(k,v),removeAttribute:k=>attrs.delete(k)}
  const fields = {snapshot:MailFields.prototype.snapshot,model:model(),link:{hidden:true},group:new Map([['to',{querySelectorAll:()=>[input]}]])}
  const ctx = {...MailEditor,fields,writer:{live:true},session:2,online:true,life:new AbortController(),statusNode:{id:'editor-status'}}
  await ctx.save()
  assert.equal(focused,0); assert.equal(attrs.get('aria-invalid'),'true'); assert.equal(attrs.get('aria-describedby'),'editor-status')
  assert.match(ctx.statusNode.textContent,/Enter a To address/)
  await ctx.sendDraft(); assert.equal(focused,1)
  ctx.clearFieldError(); assert.equal(attrs.size,0)
})

test('reconnect observes an admitted first save and fetches the confirmed link without replacing dirty text',async () => {
  const calls = [], locations = [], status = []
  const ctx = {...MailEditor,identity,openedLink:'provisional-link',binding:'auth',handleBinding:'auth',session:1,online:true,
    dirty:true,life:new AbortController(),panel:{},fields:{freeze(){}},state:m=>status.push(m),location:x=>locations.push(x),
    post: async (command,p) => {
      calls.push(command)
      if (command === 'editor_status') {
        assert.deepEqual(p,{...identity,recover_receipt:true}); return {...identity,link_id:'provisional-link',pending_attempt_id:'save-only'}
      }
      if (command === 'status') {assert.equal(p.attempt_id,'save-only'); return {attempt_id:p.attempt_id,kind:'create',state:'confirmed'}}
      if (command === 'open_editor') {assert.deepEqual(p,{kind:'resume',link:'provisional-link'}); return {handle:'fresh',epoch:'fresh-epoch',link_id:p.link}}
      assert.fail(command)
    }}
  await ctx.recover(1)
  assert.deepEqual(calls,['editor_status','status','open_editor']); assert.deepEqual(locations,['provisional-link'])
  assert.equal(ctx.dirty,true); assert.equal(ctx.observer.handle,'fresh'); assert.match(status.at(-1),/earlier save was confirmed/i)
})

test('lost consume response checks the scoped click first; a negative read is not a retirement fence',async () => {
  for (const mode of ['accepted','absent','expired','revoked']) {
    const calls=[], messages=[]; let scrubbed=false
    const ctx={...MailEditor,identity,dirty:true,openedLink:'original',session:1,online:true,binding:'same',handleBinding:'same',
      life:new AbortController(),writer:{click:'original-click',invalidate(){}},panel:{},fields:{freeze(){}},retryVisible(){},
      close:()=>{scrubbed=true},state:m=>messages.push(m),async post(c,p) {
        calls.push(c)
        if (c === 'status') {assert.deepEqual(p,{...identity,attempt_id:'admitted'}); return {attempt_id:'admitted',kind:'send',state:'unknown'}}
        assert.deepEqual(p,{...identity,click_id:'original-click',recover_receipt:true})
        if (c === 'retire_editor') return {status:'retired',state:'not_sent'}
        assert.equal(c,'editor_status')
        if (['expired','revoked'].includes(mode)) throw Object.assign(new Error(),{code:mode === 'expired' ? 'reader_expired' : 'revoked'})
        return {...identity,link_id:'original',...(mode === 'accepted' ? {attempt_id:'admitted',kind:'send'} : {state:'not_sent'})}
      }}
    await ctx.recover(1)
    assert.deepEqual(calls,mode === 'accepted' ? ['editor_status','status'] : mode === 'absent' ? ['editor_status','retire_editor'] : ['editor_status'])
    assert.equal(scrubbed,mode === 'revoked')
    if (!scrubbed) assert.match(messages.at(-1),mode === 'absent' ? /not admitted/ : /Send not confirmed — check Sent/)
  }
})

test('reconnect with an admitted Send checks the original attachment without retiring it, even at reader expiry',async () => {
  const calls = [], messages = []
  const ctx = {...MailEditor,identity,session:1,online:true,life:new AbortController(),binding:'same',handleBinding:'same',
    attempt:'accepted',dirty:true,panel:{hidden:false},fields:{freeze(v){this.locked=v}},state:m=>messages.push(m),retryVisible(){},
    async post(c,p) { calls.push(c); assert.deepEqual(p,{...identity,attempt_id:'accepted'}); throw Object.assign(new Error(),{code:'reader_expired'}) }}
  await ctx.recover(1)
  assert.deepEqual(calls,['status']); assert.equal(ctx.identity,identity); assert.equal(ctx.dirty,true); assert.equal(ctx.fields.locked,true)
  assert.match(messages.at(-1),/Send not confirmed — check Sent.*copy unsaved/)
})

test('read-only polling resumes after a dropped result; expired reader retains copyable text, real revocation scrubs',async () => {
  const statuses = []; let continuation, closed = false
  const ctx = {...MailEditor,identity,session:4,attempt:'admitted',dirty:true,panel:{hidden:false},fields:{freeze(v){this.locked=v}},
    state:m=>statuses.push(m),close:()=>{closed=true},later:fn=>{continuation=fn},retryVisible(){},
    post:async(c,p)=>{assert.equal(c,'status'); assert.deepEqual(p,{...identity,attempt_id:'admitted'}); return {attempt_id:'admitted',kind:'send',state:'unknown'}}}
  ctx.failure({code:'network'}); assert.match(statuses.at(-1),/check Sent/)
  await continuation(); assert.match(statuses.at(-1),/Send not confirmed/); assert.equal(closed,false)
  ctx.failure({code:'reader_expired'}); assert.match(statuses.at(-1),/Send not confirmed — check Sent.*copy unsaved/i); assert.equal(ctx.fields.locked,true); assert.equal(ctx.dirty,true)
  ctx.failure({code:'revoked'}); assert.equal(closed,true)
})

test('definitive save refusal keeps changes editable and retries only from an explicit action, never replaying Send',async () => {
  for (const sendStopped of [false,true]) for (const edit of [false,true]) {
    const {writer,calls} = writerHarness(), visible = model(), send = {}, retry = {}, status = []
    const refused = {...manifest,link_id:'original',status:'save_refused'}
    const posts = []
    const ctx = {...MailEditor,identity,writer,session:3,version:0,life:new AbortController(),online:true,dirty:true,openedLink:'original',
      el:{querySelector:()=>send},fields:{snapshot:()=>visible,freeze(value){this.locked=value}},panel:{},
      state:m=>status.push(m),retryVisible:v=>{retry.visible=v},later(){},
      async post(command,p) {
        posts.push(command)
        if (command === 'editor_status') {assert.deepEqual(p,identity); return refused}
        assert.equal(command,'status'); assert.deepEqual(p,{...identity,attempt_id:'closed-send'})
        return {kind:'send',attempt_id:'closed-send',state:'stopped',reason:'prerequisite_failed'}
      }}
    if (sendStopped) {ctx.attempt='closed-send'; writer.frozen=true; writer.click='old-click'}
    await ctx.observe(3)
    assert.deepEqual(posts,sendStopped ? ['status','editor_status'] : ['editor_status'])
    assert.equal(ctx.fields.locked,false); assert.equal(send.disabled,true); assert.equal(retry.visible,true)
    assert.equal(writer.live,true); assert.ok(!writer.click && !ctx.attempt)
    if (edit) {visible.bcc=[]; ctx.changed(); assert.equal(ctx.saveTimer,null)}
    await ctx.save(); await ctx.sendDraft(); assert.deepEqual(calls,[])
    await ctx.save(true)
    assert.equal(send.disabled,false); assert.equal(ctx.dirty,true)
    assert.deepEqual(calls.map(([command])=>command),edit ? ['begin_edit','edit_page','seal_edit'] : ['retry_save'])
    if (!edit) assert.deepEqual(calls[0][1],{...identity,revision:4,sequence:0,snapshot:'from-gmail'})
    assert.match(status.at(-1),/pending Gmail/)
  }
})

test('polling between dependent and root releases waits on the same editor; only definite refusal unlocks a save retry',async () => {
  for (const stoppedSend of [false,true]) for (const root of ['save_refused','save_unknown']) {
    const {writer,calls}=writerHarness(), visible=model(), send={}, requests=[], messages=[]
    let outcome='awaiting_save_outcome', next, retry
    const ctx={...MailEditor,identity,writer,openedLink:'original',session:3,version:0,online:true,dirty:true,life:new AbortController(),
      panel:{},el:{querySelector:()=>send},fields:{snapshot:()=>visible,freeze(v){this.locked=v;send.disabled=v}},
      state:m=>messages.push(m),retryVisible:v=>{retry=v},later(fn,id){assert.equal(id,3);next=fn},
      async post(command,p,id){
        assert.equal(id,3); requests.push(command)
        if (command==='status') {
          assert.deepEqual(p,{...identity,attempt_id:'stopped-send'})
          return {kind:'send',attempt_id:'stopped-send',state:'stopped',reason:'prerequisite_failed'}
        }
        assert.equal(command,'editor_status'); assert.deepEqual(p,identity)
        return {...manifest,link_id:'original',status:outcome}
      }}
    if (stoppedSend) {ctx.attempt='stopped-send';writer.click='spent-click';writer.frozen=true}
    await ctx.observe(3)
    for (let i=0;i<2;i++) {
      assert.equal(ctx.fields.locked,true);assert.equal(send.disabled,true);assert.equal(retry,false)
      assert.equal(ctx.writer,writer);assert.equal(writer.live,true);assert.equal(ctx.fields.snapshot(),visible)
      await ctx.save(true);await ctx.sendDraft();assert.deepEqual(calls,[])
      if (i===0) ctx.failure({code:'network'})
      else outcome=root
      const poll=next;next=null;await poll()
    }
    assert.deepEqual(requests,Array(3).fill(stoppedSend?['status','editor_status']:['editor_status']).flat())
    assert.equal(next,null);assert.equal(ctx.dirty,true);assert.equal(ctx.fields.snapshot(),visible)
    assert.equal(retry,root==='save_refused');assert.equal(send.disabled,true)
    if (root==='save_unknown') {
      assert.match(messages.at(-1),/Check Drafts/);await ctx.save(true);await ctx.sendDraft();assert.deepEqual(calls,[])
    } else {
      assert.equal(ctx.fields.locked,false);await ctx.save();await ctx.sendDraft();assert.deepEqual(calls,[])
      await ctx.save(true);assert.deepEqual(calls.map(([c])=>c),['retry_save'])
    }
  }
})

test('unknown first create never enables a retry or sends automatically',async () => {
  const {writer,calls} = writerHarness(), status = [], fields={freeze(v){this.locked=v}}
  const ctx = {...MailEditor,writer,identity,fields,dirty:true,openedLink:'original',session:2,online:true,
    async post(){return {...manifest,link_id:'original',status:'save_unknown'}},
    state:m=>status.push(m),retryVisible:shown=>assert.equal(shown,false)}
  await ctx.observe(2); await ctx.save(true); await ctx.sendDraft()
  assert.equal(ctx.dirty,true); assert.equal(fields.locked,true); assert.equal(writer.live,false)
  assert.match(status.at(-1),/Save not confirmed/); assert.deepEqual(calls,[])
})

test('finite pre-intent validation rejection leaves the draft editable without admitting or replaying Send',async () => {
  const {writer,calls} = writerHarness(async(c,_p,r) => {
    if (c === 'seal_edit') throw Object.assign(new Error(),{code:'invalid_address'})
    return r
  })
  const edited=model(); edited.cc=['invalid@@example.test']
  await assert.rejects(writer.send(edited,1,'unused-click'),{code:'invalid_address'})
  assert.equal(writer.live,true); assert.equal(writer.frozen,false); assert.equal(writer.click,null)
  assert.equal(writer.revision,manifest.revision); assert.equal(writer.sequence,manifest.sequence)
  assert.deepEqual(calls.map(([c])=>c),['begin_edit','edit_page','seal_edit'])
})

test('offline wake after owner expiry clears the private DOM without prompting; downloads do not retire it',() => {
  const handlers = new Map(), nodes = new Map(), sentinel = 'synthetic private text'
  const node = key => {
    if (!nodes.has(key)) nodes.set(key,{textContent:sentinel,replaceChildren(){this.textContent=''},addEventListener(){}})
    return nodes.get(key)
  }
  const listen = group => (name,fn) => handlers.set(`${group}:${name}`,fn)
  const win = {addEventListener:listen('win'),confirm(){assert.fail('Unexpected discard prompt')}}
  const doc = {defaultView:win,addEventListener:listen('doc')}
  const ctx = {...MailEditor,el:{ownerDocument:doc,closest:()=>null,querySelector:node,
    dataset:{binding:'private-binding',sessionExpiresAtMs:String(Date.now()+60000)}}}
  ctx.mounted(); ctx.panel.hidden=false; ctx.online=false; ctx.dirty=true
  try {
    handlers.get('doc:click')({target:{closest:()=>({hasAttribute:k=>k==='download'})}})
    assert.equal(ctx.dirty,true); assert.equal(node('[data-editor-body]').textContent,sentinel)
    ctx.deadline=Date.now()-1; handlers.get('win:pageshow')()
    assert.equal(ctx.expired,true); assert.equal(ctx.dirty,false); assert.equal(ctx.binding,null); assert.equal(ctx.panel.hidden,true)
    for (const key of ['body','envelope','files','context']) assert.equal(node(`[data-editor-${key}]`).textContent,'')
  } finally {ctx.destroyed()}
})

test('new and reformatted paragraph/list edit surfaces disable browser spelling services',() => {
  const fields = {el:tag=>({tag,dataset:{},setAttribute(){}})}
  for (const tag of ['p','li']) assert.equal(MailFields.prototype.line.call(fields,tag,[]).spellcheck,false)
})

test('only the bounded same-origin POST carries private model; failure text never echoes the response',async t => {
  const oldDoc = globalThis.document, oldFetch = globalThis.fetch
  t.after(() => { if (oldDoc === undefined) delete globalThis.document; else globalThis.document = oldDoc; globalThis.fetch = oldFetch })
  globalThis.document = {querySelector:()=>({content:'csrf-example'})}
  let calls = 0
  globalThis.fetch = async (url,options) => {
    calls++; assert.equal(url,'/mail/editor'); assert.equal(options.method,'POST'); assert.equal(options.mode,'same-origin')
    assert.equal(options.cache,'no-store'); assert.equal(options.redirect,'error'); assert.equal(options.headers['x-csrf-token'],'csrf-example')
    assert.equal(JSON.parse(options.body).params.note,'synthetic-private-only')
    const content = calls === 1 ? '{"ok":true}' : calls === 2 ? '{"error":"Private failure: synthetic-private-only"}' : 'x'.repeat(1_048_577)
    return new Response(content,{status:calls === 2 ? 409 : 200,headers:{'content-type':'application/json'}})
  }
  assert.deepEqual(await privatePost('links',{note:'synthetic-private-only'}),{ok:true})
  await assert.rejects(privatePost('links',{note:'synthetic-private-only'}),{code:'unavailable'})
  await assert.rejects(privatePost('links',{note:'synthetic-private-only'}),{code:'too_large'})
  await assert.rejects(privatePost('links',{note:'x'.repeat(1_048_577)}),{code:'too_large'})
  assert.equal(calls,3)
})
