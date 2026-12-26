'use strict';
const assert = require('node:assert/strict');
const test = require('node:test');
const report = require('../.github/scripts/report-ios-runner.cjs');

// Local GitHub API doubles model runner assignment failures, with no
// repository writes or calls to a running workflow.
function fixture() {
  const repo = {full_name:'owner/app'};
  const pull = {number:56, head:{sha:'current', repo}};
  const context = {repo:{owner:'owner',repo:'app'}, payload:{pull_request:pull},
    runId:101, serverUrl:'https://github.com'};
  const job = {id:12, name:'Build ContextPort iOS IPA', status:'completed', conclusion:'cancelled',
    run_attempt:1, labels:['macos-15-intel'], runner_id:0, runner_name:'', steps:[]};
  const comments = [], failures = [];
  const messages = [{annotation_level:'failure', message:'The job was not acquired by Runner of type hosted even after multiple attempts'}];
  const github = {
    rest:{
      pulls:{get:async()=>({data:{head:{sha:'current'},state:'open'}})},
      actions:{listJobsForWorkflowRun:'jobs'}, checks:{listAnnotations:'annotations'},
      issues:{
        listComments:'comments',
        createComment:async({body})=>comments.push({id:83, user:{login:'github-actions[bot]'}, body}),
        updateComment:async({comment_id,body})=>{ assert.equal(comment_id,83); comments[0].body=body; }
      }
    },
    paginate:async key=>({jobs:[job], annotations:messages, comments})[key]
  };
  return {github, context, core:{setFailed:message=>failures.push(message)}, job, comments, failures, messages,
    body:()=>comments[0]?.body || ''};
}

test('assignment failures update one PR comment and retain both sections',async()=>{
  const f=fixture();
  await report(f,'build');
  assert.match(f.body(),/not acquired by Runner/);
  assert.match(f.body(),/No job steps ran/);
  assert.match(f.body(),/Apple silicon macOS pool/);
  assert.equal(f.failures.length,1);
  f.job.name='regression';
  f.job.labels=['macos-15'];
  f.job.id=14;
  f.context.runId=102;
  await report(f,'simulator');
  assert.match(f.body(),/Intel macOS pool/);
  assert.match(f.body(),/Apple silicon macOS pool/);
  assert.match(f.body(),/runs\/101/);
  assert.match(f.body(),/runs\/102/);
  assert.equal(f.comments.length,1);
  assert.equal(f.failures.length,2);
});

test('completion handler repairs a skipped reporter once from the failed run',async()=>{
  const f=fixture();
  const pull=f.context.payload.pull_request;
  f.context.payload={workflow_run:{id:101,head_sha:'current',head_repository:pull.head.repo,
    pull_requests:[pull], run_attempt:1}};
  f.context.runId=777;
  f.messages.length=0;
  await report(f,'build');
  assert.match(f.body(),/runs\/101/);
  assert.doesNotMatch(f.body(),/runs\/777/);
  assert.match(f.body(),/no runner for macos-15-intel/);
  f.github.rest.issues.updateComment=()=>assert.fail('duplicate notification');
  await report(f,'build');
  assert.equal(f.comments.length,1);
  assert.equal(f.failures.length,0);
});

test('preserve concrete diagnostics and ignore newer runs, superseded heads or forks',async()=>{
  const f=fixture();
  await report(f,'build');
  const detailed=f.body().replace(/<!-- runner-failure:.*-->/,'error: unresolved symbol');
  f.comments[0].body=detailed;
  await report(f,'build');
  f.context.runId=100;
  await report(f,'build');
  f.context.runId=103;
  f.context.payload.pull_request.head.sha='old';
  await report(f,'build');
  f.context.payload.pull_request.head.sha='current';
  f.context.payload.pull_request.head.repo.full_name='other/fork';
  await report(f,'build');
  assert.equal(f.body(),detailed);
});

test('ordinary success is untouched and step failures preserve the failing step',async()=>{
  const f=fixture();
  f.job.conclusion='success';
  await report(f,'build');
  assert.equal(f.comments.length,0);
  f.job.conclusion='failure';
  f.job.runner_id=42;
  f.job.steps=[{name:'Archive app',conclusion:'failure'}];
  f.messages[0].message='App.swift:11: error: type mismatch';
  await report(f,'build');
  assert.match(f.body(),/Archive app/);
  assert.match(f.body(),/type mismatch/);
  assert.doesNotMatch(f.body(),/No job steps ran/);
});
