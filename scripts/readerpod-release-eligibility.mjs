import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const SHA = /^[0-9a-f]{40}$/;
const REPO = "alexj11324/readerPod";
export const gates = Object.freeze({
  444355026: ".github/workflows/backend-ci.yml",
  447091636: ".github/workflows/security-ci.yml",
});
const held = reason => ({ state: "held", reason });
const trusted = (run, id, sha) => Object.hasOwn(gates, id) && run?.workflow_id === Number(id) &&
  run.path === gates[id] && run.repository?.full_name === REPO &&
  run.head_repository?.full_name === REPO && run.event === "push" &&
  run.head_branch === "main" && run.head_sha === sha &&
  Number.isSafeInteger(run.id) && run.id > 0 &&
  Number.isSafeInteger(run.run_attempt) && run.run_attempt > 0;
const green = run => run?.status === "completed" && run.conclusion === "success";
function pathClass(file) {
  if (/^(?:ios\/|docs\/|specs\/|\.github\/ISSUE_TEMPLATE\/)/.test(file) || /^README(?:\.md)?$/.test(file)) {
    return "non_release";
  }
  // Treat known authority/data/release surfaces conservatively even if mixed
  // with ordinary handler work. This is a path hint, never an authorization.
  if (/(?:^|[\/._-])(?:migrations?|auth(?:entication|orization)?|accounts?|data|deploy(?:ment)?|release|secrets?|iam|settings|config|permissions?|entitlements?|middleware|schema|backfill|storage|pyproject|dockerfile|lock)(?:[\/._-]|$)/i.test(file)) {
    return "review";
  }
  return /^(?:backend\/|infra\/workers\/)/.test(file) &&
    !/(?:^|\/)(?:__tests__|tests)(?:\/|$)/.test(file) ? "backend_candidate" : "review";
}

export function plan({ event, main, runLists, paths }) {
  const t = event?.workflow_run;
  const sha = t?.head_sha;
  if (event?.action !== "completed" || event?.repository?.full_name !== REPO ||
      !SHA.test(sha ?? "") || !trusted(t, t?.workflow_id, sha) || !green(t)) return held("untrusted_trigger");
  if (!SHA.test(main ?? "")) return held("canonical_main_unverified");
  const pair = [];
  for (const id of Object.keys(gates)) {
    const list = runLists?.[id];
    if (list?.total_count !== 1 || list.workflow_runs?.length !== 1) return held("exact_gate_missing_or_ambiguous");
    const run = list.workflow_runs[0];
    if (!trusted(run, id, sha) || !green(run) || !Number.isFinite(Date.parse(run.updated_at))) {
      return held("exact_gate_not_green");
    }
    pair.push(run);
  }
  // Both recognized completion events may arrive out of order; only the
  // later authoritative completed attempt emits a plan. Its key is stable on redelivery.
  const order = (a, b) => Date.parse(a.updated_at) - Date.parse(b.updated_at) || a.id - b.id;
  const last = pair.reduce((a, b) => order(a, b) >= 0 ? a : b);
  if (t.id !== last.id || t.run_attempt !== last.run_attempt ||
      t.workflow_id !== last.workflow_id || t.path !== last.path) return held("observe_other_terminal_gate");
  if (!Array.isArray(paths) || paths.length >= 100 ||
      paths.some(p => typeof p !== "string" || !p || p.split("/").some(x => x === ".." || !x))) {
    return held("commit_paths_unverified");
  }
  const scope = paths.map(pathClass);
  const evidence = { source:sha, plan_key:`readerpod-release:${sha}`,
    checks:pair.map(run => ({ workflow_id:run.workflow_id, run_id:run.id, attempt:run.run_attempt })) };
  if (!scope.length || scope.every(v => v === "non_release")) {
    return { state:"skipped", reason:"no_backend_change_in_commit",
      prior_runtime_backlog:"not_evaluated_or_cleared", observed_main:main, ...evidence };
  }
  if (main !== sha) {
    // An exact green runtime candidate superseded by any later main remains
    // recorded, not deployable. Its successor needs its own exact gates and
    // a live signed predecessor runtime comparison in the protected flow.
    return { state:"pending_superseded_runtime", reason:"successor_needs_exact_main_gates_and_serving_diff",
      observed_main:main, ...evidence };
  }
  // A commit path is only a hint. Exact semantic review and comparison from
  // the actual serving predecessor remain private producer responsibilities.
  return { state:"checks_green_owner_custody_required",
    scope: scope.includes("review") ? "mixed_or_unclassified" : "backend_candidate",
    ...evidence };
}

function get(path) {
  return JSON.parse(execFileSync("gh", ["api", "--method", "GET", path],
    { encoding:"utf8", maxBuffer:8 * 1024 * 1024, stdio:["ignore","pipe","ignore"] }));
}
export function observe(event, read = get) {
  const t = event?.workflow_run;
  const sha = t?.head_sha;
  if (event?.action !== "completed" || event?.repository?.full_name !== REPO ||
      !SHA.test(sha ?? "") || !trusted(t,t?.workflow_id,sha) || !green(t)) return held("untrusted_trigger");
  const main = read(`repos/${REPO}/git/ref/heads/main`)?.object?.sha;
  if (!SHA.test(main ?? "")) return held("canonical_main_unverified");
  const runLists = Object.fromEntries(Object.keys(gates).map(id => [id, read(
    `repos/${REPO}/actions/workflows/${id}/runs?head_sha=${sha}&branch=main&event=push&per_page=2`)]));
  const preliminary = plan({event,main,runLists,paths:[]});
  if (preliminary.state === "held") return preliminary;
  const commit = read(`repos/${REPO}/commits/${sha}?per_page=100`);
  if (commit?.sha !== sha || !Array.isArray(commit.files)) return held("commit_paths_unverified");
  // Include old names for rename: moving source into docs is not docs-only.
  const paths = commit.files.flatMap(f => f.status === "renamed"
    ? [f.previous_filename, f.filename] : [f.filename]);
  const finalHead = read(`repos/${REPO}/git/ref/heads/main`)?.object?.sha;
  return plan({event,main:finalHead,runLists,paths});
}
if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  let receipt;
  try {
    receipt = observe(JSON.parse(readFileSync(process.env.GITHUB_EVENT_PATH,"utf8")));
  } catch {
    // No raw GitHub payload/errors, environment, or logs leave this job.
    receipt = held("github_metadata_unavailable");
  }
  process.stdout.write(JSON.stringify(receipt)+"\n");
}
