import type { DiscoverCatalogSnapshot, DiscoverEnv } from "./discover";
import type { WebExtractResponse } from "./extract";
import { currentBodyReceipt, currentBodyReceiptPattern } from "./publication-body-receipt";
import { isAcceptedReading, isFreshProof, publicArticleUrl, publishedReading, readingKey, validPublicText } from "./public-reading";
import { bodyAuthority } from "./serving-authority";
import type { CurrentCatalogBinding } from "./reading-catalog";

// Exact current route, no remapping, publisher fallback, revision scans or I/O.
export const mountedReadingKey = (url: string, _snapshot: DiscoverCatalogSnapshot) => readingKey(url);

export interface VerifiedCurrentBody {
  publication_version: string;
  article: WebExtractResponse;
  catalog_item_id?: string;
  source_id?: string;
  // Reserved consumers may not assume a feed or content version when it
  // wasn't independently proven in the existing authority call.
  catalog_content_version?: string;
  catalog_feed_sha256?: string;
  guarded_reader_copy?: boolean;
}

/** Reuse the actual already-open stored object; no duplicate body request. */
export async function verifiedReadingBody(
  env: DiscoverEnv,
  url: string,
  object: R2ObjectBody,
  expected?: string,
  occurredAt?: string,
  sameRequest?: { verifiedOwner: string; snapshot?: DiscoverCatalogSnapshot; article?: WebExtractResponse; captureSaveBinding?: boolean },
): Promise<VerifiedCurrentBody | null> {
  if (env.DISCOVER_AUTOMATIC_READING !== "true" || env.DISCOVER_PUBLIC_READING !== "true" ||
      !env.CONTENT_BUCKET || !sameRequest?.verifiedOwner || !publicArticleUrl(url) ||
      (expected !== undefined && !currentBodyReceiptPattern.test(expected))) return null;
  const current = sameRequest?.snapshot ?? await publishedReading(env);
  if (!current?.automated || !isFreshProof(new Date(current.generated_at)) ||
      !isFreshProof(new Date(current.run_completed_at || ""))) return null;
  if (occurredAt !== undefined) {
    const observed = Date.parse(occurredAt);
    if (!Number.isFinite(observed) || observed > Date.now() + 300_000 ||
        !isFreshProof(new Date(current.generated_at), observed) ||
        !isFreshProof(new Date(current.run_completed_at || ""), observed)) return null;
  }

  // Never select a plausible alias or let the first of duplicate rows win.
  let exact: DiscoverCatalogSnapshot["items"][number] | undefined;
  for (const row of current.items) {
    if (row.canonical_url !== url) continue;
    if (exact) return null;
    exact = row;
  }
  if (!exact || !isAcceptedReading(exact) || !isFreshProof(object.uploaded)) return null;
  const condition = currentBodyReceipt(current, exact, mountedReadingKey(url, current), object, sameRequest.verifiedOwner);
  if (!condition || (expected !== undefined && expected !== condition)) return null;
  const article = sameRequest?.article ?? await object.json<WebExtractResponse>();
  if (!validPublicText(article, url)) return null;
  const captured = sameRequest.captureSaveBinding ? new Map<string, CurrentCatalogBinding>() : undefined;
  const authorized = await bodyAuthority(env, current, url, captured);
  if (authorized === null) throw new Error("reading_receipt_unavailable");
  if (!authorized) return null;
  const binding = captured?.get(url);
  return {
    publication_version: condition, article,
    ...(exact.catalog_source_id ? { catalog_item_id: exact.id, source_id: exact.catalog_source_id } : {}),
    ...(binding ? {
      catalog_content_version: String(binding.content_version),
      catalog_feed_sha256: binding.catalog_feed_sha256,
      guarded_reader_copy: binding.guarded_reader_copy,
    } : {}),
  };
}
