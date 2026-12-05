const assert = require('node:assert/strict');
const fs = require('node:fs');
const AsyncFunction = Object.getPrototypeOf(async function(){}).constructor;
const execute = new AsyncFunction('conversationID','latestOnly','expectedPath','location','document','fetch',
  'AbortController','setTimeout','clearTimeout',fs.readFileSync(process.argv[2],'utf8'));
const path = '/c/test-conversation';
const marker = '[[CP_REQUEST]]\n{"id":"local-1","workspace":"contextport","operation":"diagnostics","params":{}}\n[[/CP_REQUEST]]';
const msg = (id,role,content,status='finished_successfully',extra={}) => ({
  id,author:{role},content:{content_type:'text',parts:[content]},status,...extra});
const user = msg('u1','user','Test command');
const good = msg('a1','assistant',marker);
async function read({messages,mapping,latestOnly=true,route=path,fail=false}) {
  const calls=[];
  const fetch=async url=>{
    calls.push(url);
    const body=url.endsWith('/api/auth/session')?{}:
      url.includes('/conversations/')?(messages===null?null:{messages,title:'Fixture'}):(mapping??null);
    return {ok:!fail&&body!==null,headers:{get:()=>null},text:async()=>JSON.stringify(body)};
  };
  const value=JSON.parse(await execute('test-conversation',latestOnly,path,
    {origin:'https://chatgpt.com',pathname:route,href:'https://chatgpt.com'+route},
    {querySelector:()=>null,title:'Fixture'},fetch,class{signal={};abort(){}},()=>0,()=>{}));
  return {value,calls};
}
const cases=[
 ['completed assistant',{messages:[user,good]},v=>v.latest?.content===marker&&v.latest.complete],
 ['new user after old command',{messages:[user,good,msg('u2','user','later')]},v=>v.latest.role==='user'],
 ['unfinished assistant',{messages:[user,good,msg('a2','assistant',marker,'in_progress')]},v=>v.latest.id==='a2'&&!v.latest.complete],
 ['empty latest assistant',{messages:[user,good,msg('a2','assistant','','in_progress')]},v=>v.latest.id==='a2'&&!v.latest.complete&&v.latest.content===''],
 ['hidden reasoning excluded',{messages:[user,good,msg('r','assistant','analysis','finished_successfully',{channel:'analysis'})]},v=>v.latest.id==='a1'],
 ['active mapping branch',{messages:null,mapping:{current_node:'a1',mapping:{u1:{message:user,parent:null},a1:{message:good,parent:'u1'},other:{message:msg('other','assistant','wrong branch'),parent:'u1'}}}},v=>v.latest.id==='a1'&&v.strategy==='chatgpt-mapping-latest-turn'],
 ['cyclic mapping',{messages:null,mapping:{current_node:'a1',mapping:{a1:{message:good,parent:'a1'}}}},v=>v.latest===null],
 ['changed route',{messages:[user,good],route:'/c/elsewhere'},v=>v.latest===null],
 ['result verification',{messages:[user,good,msg('u2','user','GF_COMPLETE\nid=local-1'),msg('a2','assistant','Done.')]},v=>v.latestUser.content==='GF_COMPLETE\nid=local-1'],
 ['full Save Context compatibility',{messages:[user,good],latestOnly:false},v=>v.turns.length===2&&v.turns[1].content===marker],
 ['provider unavailable',{messages:null,fail:true},v=>v.latest===null&&v.reason.includes('unavailable')],
 ['latest-only bounded request',{messages:[user,good]},(v,calls)=>calls.some(x=>x.endsWith('?num_turns=4'))&&calls.length===2]
];
(async()=>{for(const [name,input,check] of cases){const {value,calls}=await read(input);assert.ok(check(value,calls),name);console.log('PASS capture: '+name);}console.log('Capture fixtures: '+cases.length+' passed');})().catch(e=>{console.error('error: capture regression: '+e.stack);process.exitCode=1;});
