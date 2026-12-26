// Execute the shipped scripts against small DOM doubles. These cover decisions
// and selectors only. The HTTPS UI tests exercise WebKit, rendering and input.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const source = file => fs.readFileSync('ChatGPTWebView/Web/' + file, 'utf8');
const fallback = source('ChatGPTWebViewMobileFallback.swift').split('let script = #"""')[1]
  .split('"""#')[0].replaceAll('\\#(enabledLiteral)', 'true').replaceAll('\\#(baseLiteral)', '""');
const temporary = source('ChatGPTTemporaryChatDefault.m').split('return [NSString stringWithFormat:')[1]
  .split('\n        enabled,')[0].split('\n')
  .map(line => line.trim().replace(/^@/, '').replace(/,$/, ''))
  .filter(line => line.startsWith('"')).map(line => JSON.parse(line)).join('').replaceAll('%@', 'true');

function redirects(code, path, {draft = '', pending = false, sending = false} = {}) {
  const changes = [];
  const location = new URL('https://chatgpt.com' + path);
  location.replace = next => changes.push(next);
  const document = {
    querySelector(selector) {
      if (selector.includes('stop-button')) return sending ? {} : null;
      if (selector.includes('prompt-textarea')) return {textContent: draft};
      throw Error('Unknown selector ' + selector);
    },
    querySelectorAll(selector) {
      assert.equal(selector, '[data-message-author-role]');
      return pending ? [{getAttribute: () => 'user'}] : [];
    }
  };
  // The fixture only evaluates the initial navigation decision.
  const context = {window: {}, location, document, URL, URLSearchParams, addEventListener() {},
    setInterval() {}, sessionStorage: {setItem() {}}};
  vm.runInNewContext(code, context);
  return changes;
}

assert.deepEqual(redirects(fallback, '/c/a'), ['https://chatgpt.com/c/a?mweb_fallback=1']);
assert.deepEqual(redirects(fallback, '/c/a?mweb_fallback=1'), []);
assert.deepEqual(redirects(fallback, '/c/a', {pending:true}), []);
assert.deepEqual(redirects(temporary, '/'), ['https://chatgpt.com/?temporary-chat=true']);
assert.deepEqual(redirects(temporary, '/?temporary-chat=true'), []);
for (const [code, path] of [[fallback, '/c/a'], [temporary, '/']]) {
  assert.deepEqual(redirects(code, path, {sending:true}), []);
  assert.deepEqual(redirects(code, path, {draft:'Unsent'}), []);
}

const AsyncFunction = (async () => {}).constructor;
const check = new AsyncFunction('document', 'location', 'chatID', 'getComputedStyle',
  source('ChatGPTWebViewHardRefresh.swift').split('chatRefreshProbe = #"""')[1].split('"""#')[0]);
async function testRefresh() {
  const editor = {isConnected:true, isContentEditable:true, closest:()=>null, matches:()=>false,
    getBoundingClientRect:()=>({width:100,height:30,left:5,top:5})};
  const doc = {
    readyState:'complete', body:{innerText:''}, elementFromPoint:()=>editor,
    querySelectorAll:selector=>selector.includes('prompt-textarea') ? [editor] : []
  };
  const probe = () => check(doc, {pathname:'/c/right'}, 'right', () => ({visibility:'visible', opacity:1}));
  editor.closest = () => ({hidden:true});
  assert.equal(await probe(), 'blank page');
  editor.closest = () => null;
  assert.equal(await probe(), 'conversation still empty');
  doc.body.innerText = 'Chat';
  const turn = {...editor, textContent:'Server reply'};
  doc.querySelectorAll = selector => selector.includes('prompt-textarea') ? [editor] : [turn];
  assert.equal(await check(doc, {pathname:'/c/wrong'}, 'right', () => ({visibility:'visible', opacity:1})), 'different conversation');
  assert.equal(await probe(), 'ready');
  doc.elementFromPoint = () => null;
  assert.equal(await probe(), 'no usable composer');
}
testRefresh().then(() => console.log('Chat route and refresh fixtures passed.'))
  .catch(error => {console.error(error); process.exitCode = 1;});
