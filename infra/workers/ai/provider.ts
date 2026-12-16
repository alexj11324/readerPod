import { createOpenAICompatible } from "@ai-sdk/openai-compatible";
import {
  admitEdgeVertexCall,
  type CostGuardEnv,
  type EdgeLiveAdmissionHandle,
} from "../cost-budget-guard";
import { edgeAIGatewayMetadata, type EdgeVertexAIGatewayTrigger } from "./gateway-metadata";

export interface ReaderPodAIEnv extends CostGuardEnv {
  CF_ACCOUNT_ID?: string;
  CF_AI_GATEWAY_ACCOUNT_ID?: string;
  CF_AIG_GATEWAY_ID?: string;
  CF_AI_GATEWAY_ID?: string;
  CF_AIG_TOKEN?: string;
  CF_AIG_BYOK_ALIAS?: string;
  AI_GATEWAY_MODEL?: string;
}

export type ReaderPodAITrigger = EdgeVertexAIGatewayTrigger;

export interface ReaderPodAIRequestOptions {
  action: string;
  trigger: ReaderPodAITrigger;
  model?: string;
  metadata?: Record<string, string>;
  preAdmission?: EdgeLiveAdmissionHandle;
  gatewayHandling?: "single_static_attempt";
}

const DEFAULT_ACCOUNT_ID = "d8f6630c7869111a5139bc5ed4d24ace";
const DEFAULT_GATEWAY_ID = "readerpod-ai-gateway";
const DEFAULT_MODEL = "google-vertex-ai/google/gemini-3.8-flash";

export function normalizeAIGatewayModelId(rawModel?: string): string {
  const model = (rawModel || "").trim() || DEFAULT_MODEL;
  if (model.startsWith("dynamic/")) return model;
  if (model.startsWith("google-vertex-ai/google/")) return model;
  if (model.startsWith("google-vertex-ai/")) {
    return model.replace("google-vertex-ai/", "google-vertex-ai/google/");
  }
  return model;
}

function requestUrl(input: RequestInfo | URL): string {
  if (typeof input === "string") return input;
  if (input instanceof URL) return input.toString();
  return input.url;
}

function bodyCharLength(body: BodyInit | null | undefined): number {
  if (typeof body === "string") return body.length;
  if (body instanceof ArrayBuffer) return body.byteLength;
  if (ArrayBuffer.isView(body)) return body.byteLength;
  return 0;
}

function createGateDFetch(env: ReaderPodAIEnv, opts: ReaderPodAIRequestOptions) {
  let preAdmissionConsumed = false;
  return async (input: RequestInfo | URL, init?: RequestInit): Promise<Response> => {
    const endpoint = requestUrl(input);
    const usePreAdmission = opts.preAdmission && !preAdmissionConsumed;
    if (usePreAdmission) {
      preAdmissionConsumed = true;
    }
    const admission = usePreAdmission
      ? opts.preAdmission!
      : admitEdgeVertexCall(env, {
          action: opts.action,
          promptChars: bodyCharLength(init?.body),
          endpoint,
          trigger: opts.trigger,
        });

    let response: Response;
    try {
      response = await fetch(input, init);
    } catch (err) {
      admission.guard.reconcile(admission.reservation.reservationId, {
        succeeded: false,
        cancelled: true,
        reason: "ai_gateway_fetch_error",
      });
      throw err;
    }

    admission.guard.reconcile(admission.reservation.reservationId, {
      succeeded: response.ok,
      cancelled: !response.ok,
      reason: response.ok ? "ai_gateway_request_ok" : `ai_gateway_http_${response.status}`,
    });
    return response;
  };
}

function gatewayBaseURL(env: ReaderPodAIEnv): string {
  const accountId = env.CF_AI_GATEWAY_ACCOUNT_ID || env.CF_ACCOUNT_ID || DEFAULT_ACCOUNT_ID;
  const gatewayId = env.CF_AI_GATEWAY_ID || env.CF_AIG_GATEWAY_ID || DEFAULT_GATEWAY_ID;
  return `https://gateway.ai.cloudflare.com/v1/${accountId}/${gatewayId}/compat`;
}

export function admitReaderPodAIRequest(
  env: ReaderPodAIEnv,
  opts: ReaderPodAIRequestOptions,
  promptChars: number
): EdgeLiveAdmissionHandle {
  return admitEdgeVertexCall(env, {
    action: opts.action,
    promptChars,
    endpoint: `${gatewayBaseURL(env)}/chat/completions`,
    trigger: opts.trigger,
  });
}

export function createReaderPodAIProvider(env: ReaderPodAIEnv, opts: ReaderPodAIRequestOptions) {
  const token = (env.CF_AIG_TOKEN || "").trim();
  if (!token) {
    throw new Error("CF_AIG_TOKEN is not configured");
  }

  const metadata = opts.metadata || {};

  return createOpenAICompatible({
    name: "cloudflare-ai-gateway",
    baseURL: gatewayBaseURL(env),
    includeUsage: true,
    supportsStructuredOutputs: true,
    headers: {
      "cf-aig-authorization": `Bearer ${token}`,
      ...(env.CF_AIG_BYOK_ALIAS ? { "cf-aig-byok-alias": env.CF_AIG_BYOK_ALIAS } : {}),
      "cf-aig-skip-cache": "true",
      "cf-aig-max-attempts": opts.gatewayHandling === "single_static_attempt" ? "1" : "3",
      ...(opts.gatewayHandling === "single_static_attempt" ? {} : {
        "cf-aig-retry-delay": "400",
        "cf-aig-backoff": "exponential",
      }),
      "cf-aig-request-timeout": "20000",
      "cf-aig-metadata": edgeAIGatewayMetadata(opts.action, opts.trigger, metadata),
    },
    fetch: createGateDFetch(env, opts),
  });
}

export function createReaderPodLanguageModel(env: ReaderPodAIEnv, opts: ReaderPodAIRequestOptions) {
  const model = normalizeAIGatewayModelId(opts.model ?? env.AI_GATEWAY_MODEL);
  // Dynamic Gateway routes can independently retry or use fallback models.
  if (opts.gatewayHandling === "single_static_attempt" && model.startsWith("dynamic/")) {
    throw new Error("This translation requires a static AI Gateway route");
  }
  return createReaderPodAIProvider(env, opts)(model);
}
