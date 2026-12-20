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
  const originalCaches = globalThis.caches;
  const cacheWrites = [];
  globalThis.caches = {
    default: {
      match: async () => undefined,
      put: async (req) => {
        cacheWrites.push(new URL(req.url).pathname);
      },
    },
  };
  const gatewayRequests = [];
  globalThis.fetch = async (input, init) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    if (url === "https://paulgraham.com/") {
      return new Response("<html><head><title>paulgraham.com</title></head><body></body></html>", {
        status: 200,
        headers: { "Content-Type": "text/html" },
      });
    }
    if (url === "https://paulgraham.com/rss.html") {
      return new Response("<?xml version=\"1.0\"?><rss version=\"2.0\"><channel><title>Paul Graham</title></channel></rss>", {
        status: 200,
        headers: { "Content-Type": "application/rss+xml" },
      });
    }
    if (url === "https://paulgraham.com/avatar.png") {
      return new Response("fake-image", {
        status: 200,
        headers: { "Content-Type": "image/png" },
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
    assert.deepEqual(cacheWrites, ["/v3/entities/paulgraham.com"]);
  } finally {
    globalThis.fetch = originalFetch;
    globalThis.caches = originalCaches;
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

test("handleEntityResolve rejects hallucinated schema-artifact feed URLs", async () => {
  const originalFetch = globalThis.fetch;
  let feedProbeCalls = 0;
  globalThis.fetch = async (input) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    if (url === "https://stratechery.com/") {
      return new Response("<html><head><title>stratechery.com</title></head><body></body></html>", {
        status: 200,
        headers: { "Content-Type": "text/html" },
      });
    }
    if (url === "https://stratechery.com/feed/avatar_url") {
      feedProbeCalls += 1;
      return new Response("<html><head><title>Not found</title></head><body>missing</body></html>", {
        status: 404,
        headers: { "Content-Type": "text/html" },
      });
    }
    if (url.includes("/compat/chat/completions")) {
      return makeOpenAICompatibleJsonResponse({
        display_name: "Stratechery",
        is_personal_site: true,
        feed_url: "https://stratechery.com/feed/avatar_url",
      });
    }
    throw new Error(`Unexpected fetch ${url}`);
  };

  try {
    const resp = await handleEntityResolve(makeResolveRequest("stratechery.com"), {
      CF_AIG_TOKEN: "test-token",
    });
    assert.equal(resp.status, 200);
    const payload = await resp.json();
    assert.equal(payload.display_name, "Stratechery");
    assert.equal(payload.feed_url, null);
    assert.equal(feedProbeCalls, 1);
  } finally {
    globalThis.fetch = originalFetch;
  }
});

test("handleEntityResolve does not follow model-supplied feed redirects into private addresses", async () => {
  const originalFetch = globalThis.fetch;
  let privateFetchCalls = 0;
  globalThis.fetch = async (input) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    if (url === "https://example.com/") {
      return new Response("<html><head><title>example.com</title></head><body></body></html>", {
        status: 200,
        headers: { "Content-Type": "text/html" },
      });
    }
    if (url === "https://example.com/feed") {
      return new Response("", {
        status: 302,
        headers: { Location: "http://127.0.0.1/internal-feed" },
      });
    }
    if (url.startsWith("http://127.0.0.1/")) {
      privateFetchCalls += 1;
      return new Response("<?xml version=\"1.0\"?><rss version=\"2.0\"></rss>", {
        status: 200,
        headers: { "Content-Type": "application/rss+xml" },
      });
    }
    if (url.includes("/compat/chat/completions")) {
      return makeOpenAICompatibleJsonResponse({
        display_name: "Example",
        is_personal_site: false,
        feed_url: "https://example.com/feed",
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
    assert.equal(payload.feed_url, null);
    assert.equal(privateFetchCalls, 0);
  } finally {
    globalThis.fetch = originalFetch;
  }
});

test("handleEntityResolve rejects non-feed XML even when it contains feed-looking elements", async () => {
  const originalFetch = globalThis.fetch;
  globalThis.fetch = async (input) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    if (url === "https://example.com/") {
      return new Response("<html><head><title>example.com</title></head><body></body></html>", {
        status: 200,
        headers: { "Content-Type": "text/html" },
      });
    }
    if (url === "https://example.com/feedback") {
      return new Response("<?xml version=\"1.0\"?><feedback><item><rss>not a feed root</rss></item></feedback>", {
        status: 200,
        headers: { "Content-Type": "application/xml" },
      });
    }
    if (url.includes("/compat/chat/completions")) {
      return makeOpenAICompatibleJsonResponse({
        display_name: "Example",
        is_personal_site: false,
        feed_url: "https://example.com/feedback",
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
    assert.equal(payload.feed_url, null);
  } finally {
    globalThis.fetch = originalFetch;
  }
});

test("handleEntityResolve accepts valid feed XML after processing instructions and an internal DTD", async () => {
  const originalFetch = globalThis.fetch;
  globalThis.fetch = async (input) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    if (url === "https://example.com/") {
      return new Response("<html><head><title>example.com</title></head><body></body></html>", {
        status: 200,
        headers: { "Content-Type": "text/html" },
      });
    }
    if (url === "https://example.com/feed") {
      return new Response(
        "<?xml version=\"1.0\"?>\n" +
          "<?xml-stylesheet type=\"text/xsl\" href=\"/feed.xsl\"?>\n" +
          "<!-- publisher comment -->\n" +
          "<!DOCTYPE rss [ <!-- publisher's DTD comment --> <?dtd-pi [not-a-bracket] ?> <!ENTITY publisher \"Example\"> ]>\n" +
          "<rss version=\"2.0\"><channel><title>Example</title></channel></rss>",
        {
          status: 200,
          headers: { "Content-Type": "application/rss+xml" },
        }
      );
    }
    if (url.includes("/compat/chat/completions")) {
      return makeOpenAICompatibleJsonResponse({
        display_name: "Example",
        is_personal_site: false,
        feed_url: "https://example.com/feed",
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
    assert.equal(payload.feed_url, "https://example.com/feed");
  } finally {
    globalThis.fetch = originalFetch;
  }
});

test("handleEntityResolve rejects capitalized non-Atom Feed roots", async () => {
  const originalFetch = globalThis.fetch;
  globalThis.fetch = async (input) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    if (url === "https://example.com/") {
      return new Response("<html><head><title>example.com</title></head><body></body></html>", {
        status: 200,
        headers: { "Content-Type": "text/html" },
      });
    }
    if (url === "https://example.com/Feed") {
      return new Response("<?xml version=\"1.0\"?><Feed><item>not an Atom root</item></Feed>", {
        status: 200,
        headers: { "Content-Type": "application/xml" },
      });
    }
    if (url.includes("/compat/chat/completions")) {
      return makeOpenAICompatibleJsonResponse({
        display_name: "Example",
        is_personal_site: false,
        feed_url: "https://example.com/Feed",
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
    assert.equal(payload.feed_url, null);
  } finally {
    globalThis.fetch = originalFetch;
  }
});

test("feed classification and the stable cache URL depend on the XML root after the prolog", async t => {
  let xml;
  const request = "https://journal.example/feed";
  const writes = [];
  const caches = globalThis.caches;
  t.after(() => { globalThis.caches = caches; });
  globalThis.caches = { default: {
    match: async () => undefined,
    put: async (key, value) => writes.push([new URL(key.url).pathname, (await value.clone().json()).feed_url]),
  } };
  t.mock.method(globalThis, "fetch", async input => {
    const url = typeof input === "string" ? input : input.url || input.href;
    if (url === "https://journal.example/") return new Response("<html><head><title>Journal</title></head></html>");
    if (url === request) return Response.redirect("https://static.example/temporary-feed", 302);
    if (url === "https://static.example/temporary-feed") return new Response(xml, { headers: { "Content-Type": "application/xml" } });
    if (url.includes("/compat/chat/completions")) return makeOpenAICompatibleJsonResponse({
      display_name: "Journal", is_personal_site: false, feed_url: request,
    });
    throw new Error("Unexpected source");
  });
  for (const prefix of [
    "", "<?xml version='1.0'?><?xml-stylesheet type='text/xsl' href='/rss.xsl'?>",
    "<!-- <not-feed/> -->", "<!DOCTYPE rss [<!-- > ] --><?note value='>'?><!ELEMENT rss ANY>]>",
  ]) {
    for (const root of ["rss", "feed", "rdf:RDF", "feedback", "Feed", "rss-not-a-feed"]) {
      xml = prefix + "<" + root + "><rss/></" + root + ">";
      const result = await handleEntityResolve(makeResolveRequest("journal.example"), { CF_AIG_TOKEN: "fixture" });
      const expected = ["rss", "feed", "rdf:RDF"].includes(root) ? request : null;
      assert.equal((await result.json()).feed_url, expected, xml);
      assert.deepEqual(writes.at(-1), ["/v3/entities/journal.example", expected]);
    }
  }
});

test("handleEntityResolve caches stable candidate URLs instead of temporary redirect targets", async () => {
  const originalFetch = globalThis.fetch;
  globalThis.fetch = async (input) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    if (url === "https://example.com/") {
      return new Response("<html><head><title>example.com</title></head><body></body></html>", {
        status: 200,
        headers: { "Content-Type": "text/html" },
      });
    }
    if (url === "https://example.com/feed") {
      return new Response("", {
        status: 302,
        headers: { Location: "https://cdn.example.com/feed.xml?expires=1" },
      });
    }
    if (url === "https://cdn.example.com/feed.xml?expires=1") {
      return new Response("<?xml version=\"1.0\"?><rss version=\"2.0\"><channel><title>Example</title></channel></rss>", {
        status: 200,
        headers: { "Content-Type": "application/rss+xml" },
      });
    }
    if (url === "https://example.com/avatar") {
      return new Response("", {
        status: 302,
        headers: { Location: "https://cdn.example.com/avatar.png?expires=1" },
      });
    }
    if (url === "https://cdn.example.com/avatar.png?expires=1") {
      return new Response("fake-image", {
        status: 200,
        headers: { "Content-Type": "image/png" },
      });
    }
    if (url.includes("/compat/chat/completions")) {
      return makeOpenAICompatibleJsonResponse({
        display_name: "Example",
        is_personal_site: false,
        feed_url: "https://example.com/feed",
        avatar_url: "https://example.com/avatar",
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
    assert.equal(payload.feed_url, "https://example.com/feed");
    assert.equal(payload.avatar_url, "https://example.com/avatar");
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

test("Feed verification depends on the XML root across prolog combinations (#174, #175, #185)", async t => {
  const parts = [
    '<?xml version="1.0"?>',
    '<?xml-stylesheet type="text/xsl" href="/style.xsl"?>',
    '<!-- <rss> decoy -->',
    '<!DOCTYPE ROOT [ <!ENTITY publisher "A > B"> ]>',
  ];
  let document;
  let feedReads = 0;
  t.mock.method(globalThis, "fetch", async input => {
    const url = new URL(input instanceof Request ? input.url : input);
    if (url.pathname.includes("/compat/chat/completions")) {
      return makeOpenAICompatibleJsonResponse({
        display_name: "Example", is_personal_site: false, feed_url: urlForFeed,
      });
    }
    if (url.href === urlForFeed) {
      feedReads++;
      return new Response(document, { headers: { "Content-Type": "application/xml" } });
    }
    return new Response("<html><title>example.com</title></html>", { headers: { "Content-Type": "text/html" } });
  });
  const urlForFeed = "https://example.com/feed";
  for (let mask = 0; mask < 2 ** parts.length; mask++) {
    const prolog = parts.filter((_, i) => mask & (1 << i)).join("\n");
    for (const root of ["rss", "feed", "Feed", "feedback"]) {
      document = prolog.replace("ROOT", root) + `\n<${root}><channel><rss/></channel></${root}>`;
      const before = feedReads;
      const response = await handleEntityResolve(makeResolveRequest("example.com"), { CF_AIG_TOKEN: "test-token" });
      assert.equal(response.status, 200);
      assert.equal(feedReads, before + 1);
      const expected = ["rss", "feed"].includes(root) ? urlForFeed : null;
      assert.equal((await response.json()).feed_url, expected, `mask=${mask} root=${root}`);
    }
  }
});
