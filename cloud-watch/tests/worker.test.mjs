import test from "node:test";
import assert from "node:assert/strict";
import {normalizeSpec,githubOutcome} from "../src/worker.mjs";
const env={GITHUB_REPOSITORIES:"DeerSpotter/ContextPort",WATCH_ADAPTERS:JSON.stringify({
  status:{url:"https://example.com/status",statusField:"state",success:["done"],failure:["failed"]}
})};
const spec=normalizeSpec({kind:"github",repository:"DeerSpotter/ContextPort",runID:"123",expectedSHA:"a".repeat(40)},env);
test("exact GitHub identity and conclusion",()=>{
  const run={id:123,repository:{full_name:"DeerSpotter/ContextPort"},head_sha:"a".repeat(40),status:"completed",conclusion:"failure"};
  assert.equal(githubOutcome(run,spec).state,"failed");
  assert.equal(githubOutcome({...run,conclusion:"success"},spec).state,"completed");
  assert.equal(githubOutcome({...run,status:"in_progress",conclusion:null},spec).state,"running");
  assert.throws(()=>githubOutcome({...run,id:124},spec));
  assert.throws(()=>githubOutcome({...run,head_sha:"b".repeat(40)},spec));
  assert.throws(()=>githubOutcome({...run,conclusion:null},spec));
});
test("bounded allowlisted watches",()=>{
  assert.throws(()=>normalizeSpec({...spec,repository:"other/repo"},env));
  assert.throws(()=>normalizeSpec({...spec,intervalSeconds:1},env));
  assert.throws(()=>normalizeSpec({...spec,ttlSeconds:99999999},env));
  assert.throws(()=>normalizeSpec({kind:"json",adapter:"https://example.com"},env));
  assert.equal(normalizeSpec({kind:"json",adapter:"status"},env).adapter,"status");
  assert.throws(()=>normalizeSpec({kind:"json",adapter:"status"},{...env,WATCH_ADAPTERS:JSON.stringify({status:{url:"https://127.0.0.1/status",statusField:"state",success:["done"],failure:[]}})}));
});
