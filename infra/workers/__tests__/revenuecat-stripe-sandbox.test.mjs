import assert from "node:assert/strict";
import test from "node:test";
import { verifiedRevenueCatMembership } from "../revenuecat-membership.ts";

const fixture = ({
  env = "sandbox", store = "stripe", access = true, tier = "pro",
} = {}) => ({
  environment: env, store, gives_access: access, product_id: "prod_fixture",
  entitlements: { items: [{ lookup_key: "web_sandbox_" + tier }] },
  ends_at: Date.parse("2099-01-01Z"), status: access ? "active" : "expired",
});
const read = (e, items) => verifiedRevenueCatMembership(
  "user_qa", "test_only", e, async (url) => {
    assert.equal(new URL(url).searchParams.get("environment"), e);
    return Response.json({ items });
  },
);

test("Stripe sandbox verifies both tier mappings separately and only while provider gives access", async () => {
  assert.equal((await read("sandbox", [fixture()])).tier, "pro");
  assert.equal((await read("sandbox", [fixture({ tier: "plus" })])).tier, "plus");
  assert.equal((await read("sandbox", [fixture({ access: false })])).tier, "free");
});
test("test entitlements in wrong store or environment never grant access", async () => {
  assert.equal((await read("production", [fixture()])).tier, "free");
  assert.equal((await read("production", [fixture({ env: "production" })])).tier, "free");
  assert.equal((await read("sandbox", [fixture({ store: "app_store" })])).tier, "free");
});
test("an unrelated Stripe sandbox purchase does not remove a verified Apple membership", async () => {
  const apple = {
    environment: "production", store: "app_store", gives_access: true,
    entitlements: { items: [{ lookup_key: "pro" }] },
  };
  assert.equal((await read("production", [fixture({ access: false }), apple])).tier, "pro");
});

test("production Stripe lifecycle follows only provider access and does not replace independently paid Apple access", async () => {
  const stripe = {
    environment: "production", store: "stripe", gives_access: true, status: "active",
    product_id: "prod_web_pro", entitlements: { items: [{ lookup_key: "pro" }] },
    current_period_ends_at: Date.parse("2099-01-01T00:00:00Z"),
  };
  const apple = {
    environment: "production", store: "app_store", gives_access: true, status: "active",
    entitlements: { items: [{ lookup_key: "plus" }] },
  };
  assert.equal((await read("production", [{ ...stripe, status: "incomplete", gives_access: false }])).tier, "free");
  assert.equal((await read("production", [stripe, apple])).tier, "pro");
  const renewed = { ...stripe, current_period_ends_at: Date.parse("2099-02-01T00:00:00Z") };
  assert.equal((await read("production", [renewed])).expires_at, "2099-02-01T00:00:00.000Z");
  const ended = { ...stripe, gives_access: false, status: "expired" };
  assert.equal((await read("production", [ended, apple])).tier, "plus");
  assert.equal((await read("production", [ended])).tier, "free");
  assert.equal((await read("sandbox", [stripe])).tier, "free");
});
