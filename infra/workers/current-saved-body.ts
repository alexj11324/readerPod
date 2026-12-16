import type { DiscoverEnv } from "./discover";
import { mountedReadingKey, verifiedReadingBody } from "./current-published-body";
import { currentBodyReceiptPattern } from "./publication-body-receipt";
import { readingRendition } from "./published-reading-rendition";
import { sha256HexSync } from "./markdown-content";
import { isFreshProof, publicArticleUrl, publishedReading } from "./public-reading";

const id="[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}";
const contentPath=new RegExp("^/v1/library/items/("+id+")/content$");
const uuid=new RegExp("^"+id+"$");
const cache={"Cache-Control":"private, no-store",Vary:"Authorization"};
const fail=(status:404|503)=>Response.json({
  code:status===404?"content_not_ready":"content_verification_pending",
}, {status,headers:cache});

export function isCurrentSavedBodyPath(request: Request) {
  return request.method === "GET" && request.headers.get("X-ReaderPod-Saved-Copy")==="check" &&
    contentPath.test(new URL(request.url).pathname);
}

interface Binding {
  canonical_url:string;
  article_id:string;
  library_item_id:string;
  version:number;
  content_version:number;
  rendition_sha256:string;
  content_sha256:string;
  catalog_item_id:string;
  source_id:string;
  catalog_feed_sha256:string;
  url_hash:string;
  detected_language:string;
}

/** Explicit reader open only. No per-item shelf reads and no stored renewal. */
export async function resolveCurrentSavedBody(
  env: DiscoverEnv, request: Request, upstream: Response, verifiedOwner: string,
): Promise<Response> {
  const url = new URL(request.url), item = contentPath.exec(url.pathname)?.[1];
  if (!item) return fail(404);
  if (upstream.headers.get("X-ReaderPod-Saved-Body")!=="v1") {
    if (upstream.status===401 || upstream.status===403) return fail(503);
    return upstream.status===404 || upstream.status===410 ? fail(404) : fail(503);
  }
  const visibility = upstream.headers.get("Cache-Control")?.toLowerCase() || "";
  if (upstream.status!==409 || !visibility.includes("private") || !visibility.includes("no-store") ||
      !verifiedOwner || !env.CONTENT_BUCKET) return fail(404);
  try {
    const {discover_binding:b}=await upstream.json() as {discover_binding?:Binding};
    if (!b || b.version!==2 || b.library_item_id!==item || !uuid.test(b.article_id) ||
        !uuid.test(b.catalog_item_id) || !uuid.test(b.source_id) ||
        !Number.isSafeInteger(b.content_version) || b.content_version<=0 ||
        typeof b.canonical_url!=="string" || !publicArticleUrl(b.canonical_url) ||
        b.url_hash!==sha256HexSync(b.canonical_url) ||
        ![b.catalog_feed_sha256,b.content_sha256,b.rendition_sha256].every(v=>
          typeof v==="string" && currentBodyReceiptPattern.test(v))) return fail(404);
    const snapshot=await publishedReading(env);
    if (!snapshot?.automated || !isFreshProof(new Date(snapshot.generated_at)) ||
        !isFreshProof(new Date(snapshot.run_completed_at || ""))) return fail(503);
    const object=await env.CONTENT_BUCKET.get(mountedReadingKey(b.canonical_url,snapshot));
    if (!object) return fail(404);
    const verified=await verifiedReadingBody(env,b.canonical_url,object,undefined,undefined,{
      verifiedOwner,snapshot,captureSaveBinding:true,
    });
    if (!verified || verified.guarded_reader_copy!==true || verified.catalog_item_id!==b.catalog_item_id || verified.source_id!==b.source_id ||
        Number(verified.catalog_content_version)!==b.content_version ||
        verified.catalog_feed_sha256!==b.catalog_feed_sha256) return fail(404);
    const article=verified.article, rendition=readingRendition(article);
    if (!rendition || rendition.content_sha256!==b.content_sha256 ||
        rendition.rendition_sha256!==b.rendition_sha256) return fail(404);
    const format=(url.searchParams.get("format")||request.headers.get("X-ReaderPod-Content-Format")||"").trim().toLowerCase();
    const markdown=["","markdown","markdown_v1"].includes(format);
    return Response.json({
      schema_version:1,article_id:b.article_id,content_version:b.content_version,
      detected_language:b.detected_language,
      transcript:null,transcript_status:"unavailable",generation_allowed:false,allowed_stt_model_keys:[],
      blocks:article.blocks.map(({locator_id,position,block_type,level,plain_text,media_ref,rich_spans})=>({
        locator_id,position,block_type,level,plain_text,media_ref,rich_spans:rich_spans||[],
      })),
      content_format:markdown?"markdown_v1":null,
      markdown_body:markdown?article.markdown_body:null,
      content_sha256:markdown?rendition.content_sha256:null,
      sidecar:markdown?article.sidecar??null:null,
    },{headers:{...cache,"X-ReaderPod-Saved-Copy":"verified",
      "X-ReaderPod-Discover-Edition":verified.publication_version}});
  } catch {
    return fail(503);
  }
}
