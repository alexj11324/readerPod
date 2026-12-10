import {
  admitEdgeVertexCall,
  isEdgeCostKillSwitchActive,
  type CostGuardEnv,
} from "./cost-budget-guard";
import { edgeAIGatewayMetadata } from "./ai/gateway-metadata";
import { scheduleR2Write } from "./r2-cache";

export interface FolioStreamEnv extends CostGuardEnv {
  CF_ACCOUNT_ID?: string;
  CF_AIG_GATEWAY_ID?: string;
  CF_VERTEX_PROJECT_ID?: string;
  CF_VERTEX_REGION?: string;
  CF_VERTEX_HEDGE_REGION?: string;
  TRANSLATION_HEDGE_DELAY_MS?: string;
  FOLIO_HEDGE_DELAY_MS?: string;
  CF_AIG_TOKEN?: string;
  CONTENT_BUCKET?: R2Bucket;
}

export interface FolioStreamCitation {
  locator_id: string;
  quoted_text?: string;
}

export interface FolioStreamGroundingSource {
  title: string;
  url: string;
}

export interface FolioSummaryCacheHit {
  provider_model?: string;
  answer_markdown: string;
  citations?: FolioStreamCitation[];
}

export interface FolioSseStreamParams {
  env: FolioStreamEnv;
  ctx?: Pick<ExecutionContext, "waitUntil">;
  isSummaryMode: boolean;
  systemInstruction: string;
  fallbackSystemInstruction?: string;
  userPrompt: string;
  enableGoogleSearch: boolean;
  vertexModel: string;
  blockTextById: Map<string, string>;
  validIds: Set<string>;
  locatorAliases?: ReadonlyMap<string, string>;
  summaryCacheHit?: FolioSummaryCacheHit | null;
  summaryCacheKey?: string | null;
  extractInlineLocatorCitations: (
    markdown: string,
    blockTextById: Map<string, string>,
    locatorAliases?: ReadonlyMap<string, string>
  ) => { cleanedMarkdown: string; citations: Array<{ locator_id: string; quoted_text: string }> };
  extractSuggestedFollowUps: (markdown: string) => {
    cleanedMarkdown: string;
    followUps: string[];
  };
}

interface VertexSseChunk {
  candidates?: Array<{
    content?: {
      parts?: Array<{
        text?: string;
        thought?: boolean;
      }>;
    };
    groundingMetadata?: {
      webSearchQueries?: string[];
      groundingChunks?: Array<{
        web?: {
          uri?: string;
          title?: string;
        };
      }>;
    };
  }>;
}

const MAX_MARKER_HOLDBACK_CHARS = 36;
const DELTA_THROTTLE_MS = 40;
const MAX_GROUNDING_SOURCES = 6;
const FOLLOW_UPS_TOKEN = "FOLLOW_UPS";

function sseLine(payload: Record<string, unknown>): string {
  return `data: ${JSON.stringify(payload)}\n\n`;
}

/**
 * Computes the length of any trailing partial `<<<FOLLOW_UPS>>>` or `[[locator_id]]` marker
 * prefix within the last `MAX_MARKER_HOLDBACK_CHARS` characters so raw control tags never flash
 * during incremental SSE streaming.
 */
function trailingPartialMarkerHoldbackLength(text: string): number {
  const tail = text.slice(-MAX_MARKER_HOLDBACK_CHARS);
  if (!tail) return 0;

  let holdback = 0;

  // 1. Check trailing partial `<<<FOLLOW_UPS>>>` prefix (case-insensitive, optional inner spaces)
  for (let i = 0; i < tail.length; i += 1) {
    if (tail[i] !== "<") continue;
    const sub = tail.slice(i);
    if (sub === "<" || sub === "<<") {
      holdback = Math.max(holdback, sub.length);
      break;
    }
    if (sub.startsWith("<<<")) {
      const afterOpen = sub.slice(3).replace(/^[ \t]*/, "");
      if (
        afterOpen.length === 0 ||
        FOLLOW_UPS_TOKEN.startsWith(afterOpen.toUpperCase()) ||
        /^FOLLOW_UPS[ \t]*>{0,2}$/i.test(afterOpen)
      ) {
        holdback = Math.max(holdback, sub.length);
        break;
      }
    }
  }

  // 2. Check trailing partial `[[locator_id]]` prefix (single `[`, or `[[` + locator chars + optional `]`)
  const locatorTailMatch = /(?:\[\[[A-Za-z0-9_:-]*\]?|\[)$/.exec(tail);
  if (locatorTailMatch && locatorTailMatch[0].length <= MAX_MARKER_HOLDBACK_CHARS) {
    holdback = Math.max(holdback, locatorTailMatch[0].length);
  }

  return Math.min(holdback, MAX_MARKER_HOLDBACK_CHARS);
}

/**
 * Produces the clean, user-visible Markdown prefix from raw accumulated model text:
 * - Stops at the start of `<<<FOLLOW_UPS>>>`
 * - Holds back trailing partial `<<<...` and `[[...` markers (up to 36 chars)
 * - Strips completed inline `[[locator_id]]` tags and collapses extra horizontal spacing
 */
export function computeStreamableMarkdown(rawText: string): {
  safeMarkdown: string;
  inFollowUps: boolean;
} {
  const followUpsMatch = /<<<\s*FOLLOW_UPS\s*>>>/i.exec(rawText);
  let visibleRaw: string;
  let inFollowUps = false;

  if (followUpsMatch) {
    inFollowUps = true;
    visibleRaw = rawText.slice(0, followUpsMatch.index);
  } else {
    const holdback = trailingPartialMarkerHoldbackLength(rawText);
    visibleRaw = holdback > 0 ? rawText.slice(0, rawText.length - holdback) : rawText;
  }

  const safeMarkdown = visibleRaw
    .replace(/[ \t]*\[\[[A-Za-z0-9_:,;\s-]+\]\](?=[，。！？；：、.,!?;:])/g, "")
    .replace(/\[\[[A-Za-z0-9_:,;\s-]+\]\]/g, "")
    .replace(
      /[ \t]*(?:\[|\(|`)\s*(?:blk|seg)_v\d+_[A-Za-z0-9_]+(?:\s*[,;、]\s*(?:blk|seg)_v\d+_[A-Za-z0-9_]+)*\s*(?:\]|\)|`)(?=[，。！？；：、.,!?;:])/gi,
      ""
    )
    .replace(
      /(?:\[|\(|`)\s*(?:blk|seg)_v\d+_[A-Za-z0-9_]+(?:\s*[,;、]\s*(?:blk|seg)_v\d+_[A-Za-z0-9_]+)*\s*(?:\]|\)|`)/gi,
      ""
    )
    .replace(/\b(?:blk|seg)_v\d+_[A-Za-z0-9_]+\b/gi, "")
    .replace(/[ \t]{2,}/g, " ")
    .replace(/\n{3,}/g, "\n\n")
    .trim();

  return { safeMarkdown, inFollowUps };
}

const DEFAULT_FOLIO_HEDGE_DELAY_MS = 2_500;
const FOLIO_HEDGE_MAX_ATTEMPTS = 3;
const FOLIO_ATTEMPT_FIRST_CHUNK_TIMEOUT_MS = 22_000;

function sanitizeVertexRegion(region?: string): string {
  const cleaned = (region || "").trim().toLowerCase();
  return /^[a-z0-9-]+$/.test(cleaned) ? cleaned : "";
}

interface HedgedFolioStreamWinner {
  reader: ReadableStreamDefaultReader<Uint8Array>;
  firstChunk: Uint8Array;
  attemptsLaunched: number;
  winnerAttempt: number;
  winnerRegion: string;
  abortWinner: () => void;
}

async function openVertexFolioStream(
  env: FolioStreamEnv,
  params: {
    vertexModel: string;
    region: string;
    systemInstruction: string;
    userPrompt: string;
    temperature: number;
    enableGoogleSearch: boolean;
    signal: AbortSignal;
    isSummaryMode: boolean;
  }
): Promise<Response> {
  const accountId = env.CF_ACCOUNT_ID || "d8f6630c7869111a5139bc5ed4d24ace";
  const gatewayId = env.CF_AIG_GATEWAY_ID || "readerpod-ai-gateway";
  const projectId = env.CF_VERTEX_PROJECT_ID || "crucial-robot-487704-q4";
  const region = params.region || sanitizeVertexRegion(env.CF_VERTEX_REGION) || "global";
  const token = env.CF_AIG_TOKEN || "";
  if (!token) {
    throw new Error("CF_AIG_TOKEN is not configured");
  }

  const endpoint = `https://gateway.ai.cloudflare.com/v1/${accountId}/${gatewayId}/google-vertex-ai/v1/projects/${projectId}/locations/${region}/publishers/google/models/${params.vertexModel}:streamGenerateContent?alt=sse`;

  // Gate D live Edge budget & kill-switch admission BEFORE outbound Vertex fetch
  const action = params.isSummaryMode ? "folio:summary_sse_stream" : "folio:answer_question_sse_stream";
  const trigger = params.isSummaryMode ? "user_tap_summary" : "user_tap_folio";
  const admission = admitEdgeVertexCall(env, {
    action,
    promptChars: params.systemInstruction.length + params.userPrompt.length,
    endpoint,
    trigger,
  });

  const requestBody: Record<string, unknown> = {
    systemInstruction: { parts: [{ text: params.systemInstruction }] },
    contents: [{ role: "user", parts: [{ text: params.userPrompt }] }],
    generationConfig: {
      temperature: params.temperature,
      thinkingConfig: { thinkingLevel: "LOW" },
    },
  };
  if (params.enableGoogleSearch) {
    requestBody.tools = [{ googleSearch: {} }];
  }

  let resp: Response;
  try {
    resp = await fetch(endpoint, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Accept: "text/event-stream",
        "cf-aig-authorization": `Bearer ${token}`,
        "cf-aig-skip-cache": "true",
        "cf-aig-metadata": edgeAIGatewayMetadata(action, trigger),
      },
      body: JSON.stringify(requestBody),
      signal: params.signal,
    });
  } catch (err) {
    admission.guard.reconcile(admission.reservation.reservationId, {
      succeeded: false,
      cancelled: true,
      reason: "vertex_stream_fetch_error",
    });
    throw err;
  }

  if (!resp.ok) {
    admission.guard.reconcile(admission.reservation.reservationId, {
      succeeded: false,
      cancelled: true,
      reason: `vertex_stream_http_${resp.status}`,
    });
    const errText = await resp.text().catch(() => "");
    throw new Error(`Vertex AI stream (${region}) HTTP ${resp.status}: ${errText.slice(0, 300)}`);
  }
  if (!resp.body) {
    admission.guard.reconcile(admission.reservation.reservationId, {
      succeeded: false,
      cancelled: true,
      reason: "vertex_stream_empty_body",
    });
    throw new Error(`Vertex AI stream (${region}) returned empty response body`);
  }
  admission.guard.reconcile(admission.reservation.reservationId, {
    succeeded: true,
    reason: "vertex_stream_admitted",
  });
  return resp;
}

/**
 * Same-model cross-pool hedged SSE opener for Folio Q&A & Summary (`global -> us -> global`).
 * Rescues stalled Vertex `locations/global` replicas that return HTTP 200 and sit silent with
 * 0 bytes, with zero overhead when Attempt 1 delivers its first chunk within `firstHedgeMs`.
 */
async function openHedgedVertexFolioStream(
  env: FolioStreamEnv,
  params: {
    vertexModel: string;
    systemInstruction: string;
    userPrompt: string;
    temperature: number;
    enableGoogleSearch: boolean;
    signal?: AbortSignal;
    isSummaryMode: boolean;
  }
): Promise<HedgedFolioStreamWinner> {
  const primaryRegion = sanitizeVertexRegion(env.CF_VERTEX_REGION) || "global";
  const defaultHedgeRegion = primaryRegion === "global" ? "us" : "global";
  const hedgeRegion = sanitizeVertexRegion(env.CF_VERTEX_HEDGE_REGION) || defaultHedgeRegion;
  const attemptRegions = [primaryRegion, hedgeRegion, primaryRegion];
  const maxAttempts = Math.min(FOLIO_HEDGE_MAX_ATTEMPTS, attemptRegions.length);

  const configuredDelay = Number(env.FOLIO_HEDGE_DELAY_MS ?? env.TRANSLATION_HEDGE_DELAY_MS);
  const firstHedgeMs =
    Number.isFinite(configuredDelay) && configuredDelay >= 10 && configuredDelay <= 15_000
      ? Math.round(configuredDelay)
      : DEFAULT_FOLIO_HEDGE_DELAY_MS;
  const hedgeScheduleMs = [firstHedgeMs, Math.round(firstHedgeMs * 2.2)];

  return new Promise<HedgedFolioStreamWinner>((resolve, reject) => {
    if (params.signal?.aborted) {
      reject(new Error("Client aborted before stream start"));
      return;
    }

    let settled = false;
    let nextLaunchIdx = 0;
    let attemptsLaunched = 0;
    let failedAttempts = 0;
    let lastError: unknown = new Error("Vertex AI stream failed");

    const controllers: Array<AbortController | undefined> = [];
    const readers: Array<ReadableStreamDefaultReader<Uint8Array> | undefined> = [];
    const hedgeTimers: Array<ReturnType<typeof setTimeout> | undefined> = [];
    const attemptTimeoutTimers: Array<ReturnType<typeof setTimeout> | undefined> = [];

    const clearAllTimers = () => {
      for (let i = 0; i < hedgeTimers.length; i += 1) {
        if (hedgeTimers[i] !== undefined) {
          clearTimeout(hedgeTimers[i]);
          hedgeTimers[i] = undefined;
        }
      }
      for (let i = 0; i < attemptTimeoutTimers.length; i += 1) {
        if (attemptTimeoutTimers[i] !== undefined) {
          clearTimeout(attemptTimeoutTimers[i]);
          attemptTimeoutTimers[i] = undefined;
        }
      }
    };

    const abortAllExcept = (winnerIdx: number) => {
      for (let i = 0; i < controllers.length; i += 1) {
        if (i === winnerIdx) continue;
        if (attemptTimeoutTimers[i] !== undefined) {
          clearTimeout(attemptTimeoutTimers[i]);
          attemptTimeoutTimers[i] = undefined;
        }
        try {
          controllers[i]?.abort();
        } catch {
          // Ignore abort errors
        }
        const loserReader = readers[i];
        if (loserReader) {
          readers[i] = undefined;
          loserReader.cancel().catch(() => {});
        }
      }
    };

    const onClientAbort = () => {
      if (settled) return;
      settled = true;
      clearAllTimers();
      abortAllExcept(-1);
      reject(new Error("Client aborted"));
    };
    params.signal?.addEventListener("abort", onClientAbort, { once: true });

    const launchNext = () => {
      if (settled || params.signal?.aborted || nextLaunchIdx >= maxAttempts) {
        return;
      }
      const attemptIdx = nextLaunchIdx;
      const attemptRegion = attemptRegions[attemptIdx] || primaryRegion;
      nextLaunchIdx += 1;
      attemptsLaunched += 1;

      if (attemptIdx > 0 && hedgeTimers[attemptIdx - 1] !== undefined) {
        clearTimeout(hedgeTimers[attemptIdx - 1]);
        hedgeTimers[attemptIdx - 1] = undefined;
      }

      const ctrl = new AbortController();
      controllers[attemptIdx] = ctrl;
      attemptTimeoutTimers[attemptIdx] = setTimeout(() => {
        attemptTimeoutTimers[attemptIdx] = undefined;
        try {
          ctrl.abort();
        } catch {
          // Ignore abort errors
        }
      }, FOLIO_ATTEMPT_FIRST_CHUNK_TIMEOUT_MS);

      void (async () => {
        let localReader: ReadableStreamDefaultReader<Uint8Array> | undefined;
        try {
          const resp = await openVertexFolioStream(env, {
            vertexModel: params.vertexModel,
            region: attemptRegion,
            systemInstruction: params.systemInstruction,
            userPrompt: params.userPrompt,
            temperature: params.temperature,
            enableGoogleSearch: params.enableGoogleSearch,
            signal: ctrl.signal,
            isSummaryMode: params.isSummaryMode,
          });
          localReader = resp.body!.getReader();
          readers[attemptIdx] = localReader;

          let firstChunk: Uint8Array | null = null;
          while (!settled && !ctrl.signal.aborted) {
            const { done, value } = await localReader.read();
            if (done) break;
            if (value && value.byteLength > 0) {
              firstChunk = value;
              break;
            }
          }

          if (attemptTimeoutTimers[attemptIdx] !== undefined) {
            clearTimeout(attemptTimeoutTimers[attemptIdx]);
            attemptTimeoutTimers[attemptIdx] = undefined;
          }

          if (!firstChunk) {
            throw new Error(`Vertex AI stream (${attemptRegion}) closed before emitting first chunk`);
          }

          if (settled || params.signal?.aborted) {
            ctrl.abort();
            localReader.cancel().catch(() => {});
            return;
          }

          settled = true;
          clearAllTimers();
          params.signal?.removeEventListener("abort", onClientAbort);
          abortAllExcept(attemptIdx);
          resolve({
            reader: localReader,
            firstChunk,
            attemptsLaunched,
            winnerAttempt: attemptIdx + 1,
            winnerRegion: attemptRegion,
            abortWinner: () => {
              try {
                ctrl.abort();
              } catch {
                // Ignore abort errors
              }
            },
          });
        } catch (err) {
          if (attemptTimeoutTimers[attemptIdx] !== undefined) {
            clearTimeout(attemptTimeoutTimers[attemptIdx]);
            attemptTimeoutTimers[attemptIdx] = undefined;
          }
          if (localReader && readers[attemptIdx] === localReader) {
            readers[attemptIdx] = undefined;
            localReader.cancel().catch(() => {});
          }
          if (settled) return;
          failedAttempts += 1;
          lastError = err;
          if (nextLaunchIdx < maxAttempts) {
            launchNext();
          } else if (failedAttempts >= attemptsLaunched) {
            settled = true;
            clearAllTimers();
            params.signal?.removeEventListener("abort", onClientAbort);
            reject(lastError);
          }
        }
      })();
    };

    launchNext();
    for (let h = 0; h < hedgeScheduleMs.length && h + 1 < maxAttempts; h += 1) {
      hedgeTimers[h] = setTimeout(() => {
        hedgeTimers[h] = undefined;
        launchNext();
      }, hedgeScheduleMs[h]);
    }
  });
}

export function handleFolioSseStream(params: FolioSseStreamParams): Response {
  const {
    env,
    ctx,
    isSummaryMode,
    systemInstruction,
    fallbackSystemInstruction,
    userPrompt,
    enableGoogleSearch,
    vertexModel,
    blockTextById,
    validIds,
    locatorAliases,
    summaryCacheHit,
    summaryCacheKey,
    extractInlineLocatorCitations,
    extractSuggestedFollowUps,
  } = params;

  const encoder = new TextEncoder();
  const defaultProviderModel = `google-vertex-ai/${vertexModel}`;

  const resolveCanonicalLocator = (id: string): string => locatorAliases?.get(id) ?? id;

  // Fast-path R2 cache HIT for Summary mode
  if (summaryCacheHit && summaryCacheHit.answer_markdown.trim()) {
    const cachedAnswer = summaryCacheHit.answer_markdown;
    const providerModel = summaryCacheHit.provider_model || defaultProviderModel;
    const cachedCitations = (summaryCacheHit.citations || [])
      .map((c) => ({ ...c, locator_id: resolveCanonicalLocator(c.locator_id) }))
      .filter((c) => validIds.has(c.locator_id));
    const body =
      sseLine({
        type: "delta",
        delta: cachedAnswer,
        markdown: cachedAnswer,
      }) +
      sseLine({
        type: "done",
        mode: "summary",
        provider_model: providerModel,
        answer_markdown: cachedAnswer,
        citations: cachedCitations,
        grounding_used: false,
        grounding_sources: [],
        cached: true,
      });

    return new Response(encoder.encode(body), {
      status: 200,
      headers: {
        "Content-Type": "text/event-stream; charset=utf-8",
        "Cache-Control": "no-cache, no-transform",
        "X-Accel-Buffering": "no",
        "X-ReaderPod-Cache": "HIT",
        "X-ReaderPod-Cost-MicroUSD": "0",
      },
    });
  }

  if (isEdgeCostKillSwitchActive(env)) {
    return Response.json(
      {
        code: "KILL_SWITCH_ACTIVE",
        message: "Edge cost kill-switch active for Folio streaming.",
      },
      { status: 503 }
    );
  }

  let closed = false;
  const upstreamAbort = new AbortController();

  const stream = new ReadableStream<Uint8Array>({
    async start(controller) {
      const safeEnqueue = (chunk: string) => {
        if (closed) return;
        try {
          controller.enqueue(encoder.encode(chunk));
        } catch {
          closed = true;
        }
      };

      const safeClose = () => {
        if (closed) return;
        closed = true;
        try {
          controller.close();
        } catch {
          // Stream already closed by consumer
        }
      };

      let rawText = "";
      let emittedMarkdown = "";
      let lastDeltaAt = 0;
      let stoppedDeltasForFollowUps = false;
      let streamAttemptsLaunched = 1;
      let streamWinnerAttempt = 1;
      let streamWinnerRegion = sanitizeVertexRegion(env.CF_VERTEX_REGION) || "global";
      const groundingQueries: string[] = [];
      const seenQueries = new Set<string>();
      const groundingSources: FolioStreamGroundingSource[] = [];
      const seenUrls = new Set<string>();

      const emitDeltaIfNeeded = (force: boolean) => {
        if (closed || stoppedDeltasForFollowUps) return;
        const { safeMarkdown, inFollowUps } = computeStreamableMarkdown(rawText);

        if (safeMarkdown.length > 0 && safeMarkdown !== emittedMarkdown) {
          const now = Date.now();
          const shouldEmit =
            force ||
            inFollowUps ||
            emittedMarkdown.length === 0 ||
            now - lastDeltaAt >= DELTA_THROTTLE_MS;

          if (shouldEmit) {
            let delta = "";
            if (safeMarkdown.startsWith(emittedMarkdown)) {
              delta = safeMarkdown.slice(emittedMarkdown.length);
            } else if (emittedMarkdown.length === 0) {
              delta = safeMarkdown;
            }
            if (delta.length > 0 || safeMarkdown !== emittedMarkdown) {
              emittedMarkdown = safeMarkdown;
              lastDeltaAt = now;
              safeEnqueue(
                sseLine({
                  type: "delta",
                  delta,
                  markdown: safeMarkdown,
                })
              );
            }
          }
        }

        if (inFollowUps) {
          stoppedDeltasForFollowUps = true;
        }
      };

      const runUpstreamAttempt = async (useSearch: boolean, instruction: string): Promise<void> => {
        const winner = await openHedgedVertexFolioStream(env, {
          vertexModel,
          systemInstruction: instruction,
          userPrompt,
          temperature: isSummaryMode ? 0.15 : 0.25,
          enableGoogleSearch: useSearch,
          signal: upstreamAbort.signal,
          isSummaryMode,
        });
        streamAttemptsLaunched = winner.attemptsLaunched;
        streamWinnerAttempt = winner.winnerAttempt;
        streamWinnerRegion = winner.winnerRegion;

        const onWinnerAbort = () => winner.abortWinner();
        upstreamAbort.signal.addEventListener("abort", onWinnerAbort, { once: true });

        const reader = winner.reader;
        const decoder = new TextDecoder();
        let sseBuf = "";

        const processFrame = (frame: string) => {
          const lines = frame.split(/\r?\n/);
          const dataLines: string[] = [];
          for (const line of lines) {
            if (line.startsWith("data:")) {
              dataLines.push(line.slice(5).trim());
            }
          }
          if (dataLines.length === 0) return;
          const jsonStr = dataLines.join("\n");
          if (!jsonStr || jsonStr === "[DONE]") return;

          try {
            const parsed = JSON.parse(jsonStr) as VertexSseChunk;
            const candidate = parsed.candidates?.[0];
            if (!candidate) return;

            const gm = candidate.groundingMetadata;
            if (gm) {
              if (Array.isArray(gm.webSearchQueries)) {
                for (const rawQuery of gm.webSearchQueries) {
                  const q = (rawQuery || "").trim();
                  if (q && !seenQueries.has(q)) {
                    seenQueries.add(q);
                    groundingQueries.push(q);
                  }
                }
              }
              if (Array.isArray(gm.groundingChunks)) {
                for (const chunk of gm.groundingChunks) {
                  if (groundingSources.length >= MAX_GROUNDING_SOURCES) break;
                  const uri = (chunk.web?.uri || "").trim();
                  if (!uri || seenUrls.has(uri)) continue;
                  seenUrls.add(uri);
                  groundingSources.push({
                    title: (chunk.web?.title || uri).trim(),
                    url: uri,
                  });
                }
              }
            }

            const parts = candidate.content?.parts || [];
            let appendedText = false;
            for (const part of parts) {
              if (part.thought === true) continue;
              if (typeof part.text === "string" && part.text.length > 0) {
                rawText += part.text;
                appendedText = true;
              }
            }
            if (appendedText) {
              emitDeltaIfNeeded(false);
            }
          } catch {
            // Ignore malformed SSE frame from upstream
          }
        };

        const consumeChunk = (chunk: Uint8Array) => {
          sseBuf += decoder.decode(chunk, { stream: true });
          let frameMatch: RegExpExecArray | null;
          while ((frameMatch = /\r?\n\r?\n/.exec(sseBuf)) !== null) {
            const frame = sseBuf.slice(0, frameMatch.index);
            sseBuf = sseBuf.slice(frameMatch.index + frameMatch[0].length);
            processFrame(frame);
          }
        };

        try {
          if (!closed && winner.firstChunk.byteLength > 0) {
            consumeChunk(winner.firstChunk);
          }
          while (!closed) {
            const { done, value } = await reader.read();
            if (done) break;
            if (!value || value.byteLength === 0) continue;
            consumeChunk(value);
          }
          sseBuf += decoder.decode();
          if (!closed && sseBuf.trim()) {
            processFrame(sseBuf);
          }
        } finally {
          upstreamAbort.signal.removeEventListener("abort", onWinnerAbort);
          if (closed) {
            winner.abortWinner();
            await reader.cancel().catch(() => undefined);
          } else {
            reader.releaseLock();
          }
        }

        if (!closed && rawText.trim().length === 0) {
          throw new Error("Vertex AI stream returned empty text");
        }
      };

      const resetAttemptState = () => {
        rawText = "";
        emittedMarkdown = "";
        lastDeltaAt = 0;
        stoppedDeltasForFollowUps = false;
        groundingQueries.length = 0;
        seenQueries.clear();
        groundingSources.length = 0;
        seenUrls.clear();
      };

      try {
        if (enableGoogleSearch) {
          try {
            await runUpstreamAttempt(true, systemInstruction);
          } catch (searchErr) {
            if (closed || emittedMarkdown.length > 0) {
              throw searchErr;
            }
            resetAttemptState();
            await runUpstreamAttempt(false, fallbackSystemInstruction ?? systemInstruction);
          }
        } else {
          await runUpstreamAttempt(false, systemInstruction);
        }

        if (closed) {
          return;
        }

        // Flush any remaining held-back clean text prior to finalization
        emitDeltaIfNeeded(true);

        const { cleanedMarkdown: withoutFollowUps, followUps } = extractSuggestedFollowUps(rawText);
        const { cleanedMarkdown, citations: extractedCitations } = extractInlineLocatorCitations(
          withoutFollowUps,
          blockTextById,
          locatorAliases
        );
        const citations = extractedCitations.filter((c) => validIds.has(c.locator_id));

        if (!cleanedMarkdown.trim()) {
          throw new Error("Vertex AI stream returned empty answer");
        }

        // Emit one final delta if cleanedMarkdown extends what was already streamed
        if (cleanedMarkdown !== emittedMarkdown) {
          const finalDelta = cleanedMarkdown.startsWith(emittedMarkdown)
            ? cleanedMarkdown.slice(emittedMarkdown.length)
            : "";
          emittedMarkdown = cleanedMarkdown;
          safeEnqueue(
            sseLine({
              type: "delta",
              delta: finalDelta,
              markdown: cleanedMarkdown,
            })
          );
        }

        if (isSummaryMode && summaryCacheKey && env.CONTENT_BUCKET && cleanedMarkdown.trim()) {
          await scheduleR2Write(
            ctx,
            env.CONTENT_BUCKET.put(
              summaryCacheKey,
              JSON.stringify({
                provider_model: defaultProviderModel,
                answer_markdown: cleanedMarkdown,
                citations,
                cached_at: new Date().toISOString(),
              }),
              { httpMetadata: { contentType: "application/json; charset=utf-8" } }
            )
          );
        }

        safeEnqueue(
          sseLine({
            type: "done",
            provider_model: defaultProviderModel,
            mode: isSummaryMode ? "summary" : "qa",
            answer_markdown: cleanedMarkdown,
            citations,
            grounding_used: groundingSources.length > 0 || groundingQueries.length > 0,
            grounding_queries: groundingQueries,
            grounding_sources: groundingSources,
            suggested_follow_ups: followUps,
            cached: false,
            ...(streamAttemptsLaunched > 1
              ? {
                  hedged: true,
                  attempts: streamAttemptsLaunched,
                  winner_attempt: streamWinnerAttempt,
                  winner_region: streamWinnerRegion,
                }
              : {}),
          })
        );
      } catch (err) {
        if (!closed) {
          safeEnqueue(
            sseLine({
              type: "error",
              message: err instanceof Error ? err.message : String(err),
            })
          );
        }
      } finally {
        safeClose();
      }
    },
    cancel() {
      closed = true;
      upstreamAbort.abort();
    },
  });

  const headers: Record<string, string> = {
    "Content-Type": "text/event-stream; charset=utf-8",
    "Cache-Control": "no-cache, no-transform",
    "X-Accel-Buffering": "no",
  };
  if (isSummaryMode) {
    headers["X-ReaderPod-Cache"] = "MISS";
  }

  return new Response(stream, {
    status: 200,
    headers,
  });
}
