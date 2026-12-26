'use strict';

// Read a finished job once. A missing runner has no step log, but GitHub
// attaches the scheduling error to its check run. Both iOS workflows share
// a single PR comment with independent build and simulator sections.
module.exports = async function reportRunner({github, context, core}, section) {
  const event = context.payload;
  const completed = event.workflow_run;
  const repo = context.repo;
  const fullName = repo.owner + '/' + repo.repo;
  const simulator = section === 'simulator';
  const runId = completed?.id ?? context.runId;
  const pull = completed ? completed.pull_requests?.find(p => p.head.sha === completed.head_sha)
                         : event.pull_request;
  if (!pull || (completed ? completed.head_repository?.full_name : pull.head.repo.full_name) !== fullName) return;
  const head = pull.head.sha;
  const issue = {...repo, issue_number: pull.number};
  const current = await github.rest.pulls.get({...repo, pull_number: pull.number});
  if (current.data.head.sha !== head || current.data.state !== 'open') return;

  const jobs = await github.paginate(github.rest.actions.listJobsForWorkflowRun,
    {...repo, run_id: runId, filter: 'latest', per_page: 100});
  const mac = jobs.find(j => j.name === (simulator ? 'regression' : 'Build ContextPort iOS IPA'));
  const preflight = jobs.find(j => j.name === 'Portable preflight (Linux)');
  const job = preflight?.conclusion === 'failure' ? preflight : mac;
  if (!job || job.conclusion === 'success' || job.conclusion === 'skipped' ||
      job.status !== 'completed') return;
  if (completed && job.run_attempt && job.run_attempt !== completed.run_attempt) return;

  const annotations = [];
  try {
    const checkId = Number(job.check_run_url?.split('/').pop() || job.id);
    const entries = await github.paginate(github.rest.checks.listAnnotations,
      {...repo, check_run_id: checkId, per_page: 100});
    for (const entry of entries) {
      if (entry.message && entry.annotation_level === 'failure') annotations.push(entry.message);
    }
  } catch (error) {
    annotations.push('GitHub could not return check annotations. ' + error.message);
  }
  const steps = job.steps || [];
  const unassigned = !steps.length && !job.runner_id && !job.runner_name;
  const details = [...annotations];
  if (unassigned) {
    const label = job.labels?.join(', ') || 'hosted runner';
    details.push('GitHub assigned no runner for ' + label + '. No job steps ran.');
    if (job === mac && job.run_attempt === 1) {
      const alternate = job.labels?.includes('macos-15-intel') ? 'Apple silicon' : 'Intel';
      details.push('Re-run failed jobs to use the ' + alternate + ' macOS pool.');
    }
  } else {
    for (const step of steps) {
      if (['failure', 'cancelled'].includes(step.conclusion)) details.push(step.name + ' — ' + step.conclusion);
    }
    if (!details.length) details.push(job.name + ' — ' + job.conclusion);
  }

  const marker = '<!-- contextport-ios-build -->';
  const revision = marker + '\n<!-- head:' + head + ' -->';
  const boundary = '\n\n<!-- simulator -->\n';
  const comments = await github.paginate(github.rest.issues.listComments, issue);
  const existing = comments.find(c => c.user?.login === 'github-actions[bot]' && c.body?.startsWith(marker));
  const parts = existing?.body?.startsWith(revision) ? existing.body.slice(revision.length).split(boundary) : [];
  const index = simulator ? 1 : 0;
  const saved = parts[index] || '';
  const previousRun = Number(saved.match(/\/actions\/runs\/(\d+)/)?.[1] || 0);
  // Preserve the real compiler/test error published by a running job.
  if (previousRun > runId || (previousRun === runId && !saved.includes('macOS build pending.') &&
      !saved.includes('macOS runner requested.') && !saved.includes('<!-- runner-failure:'))) return;
  const stamp = '<!-- runner-failure:' + runId + ':' + job.id + ' -->';
  if (saved.includes(stamp)) return;
  const link = context.serverUrl + '/' + fullName + '/actions/runs/' + runId;
  const title = simulator ? 'iOS regression did not complete.' : 'iOS build did not complete.';
  parts[index] = '\n' + stamp + '\n**' + title + '** [Open the run](' + link + ').\n\n' +
    details.join('\n').slice(0, 9000).split('\n').map(line => '    ' + line).join('\n');
  const body = revision + (parts[0] || '') + (parts[1] ? boundary + parts[1] : '');
  if (existing) await github.rest.issues.updateComment({...repo, comment_id: existing.id, body});
  else await github.rest.issues.createComment({...issue, body});
  // The independent workflow reports an already failed run. Its own
  // outcome reflects delivery, not the original build's conclusion.
  if (!completed) core.setFailed(details.join(' ').slice(0, 1000));
};
