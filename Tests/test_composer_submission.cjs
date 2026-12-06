// Production JS exercised with documented minimal DOM doubles.
const fs = require('node:fs'), assert = require('node:assert/strict');
const source = fs.readFileSync(process.argv[2], 'utf8');
const helpers = source.split('static let composerHelpers = #"""')[1].split('"""#')[0];
const composer = source.split('static let composer = checks + composerHelpers + """')[1].split('"""')[0];
const checks = source.split('static let submissionChecks = composer + """')[1].split('"""')[0];
const readiness = source.split('static let submitReadiness = submissionChecks + """')[1].split('"""')[0];
const submit = source.split('static let submit = submissionChecks + """')[1].split('"""')[0];
function fixture({width=32, disabled=false, ambiguous=false, edited=false, hidden=false, streaming=false, pointerEvents='auto',nearby=false,custom=false,far=false}={}) {
  const report = 'GF_COMPLETE\nid=sample';
  let clicks = 0;
  const button = {isConnected:true,tagName:'BUTTON',disabled,getAttribute:name=>name==='data-testid'?'real-send':null,closest:()=>null,
    getBoundingClientRect:()=>({width,height:32,left:far?900:120,right:far?932:152,top:100,bottom:132}),
    style:{visibility:hidden?'hidden':'visible',display:'block',pointerEvents},click:()=>{clicks++;}};
  const scope = {querySelector:()=>null,querySelectorAll:s=>s==='input[type=file]'||nearby?[]:ambiguous?[button,{...button}]:[button]};
  const editor = {isConnected:true,tagName:'TEXTAREA',value:edited?'user draft':report,
    getBoundingClientRect:()=>({width:200,height:60,left:0,right:200,top:40,bottom:100}),style:{visibility:'visible',display:'block'},closest:()=>scope};
  const document = {visibilityState:'visible',querySelectorAll:s=>s==='#prompt-textarea'?[editor]:s==='button'?(ambiguous?[button,{...button}]:[button]):[],
    querySelector:s=>streaming&&s.includes('stop-button')?{}:null};
  const run = script => new Function('document','location','getComputedStyle','path','message','report','mapVerified','providerRules','window',
    'function requestID(){return "command";}\n'+helpers+composer+checks+script)(
      document,{origin:'https://chatgpt.com',pathname:'/c/sample'},el=>el.style,'/c/sample','command',report,true,{minimumSize:12,sendTestID:custom?'real-send':'',allowNearbySend:custom&&nearby},{innerWidth:400,innerHeight:800});
  return {ready:()=>run(readiness),submit:()=>run(submit),clicks:()=>clicks,button};
}
let x=fixture();assert.equal(x.ready(),'ready');assert.equal(x.submit(),'Requested submission. Check the conversation for delivery.');assert.equal(x.clicks(),1);
x=fixture({disabled:true});assert.equal(x.submit(),'send_button_disabled');assert.equal(x.clicks(),0);x.button.disabled=false;assert.equal(x.ready(),'ready');
x=fixture({ambiguous:true});assert.equal(x.submit(),'send_button_missing_or_ambiguous');assert.equal(x.clicks(),0);
x=fixture({edited:true});assert.equal(x.submit(),'draft_changed_or_sent');assert.equal(x.clicks(),0);
x=fixture({hidden:true});assert.equal(x.submit(),'send_button_missing_or_ambiguous');
x=fixture({streaming:true});assert.equal(x.submit(),'response_streaming_or_command_changed');
x=fixture({pointerEvents:'none'});assert.equal(x.submit(),'send_button_missing_or_ambiguous');
x=fixture({nearby:true});assert.equal(x.ready(),'send_button_missing_or_ambiguous');
x=fixture({nearby:true,custom:true});assert.equal(x.ready(),'ready');assert.equal(x.submit(),'Requested submission. Check the conversation for delivery.');assert.equal(x.clicks(),1);
x=fixture({nearby:true,custom:true,far:true});assert.equal(x.ready(),'send_button_missing_or_ambiguous');assert.equal(x.clicks(),0);
x=fixture({nearby:true,custom:true,ambiguous:true});assert.equal(x.ready(),'send_button_missing_or_ambiguous');assert.equal(x.clicks(),0);
console.log('Composer submission fixtures passed.');
