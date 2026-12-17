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
  const reconciled = terminal?.kind === "expired_reconciled";
  const terminalState = reconciled ? "terminal_expired_reconciled" : "terminal_origin_hold";
  if (terminal && (complete || (!reconciled && terminal.kind !== "origin_authority_unavailable") || terminal.run_id !== run)) {
    throw new Error("Invalid terminal receipt");
  }
  if (reconciled) {
    // Body consistency only: the read adapter supplies JSON, not trusted R2 ETags.
    const nonnegative = value => Number.isSafeInteger(value) && value >= 0;
    const tag = value => typeof value === "string" && value.length > 0;
    const page = terminal.index_page ?? 0;
    if (!Array.isArray(plan?.entries) ||
        !nonnegative(terminal.cursor) || terminal.cursor > plan.entries.length ||
        !nonnegative(page) || terminal.cursor !== (position?.cursor ?? 0) ||
        page !== (position?.indexPage ?? 0) ||
        (page > 0 && plan.entries[terminal.cursor]?.kind !== "source") ||
        !["request_etag","plan_etag","active_etag","lease_etag","released_etag"].every(key => tag(terminal[key])) ||
        (position ? !tag(terminal.position_etag) : terminal.position_etag !== null)) {
      throw new Error("Invalid reconciled receipt");
    }
  }
  if (!plan) return {state:"admitted_no_plan", admitted:true, complete:false};
  if (!Array.isArray(plan.entries) || plan.entries.some(x=>!["source","author"].includes(x.kind))) {
    throw new Error("Invalid plan counts");
  }
  const planned = {
    sources:plan.entries.filter(x=>x.kind==="source").length,
    authors:plan.entries.filter(x=>x.kind==="author").length,
  };
  const receipt = complete ?? position;
  if (!receipt) return {state:terminal ? terminalState : "planned_no_cursor",admitted:true,planned,complete:false};
  for (const name of ["cursor","offset","acknowledged","observed","unsuccessful","authorsAccepted","authorsSkipped"]) {
    if (!Number.isSafeInteger(receipt[name]) || receipt[name]<0) throw new Error("Invalid receipt counters");
  }
  if (receipt.cursor>plan.entries.length||receipt.acknowledged>receipt.observed) throw new Error("Inconsistent counters");
  if (complete && (receipt.cursor!==plan.entries.length||receipt.offset!==0||
      receipt.acknowledged!==receipt.observed||receipt.paid_dispatches!==0||
      receipt.published_by_this_run!==false||receipt.catalog_metadata_only!==true||
      receipt.qualification!=="normal_pool_only"||receipt.paid_review!=="not_requested")) {
    throw new Error("Completion invariants disagree");
  }
  const settlements = receipt.settlements;
  if (settlements !== undefined && (!Array.isArray(settlements) || settlements.length !== receipt.cursor ||
      settlements.some((row, i) => !row || row.kind !== plan.entries[i]?.kind ||
        row.reference !== plan.entries[i]?.reference || !/^[a-f0-9]{64}$/.test(row.reference) ||
        !["admission","capture","catalog"].includes(row.stage) ||
        !["not_attempted","failed","zero","observed","unchanged","no_eligible_items"].includes(row.outcome)))) {
    throw new Error("Invalid per-feed settlement");
  }
  const pending = receipt.pendingSettlement;
  if (pending && (complete || pending.stage !== "catalog" || pending.kind !== plan.entries[receipt.cursor]?.kind ||
      pending.reference !== plan.entries[receipt.cursor]?.reference || !/^[a-f0-9]{64}$/.test(pending.reference))) {
    throw new Error("Invalid pending settlement");
  }
  return {
    ...(settlements ? { settlements: settlements.map(({kind,reference,stage,outcome})=>({kind,reference,stage,outcome})) } : {}),
    ...(pending && !reconciled ? { pendingSettlement: {kind:pending.kind,reference:pending.reference,stage:pending.stage} } : {}),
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
    if (out.state === "terminal_expired_reconciled") {
      console.error("Local receipt shape only; R2 authenticity is not verified.");
    }
    console.log(JSON.stringify(out));
  } catch {
    console.error("Manual collection receipt not verified");
    process.exitCode=1;
  }
}
