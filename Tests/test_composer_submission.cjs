// Production JS exercised with documented minimal DOM doubles.
const fs = require('node:fs'), assert = require('node:assert/strict');
const source = fs.readFileSync(process.argv[2], 'utf8');
const helpers = source.split('static let composerHelpers = #"""')[1].split('"""#')[0];
const composer = source.split('static let composer = checks + composerHelpers + """')[1].split('"""')[0];
const checks = source.split('static let submissionChecks = composer + """')[1].split('"""')[0];
const readiness = source.split('static let submitReadiness = submissionChecks + """')[1].split('"""')[0];
const submit = source.split('static let submit = submissionChecks + """')[1].split('"""')[0];
function fixture({width=32, disabled=false, ambiguous=false, edited=false, hidden=false, streaming=false, pointerEvents='auto',nearby=false,custom=false,far=false,modern=false,attachment=false,dictation=false,twoEditors=false,editorRule=false,wrongContainer=false,label='Send',testID=null,messageControl=false}={}) {
  const report = 'GF_COMPLETE\nid=sample';
  let clicks = 0;
  const button = {isConnected:true,tagName:'BUTTON',disabled,getAttribute:name=>name==='data-testid'?(custom?'real-send':testID):name==='aria-label'?label:null,closest:s=>(dictation&&s.includes('data-dictation-button'))||(messageControl&&s.includes('data-message-author-role'))?{}:null,
    getBoundingClientRect:()=>({width,height:32,left:far?900:120,right:far?932:152,top:100,bottom:132}),
    style:{visibility:hidden?'hidden':'visible',display:'block',pointerEvents},click:()=>{clicks++;}};
  const scope = {querySelector:()=>null,querySelectorAll:s=>{
    if(s==='input[type=file]'||s==='[data-composer-trailing-controls]')return [];
    if(s.includes('data-composer-attachments'))return attachment?[{childElementCount:1}]:[];
    if(s!=='button' && !s.includes('aria-label="'+label+'"') && !(testID && s.includes('data-testid="'+testID+'"')))return [];
    return nearby?[]:ambiguous?[button,{...button}]:[button];
  },contains:()=>true};
  const editor = {isConnected:true,tagName:'TEXTAREA',value:edited?'user draft':report,
    getBoundingClientRect:()=>({width:200,height:60,left:0,right:200,top:40,bottom:100}),style:{visibility:'visible',display:'block'},getAttribute:n=>n==='id'?'actual-editor':null,
    closest:s=>s.includes('aria-hidden')?null:modern?(s==='[data-composer-body]'?scope:null):scope};
  const extraEditor = {...editor,getAttribute:n=>n==='id'?'other-editor':null};
  const document = {visibilityState:'visible',querySelectorAll:s=>(modern?s==='[data-composer-input] textarea':s==='#prompt-textarea')?(twoEditors?[editor,extraEditor]:[editor]):s==='button'?(ambiguous?[button,{...button}]:[button]):[],
    querySelector:s=>streaming&&s.includes('stop-button')?{}:null};
  const run = script => new Function('document','location','getComputedStyle','path','message','report','expectedTurnID','providerRules','window',
    'function requestID(){return "command";} function latestRenderedTurn(){return {};} function renderedTurnID(){return "turn";} function responseStreaming(){return !!document.querySelector("stop-button");}\n'+helpers+composer+checks+script)(
      document,{origin:'https://chatgpt.com',pathname:'/c/sample'},el=>el.style,'/c/sample','command',report,'turn',{minimumSize:12,sendTestID:custom?'real-send':'',allowNearbySend:custom&&nearby,editorID:editorRule?'actual-editor':'',composerContainer:wrongContainer?'form':''},{innerWidth:400,innerHeight:800});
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
x=fixture({modern:true});assert.equal(x.ready(),'ready');assert.equal(x.submit(),'Requested submission. Check the conversation for delivery.');
x=fixture({modern:true,attachment:true});assert.equal(x.ready(),'attachments_present');assert.equal(x.clicks(),0);
x=fixture({modern:true,dictation:true});assert.equal(x.ready(),'send_button_missing_or_ambiguous');
x=fixture({modern:true,twoEditors:true});assert.equal(x.ready(),'composer_unavailable');
x=fixture({modern:true,twoEditors:true,editorRule:true});assert.equal(x.ready(),'ready');
x=fixture({modern:true,wrongContainer:true});assert.equal(x.ready(),'composer_unavailable');
// Captured device: no ID or test ID; exact aria-label Send, 36x36.
x=fixture({modern:true,width:36});assert.equal(x.ready(),'ready');assert.equal(x.submit(),'Requested submission. Check the conversation for delivery.');
for(const label of ['Start Voice','Copy','Share','Read aloud','Select ChatGPT model','Dictate','Add files and more']){
  x=fixture({modern:true,custom:true,label});assert.equal(x.ready(),'send_button_missing_or_ambiguous');assert.equal(x.clicks(),0);
}
x=fixture({modern:true,custom:true,messageControl:true});assert.equal(x.ready(),'send_button_missing_or_ambiguous');
x=fixture({label:'Send prompt'});assert.equal(x.ready(),'ready');
x=fixture({label:'Send message'});assert.equal(x.ready(),'ready');
console.log('Composer submission fixtures passed.');
