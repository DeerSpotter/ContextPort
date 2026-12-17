// Cloudflare-hosted read-only watcher. Single owner deployment; no remote
// code execution, arbitrary URL fetching, GitHub mutations or phone credentials.
const MAX_BYTES = 512 * 1024;
const TERMINAL = new Set(["completed","failed","cancelled","expired"]);
const keyOK = s => typeof s === "string" && /^[A-Za-z0-9_-]{1,80}$/.test(s);
const repoOK = s => typeof s === "string" && /^[A-Za-z0-9_.-]{1,100}\/[A-Za-z0-9_.-]{1,100}$/.test(s)
  && s.split("/").every(v => v !== "." && v !== "..");
const idOK = s => typeof s === "string" && /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(s);
const clipped = (v,n=160) => typeof v === "string" ? v.slice(0,n) : "";
const now = () => Math.floor(Date.now()/1000);
class WatchError extends Error {
  constructor(message, status=400) { super(message); this.status=status; }
}
function json(value,status=200) {
  return Response.json(value,{status,headers:{"Cache-Control":"no-store","X-Content-Type-Options":"nosniff"}});
}
async function authorized(req, env) {
  const secret = env.WATCH_TOKEN;
  if (typeof secret !== "string" || secret.length < 32) return false;
  const supplied = req.headers.get("Authorization") || "";
  if (supplied.length > 512 || !supplied.startsWith("Bearer ")) return false;
  const digest = async s => new Uint8Array(await crypto.subtle.digest("SHA-256",new TextEncoder().encode(s)));
  const a=await digest(secret), b=await digest(supplied.slice(7));
  let diff=0; for(let i=0;i<a.length;i++) diff |= a[i]^b[i];
  return diff===0;
}
function checkedURL(raw) {
  let u; try { u = new URL(raw); } catch { throw new WatchError("Invalid configured adapter URL"); }
  // Operator config only. No arbitrary URLs, credentials, redirects or IP hosts.
  if (u.protocol!=="https:" || u.username || u.password || u.hash || u.search || u.port ||
      !/^[a-z][a-z0-9.-]+\.[a-z]{2,}$/i.test(u.hostname) ||
      /(?:^|\.)(localhost|local|internal|test|invalid)$/i.test(u.hostname)) {
    throw new WatchError("Adapter must use a fixed public HTTPS URL");
  }
  return u.href;
}
function adapter(env,name) {
  if (!keyOK(name)) throw new WatchError("Invalid adapter name");
  let entries; try { entries=JSON.parse(env.WATCH_ADAPTERS || "{}"); } catch { throw new WatchError("Invalid server adapter configuration",500); }
  if (!entries || !Object.hasOwn(entries,name)) throw new WatchError("Adapter is not configured");
  const a=entries[name];
  if (!a || !keyOK(a.statusField) || !Array.isArray(a.success) || !a.success.length || !Array.isArray(a.failure) ||
      [...a.success,...a.failure].some(v=>typeof v!=="string" || !v || v.length>80) ||
      a.success.some(v=>a.failure.includes(v))) throw new WatchError("Invalid adapter status mapping",500);
  return {url:checkedURL(a.url),statusField:a.statusField,success:a.success,failure:a.failure};
}
export function normalizeSpec(raw,env) {
  if (!raw || typeof raw!=="object" || Array.isArray(raw)) throw new WatchError("Invalid watch");
  const interval = raw.intervalSeconds ?? 300, ttl=raw.ttlSeconds ?? 86400;
  if (!Number.isInteger(interval) || interval<300 || interval>86400 ||
      !Number.isInteger(ttl) || ttl<interval || ttl>604800) throw new WatchError("Interval 300–86400 seconds; lifetime up to seven days");
  if (raw.kind==="github") {
    const allowed=(env.GITHUB_REPOSITORIES||"").split(",").map(x=>x.trim().toLowerCase());
    if (!repoOK(raw.repository) || !allowed.includes(raw.repository.toLowerCase()) ||
        !/^[1-9][0-9]{0,19}$/.test(raw.runID||"") || typeof raw.runID!=="string" ||
        (raw.expectedSHA!=null && (typeof raw.expectedSHA!=="string" || !/^[0-9a-f]{40}$/i.test(raw.expectedSHA)))) {
      throw new WatchError("Use an allowed repository, exact run ID and optional full commit SHA");
    }
    return {kind:"github",repository:raw.repository.toLowerCase(),runID:raw.runID,
      expectedSHA:raw.expectedSHA?.toLowerCase()??null,intervalSeconds:interval,ttlSeconds:ttl};
  }
  if (raw.kind==="json") {
    adapter(env,raw.adapter);
    return {kind:"json",adapter:raw.adapter,intervalSeconds:interval,ttlSeconds:ttl};
  }
  throw new WatchError("Unsupported watch kind");
}
async function boundedJSON(response,limit=MAX_BYTES) {
  if (!response.body) throw new WatchError("Empty HTTP response",502);
  const reader=response.body.getReader();
  let size=0; const chunks=[];
  try {
    while(true) {
      const {done,value}=await reader.read(); if(done)break;
      size+=value.byteLength;
      if(size>limit) throw new WatchError("HTTP response exceeds size limit",502);
      chunks.push(value);
    }
  } finally { await reader.cancel().catch(()=>{}); }
  const data=new Uint8Array(size); let offset=0;
  for(const chunk of chunks){data.set(chunk,offset);offset+=chunk.byteLength;}
  try{return JSON.parse(new TextDecoder().decode(data));}catch{throw new WatchError("Invalid JSON response",502);}
}
function githubHeaders(env) {
  const h={"Accept":"application/vnd.github+json","X-GitHub-Api-Version":"2022-11-28","User-Agent":"ContextPort-CloudWatch"};
  if(env.GITHUB_TOKEN) h.Authorization="Bearer "+env.GITHUB_TOKEN;
  return h;
}
async function upstream(url,headers={}) {
  const response=await fetch(url,{method:"GET",headers,redirect:"error",signal:AbortSignal.timeout(12000)});
  if(!response.ok) {
    const error=new WatchError("Upstream HTTP "+response.status,502);
    const seconds=Number(response.headers.get("Retry-After"));
    const reset=Number(response.headers.get("X-RateLimit-Reset"));
    error.retry=Math.max(0,Number.isFinite(seconds)?seconds:0,Number.isFinite(reset)?reset-now():0);
    await response.body?.cancel().catch(()=>{});
    throw error;
  }
  return boundedJSON(response);
}
export function githubOutcome(run,spec) {
  // Compare string IDs to avoid silent numeric rounding on extremely large IDs.
  if(String(run.id)!==spec.runID || run.repository?.full_name?.toLowerCase()!==spec.repository ||
      (spec.expectedSHA && run.head_sha?.toLowerCase()!==spec.expectedSHA)) {
    throw new WatchError("Run identity or commit did not match approved watch",502);
  }
  const status=clipped(run.status), conclusion=clipped(run.conclusion);
  if (!["queued","requested","waiting","pending","in_progress","completed"].includes(status))
    throw new WatchError("Unknown workflow status",502);
  if(status==="completed" && !conclusion) throw new WatchError("Completed run has no conclusion",502);
  const state=status==="completed"?(conclusion==="success"?"completed":conclusion==="cancelled"?"cancelled":"failed"):
      status==="in_progress"?"running":"waiting";
  return {state,result:{status,conclusion,headSHA:clipped(run.head_sha,40),runID:spec.runID,
    repository:spec.repository,htmlURL:"https://github.com/"+spec.repository+"/actions/runs/"+spec.runID,
    artifactsURL:"https://api.github.com/repos/"+spec.repository+"/actions/runs/"+spec.runID+"/artifacts"}};
}
async function check(spec,env) {
  // Revalidate current operator allowlist on every check.
  normalizeSpec(spec,env);
  if(spec.kind==="github") {
    const base="https://api.github.com/repos/"+spec.repository+"/actions/runs/"+spec.runID;
    const outcome=githubOutcome(await upstream(base,githubHeaders(env)),spec);
    if(TERMINAL.has(outcome.state)){
      // Metadata only. No artifact download or log/credential collection.
      try {
        const data=await upstream(base+"/artifacts?per_page=30",githubHeaders(env));
        outcome.result.artifacts=(Array.isArray(data.artifacts)?data.artifacts:[]).slice(0,30).map(a=>({
          id:String(a.id),name:clipped(a.name),expired:a.expired===true,sizeBytes:Number(a.size_in_bytes)||0
        }));
      } catch(e) { outcome.result.artifactError=clipped(e.message,200); }
      if(outcome.state==="failed") outcome.result.diagnosticsURL=outcome.result.htmlURL;
    }
    return outcome;
  }
  const a=adapter(env,spec.adapter), data=await upstream(a.url,{"Accept":"application/json"});
  const value=data && Object.hasOwn(data,a.statusField)?data[a.statusField]:null;
  if(typeof value!=="string" || !value || value.length>80) throw new WatchError("Configured status field missing or invalid",502);
  // Do not relay arbitrary remote text or response bodies. Only configured
  // terminal classifications and a short status value.
  return {state:a.success.includes(value)?"completed":a.failure.includes(value)?"failed":"running",
    result:{adapter:spec.adapter,status:a.success.includes(value)||a.failure.includes(value)?value:"nonterminal"}};
}
function publicRow(row) {
  return {id:row.id,spec:JSON.parse(row.spec),state:row.state,result:JSON.parse(row.result),
    createdAt:row.created_at,updatedAt:row.updated_at,expiresAt:row.expires_at,
    nextCheckAt:TERMINAL.has(row.state)?null:row.due_at,attempts:row.attempts,failures:row.failures};
}
async function getRow(env,id) {
  return env.DB.prepare("SELECT * FROM watches WHERE id=?").bind(id).first();
}
async function sweep(env) {
  const t=now();
  await env.DB.prepare("UPDATE watches SET state='expired',updated_at=?,lease=NULL,lease_until=0 WHERE state IN ('waiting','running') AND expires_at<=?").bind(t,t).run();
  // Terminal history is retained for 30 days; bounded active watches and
  // subrequests per cron keep this practical on a small deployment.
  await env.DB.prepare("DELETE FROM watches WHERE state IN ('completed','failed','cancelled','expired') AND updated_at<?").bind(t-30*86400).run();
  const {results}=await env.DB.prepare("SELECT * FROM watches WHERE state IN ('waiting','running') AND due_at<=? AND lease_until<=? AND expires_at>? ORDER BY due_at,id LIMIT 8").bind(t,t,t).all();
  for(const row of results) {
    const lease=crypto.randomUUID(), started=now();
    const claimed=await env.DB.prepare("UPDATE watches SET lease=?,lease_until=?,attempts=attempts+1 WHERE id=? AND state IN ('waiting','running') AND lease_until<=? AND due_at<=? AND expires_at>?").bind(lease,started+120,row.id,started,started,started).run();
    if(claimed.meta.changes!==1)continue;
    const spec=JSON.parse(row.spec);
    let result,state,failures=0,next=started+spec.intervalSeconds;
    try {
      const out=await check(spec,env); result=out.result; state=out.state;
    } catch(e) {
      failures=row.failures+1;
      state=row.state;
      result={...JSON.parse(row.result),checkError:clipped(e.message,240),consecutiveFailures:failures};
      next=started+Math.min(86400,Math.max(spec.intervalSeconds*2**Math.min(failures,6),e.retry||0));
    }
    // Lease CAS prevents overlapping cron executions or cancellation from
    // overwriting a newer result. Errors are not falsely labelled CI failures.
    await env.DB.prepare("UPDATE watches SET state=?,result=?,updated_at=?,due_at=?,failures=?,lease=NULL,lease_until=0 WHERE id=? AND lease=? AND state IN ('waiting','running')")
      .bind(state,JSON.stringify(result),now(),next,failures,row.id,lease).run();
  }
}
export default {
  async fetch(req,env) {
    if(!await authorized(req,env))return json({error:"Unauthorized"},401);
    try {
      const u=new URL(req.url);
      if(u.search)throw new WatchError("No query parameters");
      if(u.pathname==="/v1/health" && req.method==="GET")return json({apiVersion:1,cronSeconds:300});
      if(u.pathname==="/v1/adapters" && req.method==="GET"){
        const configured=JSON.parse(env.WATCH_ADAPTERS||"{}");
        return json({adapters:Object.keys(configured).filter(keyOK).filter(name=>{try{adapter(env,name);return true}catch{return false}})});
      }
      if(u.pathname==="/v1/watches" && req.method==="POST"){
        const raw=await boundedJSON(req,16384);
        if(!idOK(raw?.id))throw new WatchError("Client-generated UUID required");
        const id=raw.id.toLowerCase(),spec=normalizeSpec(raw.spec,env),encoded=JSON.stringify(spec),t=now();
        // Atomic capacity + idempotent client ID; no duplicate watch on retry.
        await env.DB.prepare("INSERT OR IGNORE INTO watches(id,spec,state,created_at,updated_at,expires_at,due_at) SELECT ?,?,'waiting',?,?,?,? WHERE (SELECT count(*) FROM watches WHERE state IN ('waiting','running'))<16")
          .bind(id,encoded,t,t,t+spec.ttlSeconds,t).run();
        const row=await getRow(env,id);
        if(!row)throw new WatchError("Active watch capacity reached",429);
        if(row.spec!==encoded)throw new WatchError("Watch ID already has another specification",409);
        return json(publicRow(row),201);
      }
      const match=u.pathname.match(/^\/v1\/watches\/([0-9a-f-]{36})(\/cancel)?$/i);
      if(match && idOK(match[1])){
        const id=match[1].toLowerCase();
        if(match[2] && req.method==="POST"){
          await env.DB.prepare("UPDATE watches SET state='cancelled',updated_at=?,lease=NULL,lease_until=0 WHERE id=? AND state IN ('waiting','running')").bind(now(),id).run();
        } else if(match[2] || req.method!=="GET")throw new WatchError("Unsupported method",405);
        const row=await getRow(env,id);
        if(!row)throw new WatchError("Watch not found",404);
        return json(publicRow(row));
      }
      return json({error:"Unknown route"},404);
    } catch(e) { return json({error:e instanceof WatchError?e.message:"Watch service operation failed"},e instanceof WatchError?e.status:500); }
  },
  async scheduled(_controller,env,ctx) { ctx.waitUntil(sweep(env)); }
};
