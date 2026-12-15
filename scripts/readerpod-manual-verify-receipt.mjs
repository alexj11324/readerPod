// Authorization: copy into the established Cloudflare connector GET-only executor.
// Set args internally from the protected Actions run. Never surface raw storage payloads.
export async function inspectManualReceipt({ day, run, read }) {
  if (!/^\d{4}-\d\d-\d\d$/.test(day) || !/^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/.test(run)) {
    throw new Error("Expected exact protected UTC day and run UUID");
  }
  const prefix = `discover/manual-collection/v1/${day}/${run}/`;
  const [request, plan, position, complete, terminal] = await Promise.all(["request","plan","position","complete","hold"]
    .map(name => read(prefix + name + ".json")));
  if (!request) return {state:"not_verified_or_not_admitted", admitted:false, complete:false};
  if (request.day !== day || request.run_id !== run || request.kind !== "discover_manual_collect") {
    throw new Error("Mismatched protected receipt");
  }
  if (terminal && (complete || !["origin_authority_unavailable","expired_reconciled"].includes(terminal.kind) || terminal.run_id !== run)) {
    throw new Error("Invalid terminal receipt");
  }
  if (!plan) {
    if (terminal || complete || position) throw new Error("Missing plan for terminal or position proof");
    return {state:"admitted_no_plan", admitted:true, complete:false};
  }
  if (!Array.isArray(plan.entries) || plan.entries.some(x=>!["source","author"].includes(x.kind))) {
    throw new Error("Invalid plan counts");
  }
  const planned = {
    sources:plan.entries.filter(x=>x.kind==="source").length,
    authors:plan.entries.filter(x=>x.kind==="author").length,
  };
  if (terminal && (!Number.isSafeInteger(terminal.cursor) || terminal.cursor < 0 ||
      terminal.cursor !== (position?.cursor ?? 0) || terminal.cursor > plan.entries.length ||
      !["request_etag","plan_etag","active_etag","lease_etag"].every(key => typeof terminal[key] === "string" && terminal[key]) ||
      (position ? typeof terminal.position_etag !== "string" || !terminal.position_etag : terminal.position_etag !== null) ||
      typeof terminal.held_at !== "string" || !Number.isFinite(Date.parse(terminal.held_at)) ||
      (terminal.kind === "expired_reconciled" && (typeof terminal.released_etag !== "string" || !terminal.released_etag)))) {
    throw new Error("Invalid terminal checkpoint binding");
  }
  const terminalState = terminal?.kind === "expired_reconciled" ? "expired_reconciled_hold" : "terminal_origin_hold";
  const receipt = complete ?? position;
  if (!receipt) return {state:terminal ? terminalState : "planned_no_cursor",admitted:true,planned,complete:false};
  const counters = ["cursor","offset","acknowledged","observed","unsuccessful","authorsAccepted","authorsSkipped"];
  for (const name of counters) {
    if (!Number.isSafeInteger(receipt[name]) || receipt[name]<0) throw new Error("Invalid receipt counters");
  }
  if (receipt.cursor>plan.entries.length||receipt.acknowledged>receipt.observed) throw new Error("Inconsistent counters");
  const edition = value => value === null || (typeof value === "string" && value.trim().length > 0 && value.length <= 128);
  const stamp = value => typeof value === "string" && Number.isFinite(Date.parse(value));
  if (complete && ((plan.entries.length === 0
      ? !!position || receipt.position_etag !== null || counters.some(key => receipt[key] !== 0)
      : !position || typeof receipt.position_etag !== "string" || !receipt.position_etag.trim() ||
        counters.some(key => receipt[key] !== position[key])) || !edition(receipt.current_edition) || !edition(receipt.previous_edition) ||
      !edition(plan.previous_edition) || receipt.previous_edition !== plan.previous_edition ||
      !stamp(plan.queued_at) || receipt.prepared_at !== plan.queued_at || !stamp(receipt.completed_at) ||
      Date.parse(receipt.completed_at) < Date.parse(receipt.prepared_at) || receipt.cursor!==plan.entries.length||receipt.offset!==0||
      receipt.acknowledged!==receipt.observed||receipt.paid_dispatches!==0||
      receipt.published_by_this_run!==false||receipt.catalog_metadata_only!==true||
      receipt.qualification!=="normal_pool_only"||receipt.paid_review!=="not_requested")) {
    throw new Error("Completion invariants disagree");
  }
  return {
    state:complete ? "catalog_stage_complete" : terminal ? terminalState : "in_progress_or_held",
    admitted:true,planned,complete:Boolean(complete),
    entriesReconciled:receipt.cursor,entriesRemaining:plan.entries.length-receipt.cursor,
    publisherCandidatesObserved:receipt.observed,publisherCandidatesAcknowledged:receipt.acknowledged,
    unsuccessfulEntries:receipt.unsuccessful,authorMetadataAccepted:receipt.authorsAccepted,
    authorMetadataSkipped:receipt.authorsSkipped,
    ...(complete ? {editionUnchanged:receipt.current_edition===receipt.previous_edition,paidDispatches:0} : {}),
  };
}

import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const [day, run, folder] = process.argv.slice(2);
  try {
    if (!folder) throw new Error("Expected UTC day, protected run UUID and private receipt folder");
    const out = await inspectManualReceipt({day,run,read:async key=>{
      // Any storage read is an explicitly separate owner-approved GET.
      // This command only validates the five expected local proof files.
      const leaf=key.split("/").at(-1);
      try {
        return JSON.parse(await readFile(resolve(folder,leaf),"utf8"));
      } catch (error) {
        if (error.code==="ENOENT") return null;
        throw new Error("Invalid local receipt");
      }
    }});
    console.log(JSON.stringify(out));
  } catch {
    console.error("Manual collection receipt not verified");
    process.exitCode=1;
  }
}
