import assert from "node:assert/strict";
import { test } from "node:test";
import { nativeReleaseContainerFetch, privateReleaseProbe, releaseArrivalHeaders } from "../release-readiness.ts";

test("protected artifact readiness requires a matching, expiring Ed25519 ticket", async t => {
  const events=[];t.mock.method(console,"info",(...args)=>events.push(args));
  const pair = await crypto.subtle.generateKey("Ed25519", true, ["sign", "verify"]);
  const hex = bytes => Buffer.from(bytes).toString("hex");
  const key = hex(await crypto.subtle.exportKey("raw", pair.publicKey));
  const artifact = "b".repeat(64), nonce = "c".repeat(32), source = "d".repeat(40);
  const route = "/v1/ops/release-ready", host = "ops.example.test", phase = "W0-D";
  const version = "00000000-0000-0000-0000-000000000001";
  const issued = Math.floor(Date.now() / 1000);
  const env = { RELEASE_VERIFY_HOST: host, RELEASE_VERIFY_PUBLIC_KEY: key,
    RELEASE_VERIFY_EXPIRES_AT: String(issued + 90), RELEASE_VERIFY_PHASE: phase,
    RELEASE_VERIFY_DJANGO_SOURCE: source, RELEASE_VERSION: { id: version },
    RELEASE_PAIR_MODE: "artifact-v1", RELEASE_EXPECTED_DJANGO_ARTIFACT: artifact };
  const ticket = async (n = nonce, expiry = issued + 30) => {
    const body = ["readerpod-release-ticket-v1", "GET", host, route, phase, source, artifact, version, n, issued, expiry].join("\n");
    const signature = hex(await crypto.subtle.sign("Ed25519", pair.privateKey, new TextEncoder().encode(body)));
    return `${issued}.${expiry}.${signature}`;
  };
  let forwarded = 0;
  let fault="";
  const probe = (signed, reported = artifact, options = {}, suffix = "") =>
    privateReleaseProbe(new Request(`https://${host}${route}?nonce=${nonce}${suffix}`,
      { headers: { "X-ReaderPod-Release-Ticket": signed, "X-ReaderPod-Release-Verify": "a".repeat(64),
        Cookie: "test=irrelevant" } }), { ...env, ...options }, "fixture-only-service-secret", async request => {
      forwarded += 1;
      assert.equal(new URL(request.url).pathname, "/v1/internal/release-ready");
      assert.equal(request.headers.get("cookie"), null);
      assert.equal(request.headers.get("x-readerpod-release-ticket"), null);
      const payload = { nonce, djangoSource: source, migrationLeafDigest: "sha256:" + "e".repeat(64),
        pendingMigrations: 0, dbVendor: "postgresql", djangoArtifact: reported };
      if (fault === "nonce") payload.nonce = "0".repeat(32);
      if (fault === "source_shape") payload.djangoSource = "synthetic-private-marker";
      if (fault === "source_mismatch") payload.djangoSource = "0".repeat(40);
      if (fault === "migration_leaf_shape") payload.migrationLeafDigest = "invalid";
      if (fault === "pending_migrations") payload.pendingMigrations = 1;
      if (fault === "db_vendor") payload.dbVendor = "sqlite";
      if (fault === "artifact_mismatch") payload.djangoArtifact = "0".repeat(64);
      if (fault === "malformed_json" || fault === "null_json") {
        return new Response(fault === "malformed_json" ? "{" : "null", { headers: { "cache-control": "private, no-store" } });
      }
      return Response.json(payload, { status: fault === "upstream_http" ? 503 : 200,
        headers: { "cache-control": fault === "cache_control" ? "no-store" : "private, no-store" } });
    });
  assert.equal((await probe("", artifact, { RELEASE_VERIFY_SECRET: "a".repeat(64) })).status, 404);
  assert.equal((await probe(await ticket("f".repeat(32)))).status, 404);
  assert.equal((await probe(await ticket(), artifact, { RELEASE_VERIFY_EXPIRES_AT: String(issued) })).status, 404);
  assert.equal(forwarded, 0);assert.deepEqual(events,[]);
  assert.equal((await probe(await ticket(), "0".repeat(64))).status, 503);
  const ready = await probe(await ticket());
  assert.equal(ready.status, 200);
  assert.equal(ready.headers.get("cache-control"), "private, no-store");
  assert.equal((await ready.json()).djangoArtifact, artifact);
  assert.deepEqual(events.map(e=>e[1]?.stage),["forward_begin","forward_http","response_rejected","forward_begin","forward_http","proof_ok"]);
  assert(events.every(e=>e.length===2&&e[0]==="readerpod_release_proof"&&Object.keys(e[1]).sort().join(",")===(e[1].stage==="response_rejected"?"elapsed_ms,reason,stage":"elapsed_ms,stage")&&Number.isSafeInteger(e[1].elapsed_ms)));
  for (const name of ["upstream_http", "cache_control", "nonce", "source_shape", "source_mismatch",
    "migration_leaf_shape", "pending_migrations", "db_vendor", "artifact_mismatch"]) {
    fault=name;
    const before=events.length;
    const response=await probe(await ticket());
    assert.equal(response.status,503);
    assert.deepEqual(await response.json(),{code:"release_pair_unavailable"});
    const added=events.slice(before);
    assert.deepEqual(added.map(e=>e[1].stage),["forward_begin","forward_http","response_rejected"]);
    assert.equal(added[2][1].reason,name);
    assert.deepEqual(Object.keys(added[2][1]).sort(),["elapsed_ms","reason","stage"]);
    assert(!JSON.stringify(added).includes("synthetic-private-marker"));
  }
  for (const name of ["malformed_json", "null_json"]) {
    fault=name;
    const before=events.length;
    const response=await probe(await ticket());
    assert.equal(response.status,503);
    assert.deepEqual(await response.json(),{code:"release_pair_unavailable"});
    const added=events.slice(before);
    assert.deepEqual(added.map(e=>e[1].stage),["forward_begin","forward_http","forward_error"]);
    assert.deepEqual(Object.keys(added[2][1]).sort(),["elapsed_ms","stage"]);
  }
  fault="";
  const startEvents=events.length;
  for (const ignoresAbort of [false,true]){
    const outer=new AbortController();
    const signed=await ticket();
    let enter;
    const forwarded=new Promise(resolve=>enter=resolve);
    const p=privateReleaseProbe(new Request(`https://${host}${route}?nonce=${nonce}`,
      {headers:{"X-ReaderPod-Release-Ticket":signed,"Cookie":"nope"},signal:outer.signal}),env,
      "fixture-only-service-secret",async req=>{
        assert.deepEqual([...req.headers.keys()],["x-worker-secret"]);
        assert(!req.signal.aborted);
        const done=new Promise((resolve,reject)=>req.signal.addEventListener("abort",()=>{
          if(ignoresAbort) resolve(Response.json({nonce,djangoSource:source,migrationLeafDigest:"sha256:"+"e".repeat(64),
              pendingMigrations:0,dbVendor:"postgresql",djangoArtifact:artifact},{headers:{"cache-control":"private, no-store"}}));
          else reject(Error("offline-private-abort-message"));
        },{once:true}));
        enter();
        return done;
      });
    await forwarded;outer.abort();
    const response=await p;assert.equal(response.status,503);
    assert.deepEqual(await response.json(),{code:"release_pair_unavailable"});
  }
  assert.deepEqual(events.slice(startEvents).map(e=>e[1].stage),["forward_begin","request_aborted","forward_begin","request_aborted"]);
  assert(!JSON.stringify(events).includes("offline-private-abort-message"));
});

test("opt-in credentialless health marker uses only the observed Worker version", () => {
  const old = "99999999-9999-4999-8999-999999999999";
  const candidate = "11111111-1111-4111-8111-111111111111";
  const host = "ops.example.test";
  const url = `https://${host}/health`;
  const headers = { "X-ReaderPod-Observe-Version": "1" };
  const env = { RELEASE_VERIFY_HOST: host, RELEASE_PAIR_MODE: "artifact-v1", RELEASE_VERSION: { id: candidate },
    RELEASE_VERIFY_DJANGO_SOURCE: "synthetic-should-not-leak" };
  const request = new Request(url, { headers });
  assert.deepEqual(releaseArrivalHeaders(request, env), {
    "Cache-Control": "private, no-store", Vary: "X-ReaderPod-Observe-Version",
    "X-ReaderPod-Worker-Version": candidate,
  });
  assert.equal(releaseArrivalHeaders(request, { ...env, RELEASE_VERSION: { id: old } })["X-ReaderPod-Worker-Version"], old);
  for (const request of [new Request(url), new Request(url, { method: "HEAD", headers }),
    new Request(url + "?probe=fixture", { headers }), new Request(url + "/", { headers }),
    new Request("https://other.example.test/health", { headers }),
    new Request(`http://${host}/health`, { headers }), new Request(`https://${host}:8443/health`, { headers }),
    new Request(url, { headers: { "X-ReaderPod-Observe-Version": "1, 1" } })]) {
    assert.equal(releaseArrivalHeaders(request, env), undefined);
  }
  assert.equal(releaseArrivalHeaders(request, { ...env, RELEASE_VERSION: undefined }), undefined);
  assert.equal(releaseArrivalHeaders(request, { ...env, RELEASE_VERSION: { id: "untrusted" } }), undefined);
  assert.equal(releaseArrivalHeaders(request, { ...env, RELEASE_PAIR_MODE: undefined }), undefined);
});

test("release-only native startup waits for actual HTTP; warm tickets cannot authorize proof", async () => {
  const pair = await crypto.subtle.generateKey("Ed25519", true, ["sign", "verify"]);
  const hex = bytes => Buffer.from(bytes).toString("hex");
  const key = hex(await crypto.subtle.exportKey("raw", pair.publicKey));
  const host = "ops.example.test", route = "/v1/ops/release-ready";
  const version = "00000000-0000-0000-0000-000000000001", artifact = "a".repeat(64), source = "b".repeat(40);
  const issued = Math.floor(Date.now() / 1000), expiry = issued + 30, nonce = "c".repeat(32);
  const env = { RELEASE_VERIFY_HOST: host, RELEASE_VERIFY_PUBLIC_KEY: key, RELEASE_VERIFY_EXPIRES_AT: String(issued + 90),
    RELEASE_VERIFY_PHASE: "W-D", RELEASE_VERIFY_DJANGO_SOURCE: source, RELEASE_VERSION: { id: version },
    RELEASE_PAIR_MODE: "artifact-v1", RELEASE_EXPECTED_DJANGO_ARTIFACT: artifact };
  const ticket = async purpose => {
    const domain = purpose === "proof" ? "readerpod-release-ticket-v1" : `readerpod-release-${purpose}-ticket-v1`;
    const body = [domain, "GET", host, route, "W-D", source, artifact, version, nonce, issued, expiry].join("\n");
    return `${issued}.${expiry}.${hex(await crypto.subtle.sign("Ed25519", pair.privateKey, new TextEncoder().encode(body)))}`;
  };
  let started = 0, renewed = 0, probes = 0, proofs = 0, badBody = false, unhealthy = false;
  const container = {
    running: false, // Deliberately NO legacy SDK healthy state.
    getTcpPort(port) {
      assert.equal(port, 8000);
      return { fetch: async request => {
        const url = new URL(request.url);
        assert.equal(url.host, host);
        assert.equal(url.protocol, "http:");
        assert.equal(request.redirect, "manual");
        assert.equal(request.headers.get("x-readerpod-release-ticket"), null);
        assert.equal(request.headers.get("cookie"), null);
        if (url.pathname === "/v1/health") {
          assert.equal(request.headers.get("x-worker-secret"), null);
          if (++probes === 1) throw new Error("Port 8000 not listening");
          if (unhealthy) return new Response(null, { status: 503 });
          return Response.json({ status: "ok", service: "readerpod-backend", version: "0.7.0" });
        }
        assert.equal(url.pathname, "/v1/internal/release-ready");
        assert.equal(request.headers.get("x-worker-secret"), "fixture-service");
        assert.equal(url.searchParams.get("nonce"), nonce);
        ++proofs;
        return Response.json({ nonce, djangoSource: source, djangoArtifact: artifact, pendingMigrations: badBody ? 1 : 0,
          migrationLeafDigest: "sha256:" + "d".repeat(64), dbVendor: "postgresql" },
          { headers: { "Cache-Control": "private, no-store" } });
      } };
    }
  };
  const invoke = async (purpose, signedPurpose = purpose) => {
    const request = new Request(`https://${host}${route}?nonce=${nonce}`, { headers: {
      ...(purpose === "proof" ? {} : { "X-ReaderPod-Release-Purpose": purpose }),
      "X-ReaderPod-Release-Ticket": await ticket(signedPurpose), Cookie: "never-forward",
    } });
    return privateReleaseProbe(request, env, "fixture-service",
      async () => { throw new Error("native release must not use legacy waitForPort"); },
      (ready, nonceForRpc, secret) => {
        const params = structuredClone([ready, nonceForRpc, secret]);
        assert.deepEqual(params.map(x => typeof x), ["boolean", "string", "string"]);
        return nativeReleaseContainerFetch(container, host, ...params,
          async signal => { assert.equal(signal.aborted, false); ++started; container.running = true; },
          () => { ++renewed; });
      });
  };
  assert.equal((await invoke("proof", "ready")).status, 404);
  assert.equal((await invoke("proof", "native-proof")).status, 404);
  assert.equal((await invoke("ready", "proof")).status, 404);
  assert.equal((await invoke("native-proof", "proof")).status, 404);
  assert.equal((await invoke("native-proof", "ready")).status, 404);
  assert.equal((await invoke("proof", "ready")).status, 404);
  for (const malformed of ["http://untrusted.test/v1/internal/release-ready", "bad?nonce=" + nonce, nonce + "&extra=1"]) {
    const result = await nativeReleaseContainerFetch(container, host, false, malformed, "fixture-service",
      () => assert.fail("invalid input must not start the container"), () => assert.fail("invalid input must not forward"));
    assert.equal(result.status, 503);
  }
  assert.equal(started, 0);
  const warm = await invoke("ready");
  assert.equal(warm.status, 200);
  assert.equal(warm.headers.get("cache-control"), "private, no-store");
  assert.deepEqual(await warm.json(), { nonce, workerVersion: version });
  assert.deepEqual({ started, probes, proofs }, { started: 1, probes: 2, proofs: 0 });
  const proof = await invoke("native-proof");
  assert.equal(proof.status, 200);
  assert.equal((await proof.json()).djangoArtifact, artifact);
  assert.deepEqual({ started, renewed, proofs }, { started: 1, renewed: 2, proofs: 1 });
  badBody = true;
  assert.equal((await invoke("native-proof")).status, 503);
  unhealthy = true;
  const before = probes;
  assert.equal((await invoke("ready")).status, 503);
  assert.equal(probes, before + 1); // Never retry a real HTTP status.
});

test("native proof distinguishes wire HTTP 503, local timeout, and transport error without payload", async t => {
  const events = [];
  t.mock.method(console, "info", (label, info) => {
    if (label === "readerpod_release_native_tcp") events.push(info);
  });
  let controller = new AbortController();
  t.mock.method(AbortSignal, "timeout", ms => {
    assert.equal(ms, 31_000);
    return controller.signal;
  });
  const probe = async operation => {
    controller = new AbortController();
    const before = events.length;
    const container = { running: true, getTcpPort: port => {
      assert.equal(port, 8000);
      return { fetch: operation };
    } };
    const result = await nativeReleaseContainerFetch(container, "ops.example.test", false,
      "c".repeat(32), "fixture-private-marker", () => assert.fail("must not start for full proof"), () => {});
    assert.equal(events.length, before + 1);
    const [event] = events.slice(before);
    assert(Number.isSafeInteger(event.elapsed_ms) && event.elapsed_ms >= 0);
    assert(!JSON.stringify(event).includes("fixture-private-marker"));
    const { elapsed_ms, ...coarse } = event;
    return [result.status, coarse];
  };
  assert.deepEqual(await probe(async () => new Response(null, { status: 200 })),
    [200, { stage: "wire_response", status: 200, aborted: false }]);
  assert.deepEqual(await probe(async () => new Response(null, { status: 503 })),
    [503, { stage: "wire_response", status: 503, aborted: false }]);
  assert.deepEqual(await probe(async () => {
    controller.abort();
    throw new Error("fixture-private-marker");
  }), [503, { stage: "local_timeout" }]);
  assert.deepEqual(await probe(async () => { throw new Error("fixture-private-marker"); }),
    [503, { stage: "transport_error" }]);
});

test("a full native proof canceled before TCP does not attempt a fetch or log a wire result", async t => {
  const controller = new AbortController();
  const log = t.mock.method(console, "info", () => {});
  t.mock.method(AbortSignal, "timeout", () => controller.signal);
  let fetches = 0;
  const container = { running: true, getTcpPort: () => ({ fetch: async () => {
    ++fetches;
    return new Response(null, { status: 200 });
  } }) };
  const result = await nativeReleaseContainerFetch(container, "ops.example.test", false,
    "c".repeat(32), "fixture-private-marker", () => assert.fail("must not start for full proof"),
    () => controller.abort());
  assert.equal(result.status, 503);
  assert.equal(fetches, 0);
  assert.equal(log.mock.callCount(), 0);
});

test("cold and running instances need the exact Django health response on the first HTTP reply", async () => {
  const healthy = { status: "ok", service: "readerpod-backend", version: "0.7.0" };
  const replies = [
    ...[200, 201, 301, 404, 429, 500, 503].map(status => [status, healthy]),
    ...[null, {}, { ...healthy, status: "pending" }, { ...healthy, service: "other" },
      { ...healthy, version: "1.2" }, { ...healthy, detail: "pending" }].map(body => [200, body]),
  ];
  for (const running of [true, false]) {
    for (const [status, body] of replies) {
      const events = [];
      const container = {
        running,
        getTcpPort(port) {
          events.push(port);
          return { fetch: async request => {
            events.push([request.method, request.url, request.redirect]);
            return Response.json(body, { status });
          } };
        },
      };
      const result = await nativeReleaseContainerFetch(container, "ops.example.test", true, "", "",
        async () => { events.push("start"); container.running = true; },
        () => events.push("renew"));
      assert.deepEqual(events, [
        ...(running ? [] : ["start"]), "renew", 8000, ["GET", "http://ops.example.test/v1/health", "manual"],
      ]);
      if (status === 200 && body === healthy) {
        assert.equal(result.status, 200);
        assert.deepEqual(await result.json(), healthy);
      } else {
        assert.equal(result.status, 503);
        assert.equal(await result.text(), "");
      }
    }
  }
});
