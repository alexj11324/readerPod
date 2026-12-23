import assert from "node:assert/strict";
import test from "node:test";
import worker from "../index.ts";
import { useProductFixture } from "./authenticated-product-fixture.mjs";
import { DJANGO_MEMBERSHIP_HEADER } from "../revenuecat-membership.ts";

test("Django pay-gated requests use RevenueCat for the admitted owner and purchase environment", async t => {
  const subject = "membership-fixture-user";
  const secret = "membership-fixture-worker";
  const billingKey = "membership-fixture-revenuecat";
  const project = "proj8db184ba";
  const env = {
    INTERNAL_WORKER_SECRET: secret,
    REVENUECAT_DJANGO_READ_ONLY_API_KEY: billingKey,
    REVENUECAT_DJANGO_MEMBERSHIP_ENABLED: "true",
  };
  const calls = [];
  const forwarded = [];
  const auth = useProductFixture(t, {
    subject,
    backend: async request => {
      assert.equal(request.headers.get("X_ReaderPod_Membership"), null);
      const receipt = request.headers.get(DJANGO_MEMBERSHIP_HEADER);
      forwarded.push(new URL(request.url).pathname);
      if (!receipt) return Response.json({ unrelated: true });
      assert.equal(request.headers.get("X-ReaderPod-Api-User-Id"), subject);
      assert.equal(request.headers.get("X-Worker-Secret"), secret);
      return Response.json(JSON.parse(receipt));
    },
  });
  const later = Date.parse("2099-01-01T00:00:00Z");
  const product = "app.readerpod.pro.annual";
  function subscription({
    tier = "pro", environment = "production", givesAccess = true, status = "active",
    store = "app_store",
  } = {}) {
    const productId = store === "promotional" ? null : "prod_" + tier;
    return {
      object: "subscription",
      original_customer_id: "$RCAnonymousID:same-customer-alias",
      environment, gives_access: givesAccess, status, store,
      current_period_ends_at: later, ends_at: later, product_id: productId,
      entitlements: { items: [
        { lookup_key: tier, products: { items: productId ? [
          { id: "prod_unrelated", store_identifier: "not-this-product" },
          { id: productId, store_identifier: "app.readerpod." + tier + ".annual" },
        ] : [] } },
      ] },
    };
  }
  const page = (items, nextPage = null) => Response.json({ object: "list", items, next_page: nextPage });
  let provider = () => page([subscription()]);
  const originalFetch = globalThis.fetch;
  t.after(() => { globalThis.fetch = originalFetch; });
  globalThis.fetch = async (url, init) => {
    const target = new URL(url);
    assert.equal(target.origin, "https://api.revenuecat.com");
    assert.equal(target.pathname, `/v2/projects/${project}/customers/${subject}/subscriptions`);
    assert.equal(init.method ?? "GET", "GET");
    const headers = new Headers(init.headers);
    assert.equal(headers.get("Authorization"), "Bearer " + billingKey);
    assert.equal(headers.get("X-Is-Sandbox"), null);
    calls.push(target.searchParams.get("environment"));
    return provider(target);
  };

  function request(path, { method = "GET", signed = true, bindings = env, admission = false } = {}) {
    return worker.fetch(new Request("https://readerpod.invalid" + path, {
      method,
      headers: {
        ...(signed ? auth : {}),
        ...(admission ? { "X-ReaderPod-Billing-Admission": "v1" } : {}),
        [DJANGO_MEMBERSHIP_HEADER]: JSON.stringify({ tier: "pro" }),
        X_ReaderPod_Membership: JSON.stringify({ tier: "pro" }),
        "X-Is-Sandbox": "true",
        ...(method === "POST" ? { "Content-Type": "application/json" } : {}),
      },
      ...(method === "POST" ? { body: "{}" } : {}),
    }), bindings, { waitUntil() {} });
  }

  const self = "/v1/sync/entitlements/me";
  assert.equal((await request(self, { signed: false })).status, 401);
  assert.equal(calls.length, 0);
  for (const [method, path] of [
    ["GET", self],
    ["POST", "/v1/sync/entitlements/sync"],
    ["GET", "/v1/reader-audio/audio/quota"],
    ["POST", "/v1/reader-audio/audio/tracks"],
    ["POST", "/v1/reader-audio/audio/tracks/f1b0a427-bdfc-4494-84ef-a039d514fdba/segments/1/retry"],
    ["GET", "/v1/co-reader/co-reader/quota"],
    ["POST", "/v1/co-reader/co-reader/threads/f1b0a427-bdfc-4494-84ef-a039d514fdba/messages"],
    ["POST", "/v1/extended/audio/ai-podcasts"],
  ]) {
    const response = await request(path, { method });
    assert.equal(response.status, 200);
    const membership = await response.json();
    assert.equal(membership.tier, "pro");
    assert.equal(membership.product_id, product);
    assert.equal(response.headers.get("Cache-Control"), "private, no-store");
    assert.equal(calls.at(-1), "production");
  }

  provider = () => page([subscription({ environment: "sandbox" }), subscription({ tier: "plus" })]);
  assert.equal((await (await request(self)).json()).tier, "plus");
  const sandbox = { ...env, REVENUECAT_DJANGO_PURCHASE_ENVIRONMENT: "sandbox" };
  assert.equal((await (await request(self, { bindings: sandbox })).json()).tier, "pro");
  assert.equal(calls.at(-1), "sandbox");

  const beforeBilling = forwarded.length;
  assert.equal((await request(self, { admission: true, signed: false })).status, 401);
  const admission = await request(self, { admission: true });
  assert.equal(admission.headers.get("Cache-Control"), "private, no-store");
  assert.deepEqual(await admission.json(), { subject, environment: "production", tier: "plus", status: "active" });
  const sandboxAdmission = await request(self, { admission: true, bindings: sandbox });
  assert.deepEqual(await sandboxAdmission.json(), { subject, environment: "sandbox", tier: "pro", status: "active" });
  assert.equal(forwarded.length, beforeBilling);

  // Store offers and accepted billing grace use RevenueCat's actual access verdict.
  provider = () => page([subscription({ status: "trialing" })]);
  assert.equal((await (await request(self)).json()).tier, "pro");
  provider = () => page([subscription({ status: "expired", givesAccess: false }), subscription({ tier: "plus" })]);
  assert.equal((await (await request(self)).json()).tier, "plus");
  provider = () => page([subscription({ status: "in_grace_period" })]);
  assert.equal((await (await request(self)).json()).status, "grace_period");
  // #681. An explicit subscription end can fall on either side of the billing period end.
  const earlier = later - 86_400_000;
  const extended = later + 86_400_000;
  for (const [end, expected] of [[undefined, later], [null, later], [earlier, earlier], [extended, extended]]) {
    provider = () => page([{ ...subscription(), ends_at: end }]);
    const response = await request(self);
    assert.equal(response.status, 200);
    assert.equal((await response.json()).expires_at, new Date(expected).toISOString());
  }
  provider = target => target.searchParams.has("starting_after")
    ? page([subscription({ store: "promotional" })])
    : page([subscription({ tier: "plus" })], "?starting_after=cursor");
  const promotional = await (await request(self)).json();
  assert.equal(promotional.tier, "pro");
  assert.equal(promotional.product_id, null);

  provider = () => Response.json({
    object: "error", type: "resource_missing", message: "Could not find customer ID associated with this project",
  }, { status: 404 });
  assert.equal((await (await request(self)).json()).tier, "free");

  const count = forwarded.length;
  for (const error of [
    () => new Response(null, { status: 429 }),
    () => new Response(null, { status: 500 }),
    () => Response.json({ unexpected: {} }),
    () => new Response(null, { status: 404 }),
    () => Response.json({ type: "resource_missing", message: "Project not found" }, { status: 404 }),
    () => Response.json({ type: "authorization_error" }, { status: 403 }),
    () => { throw new Error("test provider timeout"); },
  ]) {
    provider = error;
    const response = await request(self);
    assert.equal(response.status, 503);
    assert.equal((await response.json()).error_code, "membership_unavailable");
  }
  assert.equal(forwarded.length, count);
  provider = () => page([subscription()]);
  assert.equal((await (await request(self)).json()).tier, "pro");
  const beforeOrdinaryRead = calls.length;
  const withoutKey = await request(self, {
    bindings: { ...env, REVENUECAT_DJANGO_READ_ONLY_API_KEY: undefined },
  });
  assert.equal(withoutKey.status, 503);
  assert.equal((await withoutKey.json()).error_code, "membership_unavailable");
  assert.deepEqual(await (await request(self, {
    bindings: { ...env, REVENUECAT_DJANGO_MEMBERSHIP_ENABLED: undefined },
  })).json(), { unrelated: true });
  const unrelated = await request("/v1/reader-audio/audio/tracks/f1b0a427-bdfc-4494-84ef-a039d514fdba");
  assert.deepEqual(await unrelated.json(), { unrelated: true });
  assert.equal(calls.length, beforeOrdinaryRead);

  // Live RevenueCat V2 /customers/{id}/subscriptions omits entitlement.products; resolve known
  // ReaderPod SKUs to public App Store identifiers without leaking internal prod* IDs, and fall
  // back to current_period_ends_at if ends_at is null.
  for (const [rcProductId, expectedStoreId, tier] of [
    ["prodccf07e272d", "app.readerpod.pro.annual", "pro"],
    ["prodf55253bdbf", "app.readerpod.pro.monthly", "pro"],
    ["prodc4022326c7", "app.readerpod.plus.annual", "plus"],
    ["prod8bad01ace2", "app.readerpod.plus.monthly", "plus"],
  ]) {
    provider = () => page([{
      object: "subscription",
      environment: "production",
      gives_access: true,
      status: "active",
      store: "app_store",
      product_id: rcProductId,
      current_period_ends_at: later,
      ends_at: null,
      entitlements: {
        object: "list",
        items: [
          { state: "active", object: "entitlement", id: "entl9e9451d569", lookup_key: "plus" },
          ...(tier === "pro"
            ? [{ state: "active", object: "entitlement", id: "entlc77f224f4a", lookup_key: "pro" }]
            : []),
        ],
      },
    }]);
    const liveShape = await (await request(self)).json();
    assert.equal(liveShape.tier, tier);
    assert.equal(liveShape.product_id, expectedStoreId);
    assert.equal(liveShape.expires_at, new Date(later).toISOString());
  }

  // Unknown internal RevenueCat product IDs never leak raw prod* IDs into the public schema.
  provider = () => page([{
    object: "subscription",
    environment: "production",
    gives_access: true,
    status: "active",
    store: "app_store",
    product_id: "prod_unmapped_future",
    current_period_ends_at: later,
    ends_at: later,
    entitlements: {
      object: "list",
      items: [{ state: "active", object: "entitlement", id: "entlc77f224f4a", lookup_key: "pro" }],
    },
  }]);
  const unmapped = await (await request(self)).json();
  assert.equal(unmapped.tier, "pro");
  assert.equal(unmapped.product_id, null);
});
