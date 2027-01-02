// Production JS in documented minimal DOM doubles. No provider credentials,
// browser network, real account data or live UI actions in this fixture.
const fs = require('node:fs'), assert = require('node:assert/strict');
const source = fs.readFileSync(process.argv[2], 'utf8');
const inspection = fs.readFileSync(process.argv[3], 'utf8');
function literal(s, start, end) {
  const result = s.split(start)[1]?.split(end)[0];
  assert.ok(result, 'Production script not found: ' + start);
  return result;
}
const turn = literal(source, 'static let turnRecognition = #"""', '"""#');
const helper = literal(source, 'static let composerHelpers = #"""', '"""#');
const recent = literal(source, 'static let confirmRecent = turnRecognition + #"""', '"""#');
const ui = literal(inspection, 'static let script = ChatHealth.probeHelpers + ChatHealth.composerHelpers + #"""', '"""#');
const secret = 'PRIVATE_DRAFT_AND_MESSAGE_123';
const report = 'GF_COMPLETE\nid=original\nworkspace=contextport';
function node(tag, attrs={}, text='') {
  return {
    tagName:tag, isConnected:true, disabled:false, innerText:text, textContent:text,
    value:text, dataset:{messageId:attrs['data-message-id']}, attributes:Object.keys(attrs).map(name=>({name})),
    getAttribute:n=>attrs[n]??null, closest:()=>null, contains:other=>false,
    // Minimal Element.matches double: only the attribute selectors used by
    // responseStreaming are supported. Unexpected selectors fail explicitly.
    matches:selector=>{
      const match=/^\[([a-zA-Z0-9_-]+)(?:="([^"]*)")?\]$/.exec(selector);
      assert.ok(match, 'Unsupported fixture matches selector: '+selector);
      return Object.prototype.hasOwnProperty.call(attrs,match[1]) &&
        (match[2]===undefined || attrs[match[1]]===match[2]);
    },
    querySelector:()=>null, querySelectorAll:()=>[],
    getBoundingClientRect:()=>({x:20,y:40,width:180,height:36,left:20,top:40,right:200,bottom:76})
  };
}
const user=node('DIV',{'data-message-author-role':'user','data-message-id':'first'},report);
const later=node('DIV',{'data-message-author-role':'assistant','data-message-id':'second'},secret);
const button=node('BUTTON',{'aria-label':secret,'data-testid':secret,'id':secret},secret);
const document={
  visibilityState:'visible',activeElement:null,
  querySelectorAll:s=>s==='[data-message-author-role]'?[user,later]:
    s.startsWith('button,[role="button"]')?[button]:[],
  querySelector:()=>null
};
const location={origin:'https://chatgpt.com',pathname:'/c/sample',href:'https://chatgpt.com/c/sample'};
const window={innerWidth:400,innerHeight:800};
const getComputedStyle=()=>({display:'block',visibility:'visible',pointerEvents:'auto'});
const names=['document','location','path','expectedURL','providerRules','window','getComputedStyle','report'];
function run(script, overrides={}) {
  return new Function(...names, script)(
    overrides.document??document,overrides.location??location,'/c/sample',location.href,
    overrides.rules??{},window,getComputedStyle,overrides.report??report);
}
const output=run(turn+helper+ui);
const snapshot=JSON.parse(output);
assert.equal(snapshot.ok,true);
assert.equal(snapshot.latestTurn.role,'assistant');
assert.equal(snapshot.latestTurn.hasIdentity,true);
assert.equal(snapshot.controls.length,1);
assert.equal(snapshot.controls[0].hasLabel,true);
assert.equal(snapshot.controls[0].label,null);
assert.equal(snapshot.controls[0].id,null);
assert.equal(snapshot.controls[0].testID,null);
assert.ok(!output.includes(secret),'Private message, label, or ID leaked');
assert.equal(run(turn+recent),true,'Earlier exact visible user report not reconciled');
assert.equal(run(turn+recent,{report:'different'}),false);
assert.equal(run(turn+recent,{location:{...location,pathname:'/c/another'}}),false);
assert.equal(JSON.parse(run(turn+helper+ui,{location:{...location,href:'https://chatgpt.com/c/another'}})).ok,false);
console.log('Live UI structural privacy and recent-report reconciliation fixtures passed.');
