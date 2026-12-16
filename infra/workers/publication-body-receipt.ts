import type { DiscoverCatalogArticle, DiscoverCatalogSnapshot } from "./discover";
import { sha256HexSync } from "./markdown-content";

type Published = Pick<DiscoverCatalogSnapshot, "automated" | "generated_at" | "run_completed_at">;
type ProvenRow = Pick<DiscoverCatalogArticle, "id" | "canonical_url" | "catalog_source_id" | "daily_feed_key">;
type BodyIdentity = Pick<R2Object, "key" | "version" | "etag" | "size" | "uploaded">;
const MAX_BYTES = 16 * 1024 * 1024;

function metadataField(value: unknown): value is string {
  return typeof value === "string" && /^[!-~]{1,256}$/.test(value);
}

export const currentBodyReceiptPattern = /^[a-f0-9]{64}$/;

/**
 * Condition for a verified current body; not authority to deliver it.
 * The caller has already proven publication membership, current source rights
 * and this exact R2 object using the ordinary policy. HEAD and GET with the
 * same object identity derive identical bytes; no data is stored or scanned.
 */
export function currentBodyReceipt(
  publication: Published, row: ProvenRow, expectedKey: string, object: BodyIdentity, verifiedOwner: string,
): string | null {
  if (!metadataField(verifiedOwner) || publication.automated !== true ||
      typeof publication.generated_at !== "string" || !Number.isFinite(Date.parse(publication.generated_at)) ||
      typeof publication.run_completed_at !== "string" || !Number.isFinite(Date.parse(publication.run_completed_at)) ||
      !metadataField(row.id) || typeof row.canonical_url !== "string" || !row.canonical_url ||
      (!metadataField(row.catalog_source_id) && !metadataField(row.daily_feed_key)) ||
      !metadataField(expectedKey) || object.key !== expectedKey ||
      !metadataField(object.version) || !metadataField(object.etag) ||
      typeof object.size !== "number" || !Number.isSafeInteger(object.size) || object.size <= 0 || object.size > MAX_BYTES ||
      !(object.uploaded instanceof Date) || !Number.isFinite(object.uploaded.getTime())) return null;
  return sha256HexSync(JSON.stringify([
    "readerpod-current-public-body-v1", verifiedOwner, publication.generated_at, publication.run_completed_at,
    row.id, row.canonical_url, row.catalog_source_id || "", row.daily_feed_key || "",
    expectedKey, object.version, object.etag, object.size, object.uploaded.getTime(),
  ]));
}
