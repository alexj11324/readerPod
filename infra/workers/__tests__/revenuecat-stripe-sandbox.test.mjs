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
