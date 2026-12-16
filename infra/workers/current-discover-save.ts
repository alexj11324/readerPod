import type { DiscoverEnv } from "./discover";
import { verifiedReadingBody, mountedReadingKey } from "./current-published-body";
import { readingRendition } from "./published-reading-rendition";
import { sha256HexSync } from "./markdown-content";
import { currentBodyReceiptPattern } from "./publication-body-receipt";
import { publicArticleUrl, publishedReading, READING_TTL } from "./public-reading";

const privateJSON = {"Cache-Control":"private, no-store",Vary:"Authorization"};
const linkKeyPattern=/^discover-link-[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;
const identifier=/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/;
const failure = (code: string, status: number) => Response.json({code}, {status,headers:privateJSON});

type Prepared = { kind:"ordinary" } | { kind:"licensed-recording" } | {
  kind:"verified-save"; body:string; signature:string;
};

/** A Worker proof is local to this exact bearer, idempotent command and body.
 * A plain forwarding secret or caller-chosen receipt field is never enough.
 */
export async function signDiscoverImportWitness(
  request: Request, body: string, secret: string, mode: "edge-discover-v1" | "edge-discover-read-v1",
) {
  const key = mode === "edge-discover-read-v1" ? new URL(request.url).pathname : request.headers.get("Idempotency-Key");
  const authorization = request.headers.get("Authorization");
  if (!secret || !authorization || !/^Bearer [^\s]+$/i.test(authorization) || !key || key.length > 128) return null;
  const seconds = String(Math.floor(Date.now() / 1000));
  const encoder = new TextEncoder();
  const signer = await crypto.subtle.importKey("raw",encoder.encode(secret),{name:"HMAC",hash:"SHA-256"},false,["sign"]);
  const fields=[authorization,key,body].map(sha256HexSync);
  const bytes=await crypto.subtle.sign("HMAC",signer,encoder.encode(["readerpod.import.witness.v1",mode,seconds,...fields].join("\n")));
  return [mode,seconds,Array.from(new Uint8Array(bytes), value=>value.toString(16).padStart(2,"0")).join("")].join(".");
}

export async function prepareCurrentDiscoverSave(
  request: Request, env: DiscoverEnv, verifiedOwner: string | undefined, parsed: Record<string, unknown>, secret: string,
): Promise<Prepared | Response> {
  const isLink=parsed.saved_via==="discover_link_v1";
  const key = request.headers.get("Idempotency-Key") ?? "";
  if ("discover_proof" in parsed || "save_mode" in parsed ||
      parsed.saved_via === "discover_verified_v1" || parsed.saved_via === "discover_verified_link_v1" ||
      isLink !== key.startsWith("discover-link-") || (isLink && !linkKeyPattern.test(key))) {
    return failure("invalid_discover_request",400);
  }
  if (parsed.from_discover !== true) {
    return "publication_version" in parsed || isLink ? failure("invalid_discover_request",400) : {kind:"ordinary"};
  }
  if (!verifiedOwner || !secret) return failure("discover_unavailable",409);
  const url = parsed.url, pin = parsed.publication_version;
  if (typeof url !== "string" || !url || url !== url.trim() ||
      (parsed.original_url != null && parsed.original_url !== url) ||
      "preextracted_content" in parsed || parsed.x_save_mode != null ||
      (parsed.saved_via !== "manual" && !isLink) ||
      (isLink && Object.keys(parsed).some(k=>!["url","from_discover","saved_via","publication_version"].includes(k)))) {
    return failure("invalid_discover_request",400);
  }
  if (pin === undefined && !isLink) {
    // A no-body podcast bookmark is separately admitted by Django. Do not
    // extract any supposedly written article on this unpinned branch.
    return {kind:"licensed-recording"};
  }
  if (typeof pin !== "string" || !currentBodyReceiptPattern.test(pin) || !publicArticleUrl(url)) {
    return failure("invalid_discover_request",400);
  }
  try {
    if (env.DISCOVER_AUTOMATIC_READING !== "true" || env.DISCOVER_PUBLIC_READING !== "true" || !env.CONTENT_BUCKET) {
      return failure("discover_sync_pending",409);
    }
    const snapshot = await publishedReading(env);
    if (!snapshot?.automated) return failure("discover_sync_pending",409);
    const object = await env.CONTENT_BUCKET.get(mountedReadingKey(url,snapshot));
    if (!object) return failure("discover_unavailable",409);
    const verified=await verifiedReadingBody(env,url,object,pin,undefined,{verifiedOwner,snapshot,captureSaveBinding:true});
    if (!verified) return failure("discover_unavailable",409);
    const {catalog_item_id,source_id,catalog_content_version,catalog_feed_sha256,article}=verified;
    const version=Number(catalog_content_version);
    if (!catalog_item_id || !source_id || !identifier.test(catalog_item_id) || !identifier.test(source_id) ||
        !Number.isSafeInteger(version) || version<=0 || !catalog_feed_sha256 ||
        !currentBodyReceiptPattern.test(catalog_feed_sha256)) return failure("discover_sync_pending",409);
    const rendition=readingRendition(article);
    const expires=Math.floor((object.uploaded.getTime()+READING_TTL)/1000);
    if (!rendition || expires<=Date.now()/1000) return failure("discover_unavailable",409);

    const body=JSON.stringify({
      ...parsed,
      saved_via:isLink ? "discover_verified_link_v1" : "discover_verified_v1",
      discover_proof:{
        version:2, url_hash:sha256HexSync(url), publication_version:pin,
        generation:sha256HexSync(JSON.stringify([object.key,object.version,object.etag])),
        catalog_item_id,source_id,catalog_feed_sha256,content_version:version,expires_at:expires,...rendition,
      },
    });
    const signature=await signDiscoverImportWitness(request,body,secret,"edge-discover-v1");
    return signature ? {kind:"verified-save",body,signature} : failure("discover_unavailable",409);
  } catch {
    return failure("discover_sync_pending",409);
  }
}
