// Private receipt for the existing completed collection marker. These counts
// describe this acquisition/outbox, never publication, global fresh PG inserts,
// article rights, or a minimum amount of recommended content.
import type { PublicationIndexEvidence } from "./publication-index";

type Capture = { source: string; url: string };
export type SourceSettlement = {
  source: string;
  feedRef: string;
  publisher: string;
  disposition: "not_attempted" | "unavailable" | "invalid_feed" | "conditional_unchanged" |
    "verified_empty_feed" | "sampled" | "parsed";
  observed: readonly string[];
  rawEntries?: number;
  indexEvidence?: PublicationIndexEvidence;
  notAttempted?: "withdrawn" | "paused" | "policy_hold" | "unverified" | "budget_deferred" | "unknown";
};

export function sourceSettlementReceipt(
  settlements: readonly SourceSettlement[],
  captured: readonly Capture[] | null,
) {
  const capturedBySource = new Map<string, Set<string>>();
  for (const row of captured ?? []) {
    const set = capturedBySource.get(row.source) ?? new Set<string>();
    set.add(row.url);
    capturedBySource.set(row.source, set);
  }
  return settlements.map(({source,feedRef,publisher,disposition,observed,rawEntries,indexEvidence,notAttempted}) => {
    const keys = new Set(observed);
    const observedDistinct = disposition === "verified_empty_feed" || disposition === "sampled" || disposition === "parsed"
      ? keys.size : null;
    const capturedKeys = capturedBySource.get(source);
    const durableCapturedDistinct = captured === null ? null : [...keys].filter(url => capturedKeys?.has(url)).length;
    return {source,feedRef,publisher,disposition,observedDistinct,durableCapturedDistinct,rawEntries,indexEvidence,notAttempted};
  });
}


// Counts are total captured works per exact configured publisher identity.
// Per-source observed counts are not summed: adapters can report the same URL.
export function publisherCaptureReceipt(sources: ReturnType<typeof sourceSettlementReceipt>) {
  const grouped = new Map<string,{
    sources: number; durableCapturedDistinct: number | null; incompleteSourceObservations: number;
    dispositions: Partial<Record<SourceSettlement["disposition"], number>>;
  }>();
  for (const row of sources) {
    if (!row.publisher) continue;
    const result = grouped.get(row.publisher) ?? {
      sources:0,durableCapturedDistinct:0,incompleteSourceObservations:0,dispositions:{},
    };
    result.sources++;
    result.dispositions[row.disposition] = (result.dispositions[row.disposition] ?? 0) + 1;
    result.durableCapturedDistinct = result.durableCapturedDistinct === null || row.durableCapturedDistinct === null
      ? null : result.durableCapturedDistinct + row.durableCapturedDistinct;
    if (row.disposition !== "verified_empty_feed" &&
        (row.disposition !== "parsed" || row.rawEntries !== row.observedDistinct)) result.incompleteSourceObservations++;
    grouped.set(row.publisher,result);
  }
  return Array.from(grouped, ([publisher, data]) => ({
    publisher, ...data,
    // Explicitly differentiate zero committed captures with a fully observed
    // source set from missing/unmodified/failed observation. Both should be
    // reviewed for designated publishers, but only one proves settled zero.
    status: data.durableCapturedDistinct === null ? "intake_unconfirmed"
      : data.durableCapturedDistinct > 0 ? "captured"
      : data.incompleteSourceObservations ? "observation_incomplete" : "zero_captured",
  }));
}
