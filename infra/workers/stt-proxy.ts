import { isPrivateVisibilityZone, scheduleR2Write, sha256Hex } from "./r2-cache";

export interface SttProxyEnv {
  CONTENT_BUCKET?: R2Bucket;
}

export interface SttTranscribeRequestBody {
  audio_url?: string;
  language?: string | null;
  verbatim?: boolean;
  keyterms?: string[] | null;
  visibility_zone?: string;
  privacy_zone?: string;
}

export interface SttCachedSegment {
  start_ms: number;
  end_ms: number;
  text: string;
  speaker?: string | null;
}

export interface SttCachedTranscript {
  provider?: string;
  model?: string;
  routed_via?: string;
  text: string;
  language?: string | null;
  duration_seconds?: number | null;
  segments: SttCachedSegment[];
}

export type SttContainerForwarder = (request: Request) => Promise<Response>;

function isCacheableTranscript(value: unknown): value is SttCachedTranscript {
  if (!value || typeof value !== "object") {
    return false;
  }
  const obj = value as Record<string, unknown>;
  const hasSegments = Array.isArray(obj.segments) && obj.segments.length > 0;
  const hasText = typeof obj.text === "string" && obj.text.trim().length > 0;
  return hasSegments || hasText;
}

function normalizeTranscriptForCache(raw: Record<string, unknown>): SttCachedTranscript | null {
  const { type: _ignoredType, ...rest } = raw;
  void _ignoredType;
  if (!isCacheableTranscript(rest)) {
    return null;
  }
  return {
    ...rest,
    text: typeof rest.text === "string" ? rest.text : "",
    segments: Array.isArray(rest.segments) ? rest.segments : [],
  };
}

function buildCachedSseResponse(transcript: SttCachedTranscript): Response {
  const encoder = new TextEncoder();
  const segments = Array.isArray(transcript.segments) ? transcript.segments : [];
  const total = segments.length;

  const stream = new ReadableStream<Uint8Array>({
    start(controller) {
      for (let i = 0; i < total; i += 1) {
        const frame = JSON.stringify({
          type: "segment",
          index: i,
          total,
          segment: segments[i],
        });
        controller.enqueue(encoder.encode(`data: ${frame}\n\n`));
      }
      const doneFrame = JSON.stringify({
        type: "done",
        ...transcript,
      });
      controller.enqueue(encoder.encode(`data: ${doneFrame}\n\n`));
      controller.close();
    },
  });

  return new Response(stream, {
    status: 200,
    headers: {
      "Content-Type": "text/event-stream; charset=utf-8",
      "Cache-Control": "no-cache",
      "X-Accel-Buffering": "no",
      "X-ReaderPod-Cache": "HIT",
    },
  });
}

export async function handleCachedSttTranscribe(
  request: Request,
  env: SttProxyEnv,
  ctx: Pick<ExecutionContext, "waitUntil"> | undefined,
  forwardToContainer: SttContainerForwarder
): Promise<Response> {
  const rawBody = await request.text();
  let parsedBody: SttTranscribeRequestBody | null = null;
  try {
    parsedBody = JSON.parse(rawBody) as SttTranscribeRequestBody | null;
  } catch {
    parsedBody = null;
  }

  const audioUrl = typeof parsedBody?.audio_url === "string" ? parsedBody.audio_url.trim() : "";
  const language = typeof parsedBody?.language === "string" ? parsedBody.language.trim() : "";
  const verbatim = Boolean(parsedBody?.verbatim);
  const isPrivate = isPrivateVisibilityZone(parsedBody?.visibility_zone, parsedBody?.privacy_zone);
  const wantsSse = (request.headers.get("Accept") || "").toLowerCase().includes("text/event-stream");
  const bucket = env.CONTENT_BUCKET;

  let r2Key: string | null = null;
  if (bucket && audioUrl && !isPrivate) {
    const hash = await sha256Hex(`${audioUrl}|${language || ""}|${Boolean(verbatim)}`);
    r2Key = `cache/stt/v2/${hash}.json`;

    try {
      const cached = await bucket.get(r2Key);
      if (cached) {
        const cachedPayload = await cached.json<unknown>();
        if (isCacheableTranscript(cachedPayload)) {
          if (wantsSse) {
            return buildCachedSseResponse(cachedPayload);
          }
          return new Response(JSON.stringify(cachedPayload), {
            status: 200,
            headers: {
              "Content-Type": "application/json; charset=utf-8",
              "X-ReaderPod-Cache": "HIT",
            },
          });
        }
      }
    } catch {
      // Fall through to container transcription on R2 read/parse error
    }
  }

  const forwardHeaders = new Headers(request.headers);
  const reconstructedRequest = new Request(request.url, {
    method: request.method,
    headers: forwardHeaders,
    body: rawBody,
  });

  const upstream = await forwardToContainer(reconstructedRequest);
  const upstreamCacheControl = (upstream.headers.get("Cache-Control") || "").toLowerCase();
  const upstreamForbidsSharedCache =
    upstreamCacheControl.includes("private") || upstreamCacheControl.includes("no-store");
  const allowSharedCacheWrite = Boolean(bucket && r2Key && !isPrivate && !upstreamForbidsSharedCache);
  const outHeaders = new Headers(upstream.headers);
  outHeaders.set("X-ReaderPod-Cache", isPrivate ? "BYPASS" : "MISS");
  if (isPrivate) {
    outHeaders.set("Cache-Control", "private, no-store");
  }

  const upstreamContentType = (upstream.headers.get("Content-Type") || "").toLowerCase();

  // Streaming SSE pass-through with in-flight "done" event capture for R2 cache persistence
  if (upstream.status === 200 && upstreamContentType.includes("text/event-stream") && upstream.body) {
    outHeaders.set("Cache-Control", isPrivate ? "private, no-store" : "no-cache");
    outHeaders.set("X-Accel-Buffering", "no");

    const decoder = new TextDecoder("utf-8");
    let lineBuffer = "";
    let capturedDonePayload: SttCachedTranscript | null = null;

    const inspectLine = (line: string): void => {
      const trimmed = line.trim();
      if (!trimmed.startsWith("data:")) {
        return;
      }
      const dataStr = trimmed.slice(5).trim();
      if (!dataStr || dataStr === "[DONE]") {
        return;
      }
      try {
        const event = JSON.parse(dataStr) as Record<string, unknown>;
        if (event && event.type === "done") {
          const normalized = normalizeTranscriptForCache(event);
          if (normalized) {
            capturedDonePayload = normalized;
          }
        }
      } catch {
        // Ignore malformed or non-JSON SSE data frames
      }
    };

    const { readable, writable } = new TransformStream<Uint8Array, Uint8Array>({
      transform(chunk, controller) {
        controller.enqueue(chunk);
        lineBuffer += decoder.decode(chunk, { stream: true });
        const lines = lineBuffer.split(/\r?\n/);
        lineBuffer = lines.pop() ?? "";
        for (const line of lines) {
          inspectLine(line);
        }
      },
      async flush() {
        lineBuffer += decoder.decode();
        if (lineBuffer.trim()) {
          for (const line of lineBuffer.split(/\r?\n/)) {
            inspectLine(line);
          }
        }
        if (allowSharedCacheWrite && bucket && r2Key && capturedDonePayload) {
          await scheduleR2Write(
            ctx,
            bucket.put(r2Key, JSON.stringify(capturedDonePayload), {
              httpMetadata: { contentType: "application/json; charset=utf-8" },
              customMetadata: { cacheVersion: "v2", transport: "sse" },
            })
          );
        }
      },
    });

    const pipePromise = upstream.body.pipeTo(writable).catch(() => undefined);
    if (ctx && typeof ctx.waitUntil === "function") {
      ctx.waitUntil(pipePromise);
    }

    return new Response(readable, {
      status: 200,
      headers: outHeaders,
    });
  }

  // Synchronous JSON 200 OK response: cache in R2 and return
  if (upstream.status === 200 && upstreamContentType.includes("application/json")) {
    const responseText = await upstream.text();
    if (allowSharedCacheWrite && bucket && r2Key) {
      try {
        const parsed = JSON.parse(responseText) as Record<string, unknown>;
        const normalized = normalizeTranscriptForCache(parsed);
        if (normalized) {
          await scheduleR2Write(
            ctx,
            bucket.put(r2Key, JSON.stringify(normalized), {
              httpMetadata: { contentType: "application/json; charset=utf-8" },
              customMetadata: { cacheVersion: "v2", transport: "json" },
            })
          );
        }
      } catch {
        // Non-JSON or uncacheable response body; skip caching
      }
    }
    return new Response(responseText, {
      status: 200,
      headers: outHeaders,
    });
  }

  return new Response(upstream.body, {
    status: upstream.status,
    headers: outHeaders,
  });
}
