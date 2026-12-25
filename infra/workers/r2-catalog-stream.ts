/**
 * Streaming JSON array item scanner for large R2 catalog objects (`discover/catalog_v1.json`,
 * `discover/publication/v1/current.json`) inside 128 MB Cloudflare Worker isolates.
 *
 * Avoids materializing a full multi-megabyte JSON object graph in V8 heap when callers only
 * need matching items, author counts, or article digests.
 */

export interface StreamCatalogSnapshotOptions<TItem> {
  expectedKey?: string;
  verifyByteLength?: number;
  allowEarlyStop?: boolean;
  onItem: (item: TItem) => boolean | void | Promise<boolean | void>;
}

export interface StreamCatalogSnapshotResult<THeader> {
  header: THeader | null;
  totalItems: number;
  stoppedEarly: boolean;
  bytesRead: number;
}

type JsonContainer = "{" | "[";

/**
 * Streams a top-level `{ ..., "items": [ ... ], ... }` JSON object from an R2 `R2ObjectBody`
 * (or falls back cleanly to `object.json()` on mock test objects without `.body`).
 *
 * Every element object inside top-level `"items"` is parsed individually with `JSON.parse` and
 * discarded immediately after `onItem`, keeping peak heap bounded to a single item + tiny header.
 */
export async function streamCatalogSnapshot<
  TItem = Record<string, unknown>,
  THeader extends object = Record<string, unknown>,
>(
  object: R2ObjectBody,
  options: StreamCatalogSnapshotOptions<TItem>,
): Promise<StreamCatalogSnapshotResult<THeader>> {
  const { verifyByteLength, allowEarlyStop = false, onItem } = options;
  const body = (object as { body?: ReadableStream<Uint8Array> | null }).body;

  if (!body || typeof body.getReader !== "function") {
    const full = (await object.json()) as THeader & { items?: unknown };
    const rawItems = Array.isArray(full?.items) ? (full.items as TItem[]) : [];
    let totalItems = 0;
    let stoppedEarly = false;
    for (const item of rawItems) {
      totalItems += 1;
      const keepGoing = await onItem(item);
      if (keepGoing === false && allowEarlyStop) {
        stoppedEarly = true;
        break;
      }
    }
    const header: THeader =
      full && typeof full === "object" && Array.isArray(full.items)
        ? Object.assign({}, full, { items: [] })
        : full;
    return {
      header,
      totalItems,
      stoppedEarly,
      bytesRead: typeof object.size === "number" ? object.size : 0,
    };
  }

  const reader = body.getReader();
  const decoder = new TextDecoder("utf-8", { fatal: true });
  const shellChunks: string[] = [];
  const itemChunks: string[] = [];
  const keyChunks: string[] = [];
  const stack: JsonContainer[] = [];

  let bytesRead = 0;
  let inString = false;
  let escaped = false;
  let capturingRootKey = false;
  let lastRootKey: string | null = null;
  let pendingRootKey: string | null = null;
  let inItemsArray = false;
  let expectItemCommaOrEnd = false;
  let totalItems = 0;
  let stoppedEarly = false;

  const pushShellSlice = (src: string, start: number, end: number) => {
    if (end > start) shellChunks.push(src.slice(start, end));
  };
  const pushItemSlice = (src: string, start: number, end: number) => {
    if (end > start) itemChunks.push(src.slice(start, end));
  };

  const processTextChunk = async (text: string) => {
    let shellSliceStart = inItemsArray && stack.length >= 2 ? text.length : 0;
    let itemSliceStart = inItemsArray && stack.length >= 3 ? 0 : text.length;

    for (let i = 0; i < text.length; i += 1) {
      const ch = text[i];

      if (inString) {
        if (escaped) {
          escaped = false;
          continue;
        }
        if (ch === "\\") {
          escaped = true;
          continue;
        }
        if (ch === '"') {
          inString = false;
          if (capturingRootKey) {
            keyChunks.push(text.slice(shellSliceStart, i + 1));
            lastRootKey = JSON.parse(keyChunks.join("")) as string;
            keyChunks.length = 0;
            capturingRootKey = false;
          }
        }
        continue;
      }

      if (inItemsArray && stack.length === 2) {
        // Inside top-level "items": [ ... ] between items
        if (ch === " " || ch === "\t" || ch === "\n" || ch === "\r") {
          continue;
        }
        if (ch === ",") {
          if (!expectItemCommaOrEnd) throw new SyntaxError("Unexpected comma in catalog items array");
          expectItemCommaOrEnd = false;
          continue;
        }
        if (ch === "{") {
          if (expectItemCommaOrEnd) throw new SyntaxError("Expected comma between catalog items");
          stack.push("{");
          itemChunks.length = 0;
          itemSliceStart = i;
          continue;
        }
        if (ch === "]") {
          if (totalItems > 0 && !expectItemCommaOrEnd) {
            throw new SyntaxError("Trailing comma in catalog items array");
          }
          stack.pop();
          inItemsArray = false;
          pendingRootKey = null;
          expectItemCommaOrEnd = false;
          shellChunks.push("]");
          shellSliceStart = i + 1;
          continue;
        }
        throw new SyntaxError(`Unexpected token '${ch}' in catalog items array`);
      }

      if (ch === '"') {
        inString = true;
        if (stack.length === 1 && stack[0] === "{" && pendingRootKey === null) {
          capturingRootKey = true;
          keyChunks.length = 0;
          // Mark start right at quote for key capture after we also keep shell slice
          pushShellSlice(text, shellSliceStart, i);
          shellSliceStart = i;
        }
        continue;
      }

      if (ch === "{") {
        if (stack.length === 1 && pendingRootKey !== null) {
          pendingRootKey = null;
        }
        stack.push("{");
        continue;
      }

      if (ch === "}") {
        if (stack.pop() !== "{") throw new SyntaxError("Mismatched '}' in catalog JSON");
        if (inItemsArray && stack.length === 2) {
          pushItemSlice(text, itemSliceStart, i + 1);
          itemSliceStart = text.length;
          const itemStr = itemChunks.join("");
          itemChunks.length = 0;
          const parsed = JSON.parse(itemStr) as TItem;
          totalItems += 1;
          expectItemCommaOrEnd = true;
          const keepGoing = await onItem(parsed);
          if (keepGoing === false && allowEarlyStop) {
            stoppedEarly = true;
            return;
          }
        }
        continue;
      }

      if (ch === "[") {
        if (stack.length === 1 && stack[0] === "{" && pendingRootKey === "items") {
          pushShellSlice(text, shellSliceStart, i + 1);
          shellSliceStart = text.length;
          stack.push("[");
          inItemsArray = true;
          expectItemCommaOrEnd = false;
          pendingRootKey = null;
        } else {
          if (stack.length === 1 && pendingRootKey !== null) {
            pendingRootKey = null;
          }
          stack.push("[");
        }
        continue;
      }

      if (ch === "]") {
        if (stack.pop() !== "[") throw new SyntaxError("Mismatched ']' in catalog JSON");
        continue;
      }

      if (stack.length === 1 && stack[0] === "{") {
        if (ch === ":") {
          pendingRootKey = lastRootKey;
          lastRootKey = null;
        } else if (ch === ",") {
          pendingRootKey = null;
          lastRootKey = null;
        }
      }
    }

    if (capturingRootKey) {
      keyChunks.push(text.slice(shellSliceStart));
    }
    if (inItemsArray && stack.length >= 3) {
      pushItemSlice(text, itemSliceStart, text.length);
    } else if (!inItemsArray) {
      pushShellSlice(text, shellSliceStart, text.length);
    }
  };

  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      if (value !== undefined) {
        bytesRead += value.byteLength;
        const decoded = decoder.decode(value, { stream: true });
        if (decoded) {
          await processTextChunk(decoded);
          if (stoppedEarly) {
            await reader.cancel().catch(() => undefined);
            return {
              header: null,
              totalItems,
              stoppedEarly: true,
              bytesRead,
            };
          }
        }
      }
    }
    const trailing = decoder.decode();
    if (trailing) {
      await processTextChunk(trailing);
      if (stoppedEarly) {
        return {
          header: null,
          totalItems,
          stoppedEarly: true,
          bytesRead,
        };
      }
    }
  } catch (error) {
    await reader.cancel().catch(() => undefined);
    throw error;
  } finally {
    reader.releaseLock();
  }

  if (verifyByteLength !== undefined && bytesRead !== verifyByteLength) {
    throw new Error("invalid_catalog_object", { cause: "bytes" });
  }
  if (inString || stack.length !== 0 || inItemsArray) {
    throw new SyntaxError("Unexpected end of catalog JSON stream");
  }
  const header = JSON.parse(shellChunks.join("")) as THeader;
  return { header, totalItems, stoppedEarly: false, bytesRead };
}
