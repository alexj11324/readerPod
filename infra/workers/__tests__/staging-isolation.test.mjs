import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";

import {
  applyStagingEnvironmentIsolation,
  assertStagingDatabaseIsolation,
  createStagingReadOnlyOverlayBucket,
  isProdAuthoritativeZoneAKey,
  isPublicZoneAReadThroughKey,
} from "../staging-r2-overlay.ts";
import { verifiedRevenueCatMembership } from "../revenuecat-membership.ts";
import worker from "../index.ts";

function stripJsoncComments(raw) {
  let out = "";
  let inString = false;
  let escaped = false;
  for (let i = 0; i < raw.length; i += 1) {
    const ch = raw[i];
    const next = raw[i + 1];
    if (inString) {
      out += ch;
      if (escaped) {
        escaped = false;
      } else if (ch === "\\") {
        escaped = true;
      } else if (ch === '"') {
        inString = false;
      }
      continue;
    }
    if (ch === '"') {
      inString = true;
      out += ch;
      continue;
    }
    if (ch === "/" && next === "/") {
      while (i < raw.length && raw[i] !== "\n") i += 1;
      out += "\n";
      continue;
    }
    if (ch === "/" && next === "*") {
      i += 2;
      while (i < raw.length && !(raw[i] === "*" && raw[i + 1] === "/")) i += 1;
      i += 1;
      continue;
    }
    out += ch;
  }
  return out;
}

function makeMemoryR2(initial = {}) {
  const store = new Map(Object.entries(initial));
  const gets = [];
  const heads = [];
  const writes = [];
  const deletes = [];
  const lists = [];
  return {
    store,
    gets,
    heads,
    writes,
    deletes,
    lists,
    async get(key) {
      gets.push(key);
      if (!store.has(key)) return null;
      const val = store.get(key);
      return {
        key,
        size: val.length,
        uploaded: new Date("2026-12-19T00:00:00Z"),
        body: null,
        async text() { return val; },
        async json() { return JSON.parse(val); },
        async arrayBuffer() { return new TextEncoder().encode(val).buffer; },
      };
    },
    async head(key) {
      heads.push(key);
      if (!store.has(key)) return null;
      const val = store.get(key);
      return { key, size: val.length, uploaded: new Date("2026-12-19T00:00:00Z") };
    },
    async put(key, value) {
      writes.push(key);
      store.set(key, typeof value === "string" ? value : String(value));
      return { key };
    },
    async delete(keys) {
      const arr = Array.isArray(keys) ? keys : [keys];
      for (const k of arr) {
        deletes.push(k);
        store.delete(k);
      }
    },
    async list(opts) {
      lists.push(opts || {});
      return {
        objects: [...store.keys()]
          .filter((k) => !opts?.prefix || k.startsWith(opts.prefix))
          .map((key) => ({ key, uploaded: new Date("2026-12-19T00:00:00Z") })),
        truncated: false,
      };
    },
  };
}

test("wrangler.staging.jsonc enforces zero scraping crons, sandbox billing, and isolated storage", () => {
  const configPath = path.resolve(import.meta.dirname, "../../wrangler.staging.jsonc");
  const raw = fs.readFileSync(configPath, "utf8");
  const cfg = JSON.parse(stripJsoncComments(raw));

  assert.equal(cfg.name, "readerpod-staging");
  assert.equal(cfg.main, "workers/index.ts");
  assert.equal(cfg.triggers, undefined, "Staging must never register scheduled scraping Crons");
  assert.equal(cfg.queues, undefined, "Staging must never attach to production Cloudflare Queues");
  assert.equal(cfg.vars.READERPOD_ENVIRONMENT, "staging");
  assert.equal(cfg.vars.STAGING_EXPECTED_DB_BRANCH_HOST_SUBSTRING, "11y9icfa49xj");
  assert.equal(
    cfg.vars.REVENUECAT_DJANGO_PURCHASE_ENVIRONMENT,
    "sandbox",
    "Staging must stay pinned to RevenueCat sandbox purchases"
  );
  assert.equal(
    cfg.vars.REVENUECAT_DJANGO_MEMBERSHIP_ENABLED,
    "true",
    "Staging must persist RevenueCat V2 Django membership verification enabled"
  );
  assert.equal(cfg.vars.DISCOVER_PUBLIC_READING, "true");
  assert.equal(
    cfg.vars.DISCOVER_READ_ONLY_PUBLICATION,
    "true",
    "Staging must enable DISCOVER_READ_ONLY_PUBLICATION=true to serve Prod's audited current.json without falling back to the 19-domain legacy whitelist"
  );
  assert.equal(
    cfg.vars.DISCOVER_AUTOMATIC_READING,
    "false",
    "Staging must keep DISCOVER_AUTOMATIC_READING=false so it reads Prod's audited Zone A R2 read-only instead of 503ing against empty staging Postgres"
  );
  assert.equal(cfg.vars.DISCOVER_DAILY_AUTHOR_RSS, "false");
  assert.equal(cfg.vars.DISCOVER_MANUAL_COLLECTION_ENABLED, "false");
  assert.equal(cfg.vars.FIRECRAWL_DAILY_ENABLED, "false");
  assert.equal(cfg.vars.CLOUDFLARE_R2_BUCKET, "readerpod-staging-content");

  const djangoContainer = cfg.containers.find((c) => c.class_name === "DjangoBackendContainer");
  assert.equal(
    djangoContainer?.image,
    "registry.cloudflare.com/d8f6630c7869111a5139bc5ed4d24ace/readerpod-edge-gateway-djangobackendcontainer@sha256:7eed919284ff6a8a845f7da4f47b1cfadf86db57d10d87345e46fe9ad0bd7593",
    "Staging DjangoBackendContainer must be pinned to the latest verified main Prod digest"
  );

  // Prod wrangler.jsonc MUST stay DISCOVER_AUTOMATIC_READING="true"
  const prodConfigPath = path.resolve(import.meta.dirname, "../../wrangler.jsonc");
  const prodCfg = JSON.parse(stripJsoncComments(fs.readFileSync(prodConfigPath, "utf8")));
  assert.equal(prodCfg.vars.DISCOVER_AUTOMATIC_READING, "true");

  const contentBucket = cfg.r2_buckets.find((b) => b.binding === "CONTENT_BUCKET");
  const prodOverlay = cfg.r2_buckets.find((b) => b.binding === "PROD_PUBLIC_CONTENT_BUCKET");
  assert.equal(contentBucket?.bucket_name, "readerpod-staging-content");
  assert.equal(prodOverlay?.bucket_name, "readerpod-content");
});

test("Zone A read-through allowlist permits only public corpus keys and rejects user/private keys", () => {
  assert.equal(isPublicZoneAReadThroughKey("discover/catalog_v1.json"), true);
  assert.equal(isPublicZoneAReadThroughKey("discover/publication/v1/current.json"), true);
  assert.equal(isPublicZoneAReadThroughKey("discover/source-state/v1.json"), true);
  assert.equal(isPublicZoneAReadThroughKey("discover/rss-only/v1.json"), true);
  assert.equal(isPublicZoneAReadThroughKey("discover/policy/v1/operating-policy.json"), true);
  assert.equal(isPublicZoneAReadThroughKey("cache/discover-public/v1/abc123"), true);
  assert.equal(isPublicZoneAReadThroughKey("cache/voice-previews/v1/fish/ava/en.mp3"), true);
  assert.equal(isPublicZoneAReadThroughKey("authors/by-id/auth_1.json"), true);
  assert.equal(isPublicZoneAReadThroughKey("publishers/by-domain/quantamagazine.org.json"), true);
  assert.equal(isPublicZoneAReadThroughKey("publishers/assets/logo.png"), true);
  assert.equal(isPublicZoneAReadThroughKey("feeds/directory-live/v2.json"), true);
  assert.equal(isPublicZoneAReadThroughKey("feeds/directory-live/v2-domain-index.json"), true);

  // Per-user personalization signals & Zone B/C private content MUST fail closed
  assert.equal(isPublicZoneAReadThroughKey("discover/signals/user_prod_123.json"), false);
  assert.equal(isPublicZoneAReadThroughKey("users/user_prod_123/article.md"), false);
  assert.equal(isPublicZoneAReadThroughKey("private/highlights.json"), false);
  assert.equal(isPublicZoneAReadThroughKey("pdfs/doc_1.pdf"), false);
  assert.equal(isPublicZoneAReadThroughKey("sync/snapshot.json"), false);
  assert.equal(isPublicZoneAReadThroughKey("discover/publication/v1/../../signals/user_1.json"), false);
  assert.equal(isPublicZoneAReadThroughKey("feeds/directory-live/../../users/user_1.json"), false);
  assert.equal(isPublicZoneAReadThroughKey("/discover/catalog_v1.json"), false);
});

test("createStagingReadOnlyOverlayBucket never writes/deletes/lists prod and isolates user signals", async () => {
  const staging = makeMemoryR2({
    "discover/signals/user_stage.json": JSON.stringify({ user_id: "user_stage", topic_weights: { ai: 3 } }),
  });
  const prod = makeMemoryR2({
    "discover/catalog_v1.json": JSON.stringify({ items: [{ title: "Prod Live Essay" }] }),
    "discover/signals/user_prod.json": JSON.stringify({ user_id: "user_prod", secret: true }),
    "users/user_prod/private.md": "PRIVATE PROD BODY",
  });

  const overlay = createStagingReadOnlyOverlayBucket(staging, prod);

  // 1. Reads Zone A public catalog seamlessly from prod
  const catalogObj = await overlay.get("discover/catalog_v1.json");
  assert.ok(catalogObj);
  assert.deepEqual(await catalogObj.json(), { items: [{ title: "Prod Live Essay" }] });

  // 2. Blocks Zone B/C private prod keys completely
  assert.equal(await overlay.get("discover/signals/user_prod.json"), null);
  assert.equal(await overlay.head("discover/signals/user_prod.json"), null);
  assert.equal(await overlay.get("users/user_prod/private.md"), null);

  // 3. Staging user signals read & write strictly inside staging bucket
  const stageSig = await overlay.get("discover/signals/user_stage.json");
  assert.equal((await stageSig.json()).user_id, "user_stage");

  await overlay.put("discover/catalog_v1.json", JSON.stringify({ items: [{ title: "Stage Override" }] }));
  await overlay.put("discover/signals/user_stage.json", JSON.stringify({ user_id: "user_stage", topic_weights: { science: 5 } }));
  await overlay.delete("discover/catalog_v1.json");
  const listed = await overlay.list({ prefix: "discover/" });

  assert.equal(prod.writes.length, 0, "Staging overlay must NEVER write to prod R2");
  assert.equal(prod.deletes.length, 0, "Staging overlay must NEVER delete from prod R2");
  assert.equal(prod.lists.length, 0, "Staging overlay must NEVER list prod R2");
  assert.deepEqual(listed.objects.map((o) => o.key), ["discover/signals/user_stage.json"]);

  // After deleting staging override, falls back cleanly to untouched prod catalog
  const restoredCatalog = await overlay.get("discover/catalog_v1.json");
  assert.deepEqual(await restoredCatalog.json(), { items: [{ title: "Prod Live Essay" }] });
});

test("Prod-authoritative Zone A prefixes read/head Prod R2 first without redundant staging round-trips or shadow pollution", async () => {
  // Verify predicate boundaries + fail-closed traversal handling
  assert.equal(isProdAuthoritativeZoneAKey("discover/publication/v1/current.json"), true);
  assert.equal(isProdAuthoritativeZoneAKey("cache/discover-public/v1/deadbeef"), true);
  assert.equal(isProdAuthoritativeZoneAKey("feeds/directory-live/v2.json"), true);
  assert.equal(isProdAuthoritativeZoneAKey("feeds/directory-live/v2-domain-index.json"), true);

  assert.equal(isProdAuthoritativeZoneAKey("users/user_1/article.md"), false);
  assert.equal(isProdAuthoritativeZoneAKey("cache/tts/fish/voice.mp3"), false);
  assert.equal(isProdAuthoritativeZoneAKey("discover/signals/user_1.json"), false);
  assert.equal(isProdAuthoritativeZoneAKey("discover/publication/v1/../../users/user_1.json"), false);
  assert.equal(isProdAuthoritativeZoneAKey("feeds/directory-live/../../users/user_1.json"), false);
  assert.equal(isProdAuthoritativeZoneAKey("authors/by-id/auth_1.json"), false);

  const staging = makeMemoryR2({
    "feeds/directory-live/v2.json": JSON.stringify({ source: "partial_staging_cold_bootstrap" }),
    "discover/publication/v1/current.json": JSON.stringify({ source: "stale_staging_shadow" }),
    "cache/discover-public/v1/staging-only-proof": JSON.stringify({ ok: true }),
    "users/stage_user/private.md": "STAGE PRIVATE",
    "cache/tts/stage_voice.mp3": "STAGE TTS",
  });
  const prod = makeMemoryR2({
    "feeds/directory-live/v2.json": JSON.stringify({ source: "authoritative_prod_directory" }),
    "discover/publication/v1/current.json": JSON.stringify({ source: "authoritative_prod_publication" }),
    "cache/discover-public/v1/prod-proof-1": JSON.stringify({ ok: true }),
    "users/prod_user/private.md": "PROD PRIVATE MUST NEVER LEAK",
    "cache/tts/prod_voice.mp3": "PROD TTS MUST NEVER LEAK",
  });

  const overlay = createStagingReadOnlyOverlayBucket(staging, prod);

  // 1. Prod-authoritative GET reads Prod FIRST -> 0 staging GETs, Prod wins over staging shadow
  const dirObj = await overlay.get("feeds/directory-live/v2.json");
  assert.deepEqual(await dirObj.json(), { source: "authoritative_prod_directory" });
  const pubObj = await overlay.get("discover/publication/v1/current.json");
  assert.deepEqual(await pubObj.json(), { source: "authoritative_prod_publication" });
  assert.equal(staging.gets.length, 0, "Prod-authoritative GET hits must not incur a staging R2 round-trip");
  assert.deepEqual(prod.gets, ["feeds/directory-live/v2.json", "discover/publication/v1/current.json"]);

  // 2. Prod-authoritative HEAD (Discover proofs) reads Prod FIRST -> 0 staging HEADs when present in Prod
  const prodProofHead = await overlay.head("cache/discover-public/v1/prod-proof-1");
  assert.ok(prodProofHead);
  assert.equal(staging.heads.length, 0, "Prod-authoritative HEAD hits must not double-trip staging R2");
  assert.deepEqual(prod.heads, ["cache/discover-public/v1/prod-proof-1"]);

  // 3. Falls back to staging ONLY when absent in Prod
  const stageOnlyHead = await overlay.head("cache/discover-public/v1/staging-only-proof");
  assert.ok(stageOnlyHead);
  assert.deepEqual(prod.heads, [
    "cache/discover-public/v1/prod-proof-1",
    "cache/discover-public/v1/staging-only-proof",
  ]);
  assert.deepEqual(staging.heads, ["cache/discover-public/v1/staging-only-proof"]);

  // 4. Private/writable staging prefixes remain strictly isolated to stagingBucket only
  const prodGetsBeforePrivate = prod.gets.length;
  const prodHeadsBeforePrivate = prod.heads.length;
  assert.equal(await (await overlay.get("users/stage_user/private.md")).text(), "STAGE PRIVATE");
  assert.equal(await (await overlay.get("cache/tts/stage_voice.mp3")).text(), "STAGE TTS");
  assert.equal(await overlay.get("users/prod_user/private.md"), null);
  assert.equal(await overlay.head("users/prod_user/private.md"), null);
  assert.equal(await overlay.get("cache/tts/prod_voice.mp3"), null);
  assert.equal(await overlay.head("cache/tts/prod_voice.mp3"), null);
  assert.equal(prod.gets.length, prodGetsBeforePrivate, "Private staging prefixes must never GET Prod R2");
  assert.equal(prod.heads.length, prodHeadsBeforePrivate, "Private staging prefixes must never HEAD Prod R2");
});

test("assertStagingDatabaseIsolation fails closed if staging points at non-staging PlanetScale branch", () => {
  // Real PlanetScale Postgres username-encoded branch ID (`<role>.<branch_id>@...pg.psdb.cloud`)
  assert.doesNotThrow(() =>
    assertStagingDatabaseIsolation({
      READERPOD_ENVIRONMENT: "staging",
      STAGING_EXPECTED_DB_BRANCH_HOST_SUBSTRING: "11y9icfa49xj",
      DATABASE_URL: "postgresql://postgres.11y9icfa49xj:pass@us-east-4.pg.psdb.cloud/postgres?sslmode=verify-full",
    })
  );

  // Dedicated host-encoded branch ID
  assert.doesNotThrow(() =>
    assertStagingDatabaseIsolation({
      READERPOD_ENVIRONMENT: "staging",
      STAGING_EXPECTED_DB_BRANCH_HOST_SUBSTRING: "11y9icfa49xj",
      DATABASE_URL: "postgresql://user:pass@11y9icfa49xj.us-east-4.pg.psdb.cloud/postgres?sslmode=verify-full",
    })
  );

  // Rejects PlanetScale production `main` branch username
  assert.throws(
    () =>
      assertStagingDatabaseIsolation({
        READERPOD_ENVIRONMENT: "staging",
        STAGING_EXPECTED_DB_BRANCH_HOST_SUBSTRING: "11y9icfa49xj",
        DATABASE_URL: "postgresql://postgres.5ta06fo7s4ua:pass@us-east-4.pg.psdb.cloud/postgres?sslmode=verify-full",
      }),
    /Staging safety guard: refusing to boot staging Django container/
  );

  assert.throws(
    () =>
      assertStagingDatabaseIsolation({
        READERPOD_ENVIRONMENT: "staging",
        STAGING_EXPECTED_DB_BRANCH_HOST_SUBSTRING: "11y9icfa49xj",
        DATABASE_URL: "postgresql://user:pass@5ta06fo7s4ua.us-east-4.pg.psdb.cloud/postgres?sslmode=verify-full",
      }),
    /Staging safety guard: refusing to boot staging Django container/
  );

  assert.throws(
    () =>
      assertStagingDatabaseIsolation({
        READERPOD_ENVIRONMENT: "staging",
        STAGING_EXPECTED_DB_BRANCH_HOST_SUBSTRING: "",
        DATABASE_URL: "postgresql://user:pass@11y9icfa49xj.us-east-4.pg.psdb.cloud/postgres",
      }),
    /STAGING_EXPECTED_DB_BRANCH_HOST_SUBSTRING must be configured/
  );

  // Production environment is unaffected
  assert.doesNotThrow(() =>
    assertStagingDatabaseIsolation({
      READERPOD_ENVIRONMENT: "production",
      DATABASE_URL: "postgresql://user:pass@5ta06fo7s4ua.us-east-4.pg.psdb.cloud/postgres",
    })
  );
});

test("staging worker scheduled() is a guaranteed no-op and /health reports staging environment", async () => {
  let rssSendCalls = 0;
  const env = {
    READERPOD_ENVIRONMENT: "staging",
    RSS_QUEUE: {
      async send() {
        rssSendCalls += 1;
      },
      async sendBatch() {
        rssSendCalls += 1;
      },
    },
    CONTENT_BUCKET: makeMemoryR2(),
    PROD_PUBLIC_CONTENT_BUCKET: makeMemoryR2(),
  };

  await worker.scheduled({ cron: "*/15 * * * *", scheduledTime: Date.parse("2026-12-19T05:00:00Z") }, env, {
    waitUntil() {},
  });
  assert.equal(rssSendCalls, 0, "Staging scheduled() must never enqueue RSS/Discover scraping jobs");

  const healthRes = await worker.fetch(new Request("https://readerpod-staging.orvilo-preview.workers.dev/health"), env, {
    waitUntil() {},
  });
  assert.equal(healthRes.status, 200);
  const body = await healthRes.json();
  assert.equal(body.environment, "staging");

  // Production env passes through untouched
  const prodEnv = { CONTENT_BUCKET: makeMemoryR2(), PROD_PUBLIC_CONTENT_BUCKET: makeMemoryR2() };
  assert.equal(applyStagingEnvironmentIsolation(prodEnv), prodEnv);
});

test("verifiedRevenueCatMembership accepts dev_pro/dev_plus Test Store entitlements ONLY in sandbox", async () => {
  const testStorePayload = {
    items: [
      {
        environment: "sandbox",
        gives_access: true,
        status: "active",
        product_id: "prodcd510f0b67",
        current_period_ends_at: Date.parse("2027-12-19T00:00:00Z"),
        entitlements: {
          items: [{ lookup_key: "dev_pro" }],
        },
      },
    ],
    next_page: null,
  };

  const sandboxMembership = await verifiedRevenueCatMembership(
    "user_dev_123",
    "sk_read_only_fixture",
    "sandbox",
    async () => new Response(JSON.stringify(testStorePayload), { status: 200 })
  );
  assert.equal(sandboxMembership?.tier, "pro");
  assert.equal(sandboxMembership?.status, "active");
  assert.equal(sandboxMembership?.product_id, "app.readerpod.ios.dev.pro.annual");

  // Production MUST fail closed against dev_pro / dev_plus even if mislabeled as production
  const prodMislabelled = {
    items: [
      {
        ...testStorePayload.items[0],
        environment: "production",
      },
    ],
    next_page: null,
  };
  const prodMembership = await verifiedRevenueCatMembership(
    "user_dev_123",
    "sk_read_only_fixture",
    "production",
    async () => new Response(JSON.stringify(prodMislabelled), { status: 200 })
  );
  assert.equal(prodMembership?.tier, "free");
  assert.equal(prodMembership?.product_id, null);
});
