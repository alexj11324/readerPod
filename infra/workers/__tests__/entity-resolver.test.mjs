import test from "node:test";
import assert from "node:assert/strict";
import { handleEntityResolve } from "../entity-resolver.ts";

function makeOpenAICompatibleJsonResponse(payload) {
  return Response.json({
    id: "chatcmpl-entity-test",
    object: "chat.completion",
    created: Math.floor(Date.now() / 1000),
    model: "google-vertex-ai/google/gemini-3.8-flash",
    choices: [
      {
        index: 0,
        message: { role: "assistant", content: JSON.stringify(payload) },
        finish_reason: "stop",
      },
    ],
    usage: { prompt_tokens: 64, completion_tokens: 24, total_tokens: 88 },
  });
}

function makeResolveRequest(domain) {
  return new Request("https://api.readerpod.app/v1/entities/resolve", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ domain, sample_title: "What I Worked On" }),
  });
}

test("handleEntityResolve uses AI SDK structured output through Cloudflare AI Gateway", async () => {
  const originalFetch = globalThis.fetch;
  const gatewayRequests = [];
  globalThis.fetch = async (input, init) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    if (url.startsWith("https://paulgraham.com/")) {
      return new Response("<html><head><title>paulgraham.com</title></head><body></body></html>", {
        status: 200,
        headers: { "Content-Type": "text/html" },
      });
    }
    if (url.includes("/compat/chat/completions")) {
      gatewayRequests.push({ url, init, body: JSON.parse(String(init?.body || "{}")) });
      return makeOpenAICompatibleJsonResponse({
        display_name: "Paul Graham",
        is_personal_site: true,
        feed_url: "https://paulgraham.com/rss.html",
        avatar_url: "https://paulgraham.com/avatar.png",
      });
    }
    throw new Error(`Unexpected fetch ${url}`);
  };

  try {
    const resp = await handleEntityResolve(makeResolveRequest("paulgraham.com"), {
      CF_AIG_TOKEN: "test-token",
    });
    assert.equal(resp.status, 200);
    const payload = await resp.json();
    assert.equal(payload.display_name, "Paul Graham");
    assert.equal(payload.is_personal_site, true);
    assert.equal(payload.feed_url, "https://paulgraham.com/rss.html");
    assert.equal(payload.avatar_url, "https://paulgraham.com/avatar.png");
    assert.equal(payload.cached, false);

    assert.equal(gatewayRequests.length, 1);
    const [{ body, init }] = gatewayRequests;
    assert.equal(body.response_format?.type, "json_schema");
    assert.equal(body.response_format?.json_schema?.name, "entity_resolution");
    assert.equal(body.response_format?.json_schema?.schema?.properties?.display_name?.type, "string");
    assert.equal(Array.isArray(body.messages), true);
    assert.equal(body.messages[0]?.role, "system");
    const userPrompt = JSON.parse(String(body.messages.at(-1)?.content || "{}"));
    assert.equal(userPrompt.domain, "paulgraham.com");
    const metadata = JSON.parse(new Headers(init?.headers || {}).get("cf-aig-metadata") || "{}");
    assert.equal(metadata.action, "entity:resolve_structured");
    assert.equal(metadata.trigger, "user_request_entity_resolve");
    assert.equal(metadata.surface, "edge_worker");
  } finally {
    globalThis.fetch = originalFetch;
  }
});

test("handleEntityResolve falls back when structured output is invalid", async () => {
  const originalFetch = globalThis.fetch;
  let gatewayCalls = 0;
  globalThis.fetch = async (input, init) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    if (url.startsWith("https://example.com/")) {
      return new Response("<html><head><title>example.com</title></head><body></body></html>", {
        status: 200,
        headers: { "Content-Type": "text/html" },
      });
    }
    if (url.includes("/compat/chat/completions")) {
      gatewayCalls += 1;
      return makeOpenAICompatibleJsonResponse({
        display_name: "",
        is_personal_site: false,
      });
    }
    throw new Error(`Unexpected fetch ${url}`);
  };

  try {
    const resp = await handleEntityResolve(makeResolveRequest("example.com"), {
      CF_AIG_TOKEN: "test-token",
    });
    assert.equal(resp.status, 200);
    const payload = await resp.json();
    assert.equal(gatewayCalls, 1);
    assert.equal(payload.display_name, "example.com");
    assert.equal(payload.cached, false);
  } finally {
    globalThis.fetch = originalFetch;
  }
});

test("handleEntityResolve fails closed on cost kill switch before outbound AI traffic", async () => {
  const originalFetch = globalThis.fetch;
  let gatewayCalls = 0;
  globalThis.fetch = async (input) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    if (url.startsWith("https://example.com/")) {
      return new Response("<html><head><title>example.com</title></head><body></body></html>", {
        status: 200,
        headers: { "Content-Type": "text/html" },
      });
    }
    if (url.includes("/compat/chat/completions")) {
      gatewayCalls += 1;
      throw new Error("AI Gateway must not be called while COST_KILL_SWITCH is active");
    }
    throw new Error(`Unexpected fetch ${url}`);
  };

  try {
    const resp = await handleEntityResolve(makeResolveRequest("example.com"), {
      CF_AIG_TOKEN: "test-token",
      COST_KILL_SWITCH: "true",
    });
    assert.equal(resp.status, 503);
    const payload = await resp.json();
    assert.equal(payload.code, "KILL_SWITCH_ACTIVE");
    assert.equal(gatewayCalls, 0);
  } finally {
    globalThis.fetch = originalFetch;
  }
});
