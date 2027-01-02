'use strict';
// Isolated DOM and HTTP doubles for deterministic WebKit capability/error cases.
// The iOS UI test separately uses a real HTTPS server, JS module and WKWebView.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const test = require('node:test');
const vm = require('node:vm');
const source = fs.readFileSync('ChatGPTWebView/Resources/ChatGPTModules.js', 'utf8');
const origin = 'https://chatgpt.com';
const wait = () => new Promise(resolve => setImmediate(resolve));
const hint = href => ({tagName:'LINK', relList:{contains:name => name === 'modulepreload'}, href});
const script = src => ({tagName:'SCRIPT', src});
const ok = () => new Response('export const greeting = 1;', {headers:{'Content-Type':'text/javascript; charset=utf-8'}});

function documentFixture({native=false, hints=[], host=origin, respond=ok}={}) {
    const calls=[], listeners={}, observers=[];
    const head = {querySelectorAll:() => hints};
    const document = {baseURI:host+'/', head,
        createElement:() => ({relList:{supports:rel=> native && rel === 'modulepreload'}})};
    class MutationObserver {
        constructor(callback) {this.callback=callback;}
        observe(root) {assert.equal(root,head);observers.push(this);}
    }
    const window = {};
    const install = vm.runInNewContext(source, {
        document, window, location:{origin:host}, MutationObserver, URL, AbortController, setTimeout, clearTimeout,
        addEventListener:(name, fn)=>{listeners[name]=fn;},
        fetch:async (url, options)=>{calls.push({url, options});return respond(url, options);}
    });
    install(origin, false);
    return {health:window.__cpScriptHealth, calls, listeners, observers, install,
        add: el=>observers.forEach(o=>o.callback([{type:'childList',addedNodes:[el]}])),
        emit:(type, target)=>listeners[type]({type,target,isTrusted:true})};
}

test('legacy WebKit warms every distinct module, with four requests at most, even for late links', async()=>{
    const hints=Array.from({length:37},(_,i)=>hint('/cdn/assets/startup-v2/optimized/assets/'+i+'.js'));
    let live=0, high=0;
    const page=documentFixture({hints,respond:async()=>{
        high=Math.max(high,++live);await wait();live--;return ok();
    }});
    page.install(origin,false);
    page.add(hints[0]);
    page.add(hint('/cdn/assets/late.mjs'));
    for (let i=0; i<25 && page.health.warmed<38; i++) await wait();
    assert.equal(page.observers.length,1);
    assert.equal(page.calls.length,38);
    assert.equal(page.health.warmed,38);
    assert.equal(high,4);
    assert.equal(page.health.issue,null);
    for (const {options} of page.calls) {
        assert.equal(options.mode,'same-origin');
        assert.equal(options.credentials,'same-origin');
        assert.equal(options.redirect,'error');
        assert.equal(options.cache,'default');
    }
});

test('native modulepreload, foreign origins and non-script resources never trigger a fallback request',()=>{
    const native=documentFixture({native:true,hints:[hint('/cdn/assets/a.js')]});
    assert.equal(native.health.fallback,false);
    assert.equal(native.calls.length,0);
    const foreign=documentFixture({host:'https://other.example',hints:[hint('/cdn/assets/a.js')]});
    assert.equal(foreign.health,undefined);
    const blocked=['https://other.example/cdn/assets/a.js','/backend-api/chat.js','/cdn/assets/../other.js',
        'https://person@chatgpt.com/cdn/assets/x.js','/cdn/assets/style.css','data:text/javascript,x',
        'https://chatgpt.com:1234/cdn/assets/other.js'];
    const page=documentFixture({hints:blocked.map(hint)});
    for (const href of blocked) page.emit('error',script(href));
    assert.equal(page.calls.length,0);
});

test('late script errors get one reload per dependency, preserve integrity and stay failed until real execution',async()=>{
    const page=documentFixture({native:true});
    const files=Array.from({length:11},(_,n)=>script('/cdn/assets/chunk-'+n+'.js?token=private'));
    files[0].integrity='sha384-test';
    for (const el of files) {page.emit('error',el);page.emit('error',el);}
    assert.equal(page.health.issue.retrying,true);
    await wait();
    assert.equal(page.calls.length,11);
    assert.equal(page.calls[0].options.integrity,files[0].integrity);
    assert.ok(page.calls.every(x=>x.options.cache==='reload'));
    assert.equal(page.health.repaired,11);
    assert.equal(page.health.issue.count,11);
    assert.equal(page.health.issue.required,true);
    assert.equal(page.health.issue.retrying,false);
    assert.equal(page.health.issue.refilled,true);
    assert.doesNotMatch(JSON.stringify(page.health),/private/);
    for (const el of files) page.emit('load',el);
    assert.equal(page.health.issue,null);
});

test('report HTTP and MIME failures without promoting a speculative hint into a broken import',async()=>{
    const page=documentFixture({hints:[hint('/cdn/assets/missed.js')],respond:()=>new Response('no',{status:503})});
    await wait();
    assert.equal(page.health.issue.required,false);
    assert.equal(page.health.issue.refilled,false);
    assert.equal(page.health.issue.reason,'HTTP 503');
    page.emit('error',script('/cdn/assets/missed.js'));
    await wait();
    assert.equal(page.health.issue.required,true);
    assert.equal(page.health.issue.reason,'HTTP 503');
    assert.equal(page.calls.length,2);
    const html=documentFixture({respond:()=>new Response('login',{headers:{'Content-Type':'text/html'}})});
    html.listeners.unhandledrejection({isTrusted:true,reason:new Error('Failed to fetch dynamically imported module: https://chatgpt.com/cdn/assets/a.js')});
    await wait();
    assert.equal(html.health.issue.reason,'unexpected script type');
    assert.equal(html.health.repaired,0);
});
