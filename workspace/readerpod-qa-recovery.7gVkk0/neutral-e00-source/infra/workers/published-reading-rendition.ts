// Existing pure rendition witness, without private snapshots or writers.
import type { WebExtractResponse } from "./extract";
import { sha256HexSync as sha } from "./markdown-content";

export function readingRendition(article:WebExtractResponse) {
  if (!article.markdown_body || !article.blocks?.length ||
      article.blocks.some(b=>!b.locator_id || !Number.isSafeInteger(b.position) || b.position<0)) return null;
  const hash=sha(article.markdown_body);
  if ((article.content_sha256 && hash!==article.content_sha256) ||
      (article.sidecar && hash!==article.sidecar.content_sha256)) return null;
  return {
    content_sha256:hash,
    rendition_sha256:sha(JSON.stringify([
      hash, article.sidecar ?? null, article.blocks.map(b=>[
        b.locator_id,b.position,b.block_type,b.level,b.plain_text,b.media_ref,b.rich_spans ?? [],
      ]),
    ])),
  };
}

