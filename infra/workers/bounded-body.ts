// Keep transport limits in bytes. Format-specific consumers own decoding and
// decide whether a partial response can be used. This reader always cancels
// the remaining stream, including on timeout.
export async function readBoundedBytes(resp: Response, maxBytes: number, timeoutMs: number): Promise<Uint8Array> {
  if (!resp.body) {
    const text = await resp.text();
    return new TextEncoder().encode(text).subarray(0, maxBytes);
  }
  const reader = resp.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  const deadline = Date.now() + Math.max(1, timeoutMs);
  try {
    while (total < maxBytes) {
      const remainingMs = deadline - Date.now();
      if (remainingMs <= 0) {
        throw new Error("body_timeout");
      }
      let timer: ReturnType<typeof setTimeout> | null = null;
      const readPromise = reader.read();
      readPromise.catch(() => {});
      const timeoutPromise = new Promise<never>((_resolve, reject) => {
        timer = setTimeout(() => reject(new Error("body_timeout")), remainingMs);
      });
      let readResult: ReadableStreamReadResult<Uint8Array>;
      try {
        readResult = await Promise.race([readPromise, timeoutPromise]);
      } finally {
        if (timer) clearTimeout(timer);
      }
      const { done, value } = readResult;
      if (done || !value) break;
      const remaining = maxBytes - total;
      if (value.byteLength > remaining) {
        chunks.push(value.subarray(0, remaining));
        total += remaining;
        break;
      }
      chunks.push(value);
      total += value.byteLength;
    }
  } finally {
    reader.cancel().catch(() => {});
  }
  const merged = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    merged.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return merged;
}
