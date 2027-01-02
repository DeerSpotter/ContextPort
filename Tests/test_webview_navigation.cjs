// Exercise the installed scripts with small DOM doubles. The simulator tests
// use real WebKit, a loopback HTTPS origin, taps, and chunked replies.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const test = require('node:test');
const source = file => fs.readFileSync('ChatGPTWebView/Web/' + file, 'utf8');
const script = (file, name) => source(file).split(name + ' = #"""')[1].split('"""#')[0];
const AsyncFunction = (async () => {}).constructor;
const newHome = new AsyncFunction('location', 'document', 'expected', 'destination',
  script('ChatGPTWebViewMobileFallback.swift', 'let script'));
const probe = new AsyncFunction('document', 'location', 'chatID', 'verifyPaint',
  'getComputedStyle', 'requestAnimationFrame', script('ChatGPTWebViewHardRefresh.swift', 'let chatPageProbe'));

function fixture() {
  const editor = {isConnected:true, isContentEditable:true, textContent:'', closest:()=>null,
    matches:()=>false, contains:()=>false, getBoundingClientRect:()=>({width:100,height:30,left:5,top:5})};
  const turns = [];
  const el = (role, key, textContent) => ({...editor, textContent,
    matches: selector => role === 'user' && selector.includes('data-user-message-bubble'),
    closest: selector => selector === '[data-turn-key]' ? {getAttribute:()=>key} : null,
    querySelector:()=>null});
  const location = {pathname:'/c/a', href:'https://chatgpt.com/c/a'};
  const doc = {readyState:'complete', visibilityState:'visible', body:{innerText:''},
    elementFromPoint:()=>editor, busy:false, dialog:false,
    querySelectorAll(selector) {
      if (selector.includes('#prompt-textarea')) return [editor];
      if (selector.includes('data-user-message-bubble')) return turns;
      return [];
    },
    querySelector(selector) {
      if (selector.includes('aria-modal')) return this.dialog ? {} : null;
      if (selector.includes('stop-button')) return this.busy ? {} : null;
      if (selector.includes('[data-turn-key]')) return turns[0] ?? null;
      return null;
    }
  };
  const read = async (chatID='a', verifyPaint=false, frame=fn=>fn()) =>
    JSON.parse(await probe(doc, location, chatID, verifyPaint, () => ({visibility:'visible', opacity:1}), frame));
  return {editor, doc, location, turns, el, read};
}

test('only a fresh, empty, unchanged home route can switch to temporary chat', async () => {
  const url='https://chatgpt.com/', target=url+'?temporary-chat=true';
  const {editor,doc}=fixture();
  const changes=[];
  const location={href:url,replace:next=>changes.push(next)};
  const run=()=>newHome(location, doc, url, target);
  doc.querySelector=selector=>selector.includes('#prompt-textarea') ? editor : doc.busy;
  doc.busy=true;
  assert.equal(await run(),false);
  doc.busy=false;
  editor.textContent='Unsent';
  assert.equal(await run(),false);
  editor.textContent='';
  location.href=url+'c/new';
  assert.equal(await run(),false);
  location.href=url;
  assert.equal(await run(),true);
  assert.deepEqual(changes,[target]);
  assert.doesNotMatch(source('ChatGPTWebViewMobileFallback.swift'),/addUserScript|setInterval|history\.(pushState|replaceState)/);
});

test('a complete page with an input and zero turns is not a loaded conversation', async () => {
  const {editor, doc, read}=fixture();
  assert.equal((await read()).state,'conversation still empty');
  assert.equal((await read('')).state,'ready');
  assert.equal((await read('other')).state,'different conversation');
  doc.visibilityState='hidden';
  assert.equal((await read()).state,'background');
  doc.visibilityState='visible';
  editor.closest=()=>({});
  assert.equal((await read()).state,'blank page');
  editor.closest=()=>null;
  doc.body.innerText='Chat';
  doc.elementFromPoint=()=>null;
  assert.equal((await read()).state,'no usable composer');
});

test('modern turns, empty placeholders, pending reply and later response',async()=>{
  const {el, turns, doc, read}=fixture();
  const question=el('user','turn-1','Sample message');
  const response=el('assistant','turn-1','');
  turns.push(question,response);
  doc.busy=true;
  const pending=await read();
  assert.deepEqual(pending,{state:'awaiting reply',userID:'turn-1',answered:false,editing:false});
  response.textContent='First chunk';
  assert.equal((await read()).state,'streaming');
  doc.busy=false;
  assert.deepEqual(await read('a',true), {state:'ready',userID:'turn-1',answered:true,editing:false});
  turns.push(el('user','turn-2','Second'));
  const next=await read();
  assert.equal(next.userID,'turn-2');
  assert.equal(next.answered,false);
  assert.doesNotMatch(JSON.stringify(next),/First chunk|Second/);
});

test('protect drafts, dialogs, and a reply that changes during paint', async()=>{
  const {doc,editor,turns,el,location,read}=fixture();
  editor.textContent='Unsent private note';
  const draft=await read();
  assert.equal(draft.editing,true);
  assert.doesNotMatch(JSON.stringify(draft),/Unsent/);
  editor.textContent='';
  doc.dialog=true;
  assert.equal((await read()).state,'dialog');
  doc.dialog=false;
  turns.push(el('assistant','turn','Reply'));
  let frames=0;
  assert.equal((await read('a',true,fn=>{ if (++frames===2) location.pathname='/c/b'; fn(); })).state,'different conversation');
  assert.equal(frames,2);
});

test('all scroll and profile scripts use the isolated world, including delayed retries',()=>{
  for (const name of ['ChatGPTConversationScrollGuard.m','ChatGPTScrollRecovery.m']) {
    const code=source(name);
    for (const match of code.matchAll(/(?:evaluateJavaScript:|initWithSource:)[^;]*?(?:completionHandler:|\];)/gs))
      assert.match(match[0],/inContentWorld:WKContentWorld.defaultClientWorld/, name);
  }
  assert.match(source('ChatGPTWebViewStore.swift'),
    /source: loader \+ invocation, injectionTime: \.atDocumentStart,\s+forMainFrameOnly: true, in: \.defaultClient/);
  assert.match(source('ChatGPTAssetFailureRecovery.m'), /JSCheckScriptSyntax\(/);
  for (const file of ['ChatGPTWebViewChatPerformance.swift','ChatGPTWebViewLatestExchange.swift']) {
    const code=source(file);
    assert.match(code,/controller.add\(bridge, contentWorld: .defaultClient/);
    assert.match(code,/guard box.isScriptInstalled \|\|/);
  }
});

test('the page probe keeps the accepted turn and the module error together without exporting text',async()=>{
  const {turns,doc,location,el}=fixture();
  turns.push(el('user','accepted','Private prompt'));
  doc.busy=true;
  const issue={required:true,retrying:false,refilled:true,count:1,reason:'script load failed'};
  const read = new AsyncFunction('window','document','location','chatID','verifyPaint','getComputedStyle',
    'requestAnimationFrame',script('ChatGPTWebViewHardRefresh.swift','let chatPageProbe'));
  const value=await read({__cpScriptHealth:{issue}},doc,location,'a',false,
    ()=>({visibility:'visible',opacity:1}),fn=>fn());
  assert.deepEqual(JSON.parse(value),
    {state:'awaiting reply',userID:'accepted',answered:false,editing:false,modules:issue});
});

test('an event loop that still runs timers but never paints cannot pass refresh',async () => {
  const {turns,el,doc,location}=fixture();
  turns.push(el('assistant','turn-a','Answer'));
  const frozen = new AsyncFunction('document','location','chatID','verifyPaint','getComputedStyle',
    'requestAnimationFrame','cancelAnimationFrame','setTimeout','clearTimeout',
    script('ChatGPTWebViewHardRefresh.swift','let chatPageProbe'));
  let cancelled=false;
  const value=await frozen(doc,location,'a',true,()=>({visibility:'visible',opacity:1}),
    ()=>42, id=>{cancelled=id===42;},fn=>queueMicrotask(fn),()=>{});
  assert.equal(JSON.parse(value).state,'rendering paused');
  assert.ok(cancelled);
});

test('a focused empty editor after Send is distinct from unsaved text and files', async () => {
  const {doc, editor, turns, el, read} = fixture();
  turns.push(el('user', 'turn-sent', 'Just sent'));
  doc.activeElement = editor;
  editor.contains = value => value === editor;
  assert.equal((await read()).editing, false);
  editor.textContent = 'Next question';
  assert.equal((await read()).editing, true);
  editor.textContent = '';
  const elements = doc.querySelectorAll.bind(doc);
  doc.querySelectorAll = selector => selector === 'input[type=file]' ? [{files:[{}]}] : elements(selector);
  assert.equal((await read()).editing, true);
});

test('a reply can stop painting even while the Stop button is visible', async () => {
  const {turns, el, doc, location} = fixture();
  turns.push(el('user', 'pending-id', 'Sent text'));
  doc.busy = true;
  const readFrozen = new AsyncFunction('document','location','chatID','verifyPaint','getComputedStyle',
    'requestAnimationFrame','cancelAnimationFrame','setTimeout','clearTimeout',
    script('ChatGPTWebViewHardRefresh.swift','let chatPageProbe'));
  const read = async () => JSON.parse(await readFrozen(doc,location,'a',false,
    ()=>({visibility:'visible',opacity:1}),()=>42,()=>{},fn=>queueMicrotask(fn),()=>{}));
  assert.deepEqual(await read(), {state:'rendering paused',userID:'pending-id',answered:false,editing:false});
  turns.push(el('assistant','pending-id','One partial chunk'));
  assert.deepEqual(await read(), {state:'rendering paused',userID:'pending-id',answered:true,editing:false});
});

test('the accepted prompt survives a new row key and a Work composer outside the form',async()=>{
  const {editor,el,turns,doc,location}=fixture();
  const ask=el('user','client-row','Private input');
  ask.matches=selector=>selector.includes('[data-accepted-prompt-id]');
  const identify=(row)=>selector=>{
    if(selector==='[data-accepted-prompt-id]')return {getAttribute:()=> 'saved-id'};
    if(selector==='[data-turn-key]')return {getAttribute:()=>row};
    return null;
  };
  ask.closest=identify('client-row');
  turns.push(ask);
  const query=doc.querySelectorAll.bind(doc);
  doc.querySelectorAll=selector=>{
    if(selector.includes('#prompt-textarea'))return selector.includes('[data-composer-input] textarea')?[editor]:[];
    return query(selector);
  };
  const viewport={width:390,height:774,scale:1,offsetTop:0};
  doc.defaultView={visualViewport:viewport};
  let bottom=428;
  editor.closest=selector=>selector==='[data-thread-scroll-footer]'?
    {getBoundingClientRect:()=>({bottom})}:null;
  const measure=new AsyncFunction('document','location','chatID','verifyPaint','getComputedStyle',
    'requestAnimationFrame','nativeWidth','nativeHeight',script('ChatGPTWebViewHardRefresh.swift','let chatPageProbe'));
  const read=async(chat='a')=>JSON.parse(await measure(doc,location,chat,true,
    ()=>({visibility:'visible',opacity:1}),fn=>fn(),390,774));
  assert.deepEqual(await read(),{state:'viewport still reduced',userID:'saved-id',answered:false,editing:false});
  assert.equal((await read('')).state,'unsaved turn');
  editor.textContent='Unsent';
  assert.deepEqual(await read(),{state:'awaiting reply',userID:'saved-id',answered:false,editing:true});
  editor.textContent='';
  viewport.scale=1.5;
  assert.equal((await read()).state,'awaiting reply');
  viewport.scale=1;
  viewport.height=428;
  assert.equal((await read()).state,'viewport still reduced');
  viewport.height=bottom=774;
  ask.closest=identify('restored-row');
  assert.equal((await read()).state,'awaiting reply');
  turns.push(el('assistant','restored-row','Finished response'));
  assert.deepEqual(await read(),{state:'ready',userID:'saved-id',answered:true,editing:false});
  doc.busy=true;
  assert.equal((await read()).state,'streaming');
});

test('a stop control or user bubble without a stable ID cannot authorize a handoff', async () => {
  const {turns,doc,el,read}=fixture();
  doc.busy=true;
  assert.equal((await read()).state,'unsaved turn');
  doc.busy=false;
  turns.push(el('user','','Unidentified message'));
  assert.equal((await read()).state,'unsaved turn');
  assert.equal((await read('')).state,'unsaved turn');
});

test('saved chat recovery distinguishes an empty shell from a turn still painting', async () => {
  const {doc, turns, el, read, editor}=fixture();
  doc.body.innerText='Suggested prompts';
  assert.equal((await read()).state,'conversation still empty');
  editor.textContent='draft';
  assert.equal((await read()).editing,true);
  editor.textContent='';
  turns.push(el('user','u',''));
  doc.querySelector=()=>null; // Only the newer role selector matches.
  assert.equal((await read()).state,'waiting for content');
  turns[0].textContent='Test';
  assert.equal((await read()).state,'awaiting reply');
  turns.push(el('assistant','a','Received'));
  assert.equal((await read()).state,'ready');
});

test('interaction probe separates responsive frames, paused painting and background pages', async () => {
  const run = new AsyncFunction('document','requestAnimationFrame','cancelAnimationFrame','setTimeout','clearTimeout',
    script('ChatGPTWebViewStore.swift','let interactionProbe'));
  const doc={visibilityState:'visible'};
  let deadline, cancelled;
  const timer=fn=>{ deadline=fn; return 1; };
  assert.equal(await run(doc,fn=>fn(),null,timer,()=>{}),'frames_received');
  const paused=run(doc,()=>42,id=>{cancelled=id;},timer,()=>{});
  deadline();
  assert.equal(await paused,'frame_timeout');
  assert.equal(cancelled,42);
  assert.equal(await run({visibilityState:'hidden'}),'background');
});
