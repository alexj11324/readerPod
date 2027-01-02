import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";

import worker, { DjangoBackendContainer, setContainerFetchForTests } from "../index.ts";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const INFRA_DIR = path.resolve(__dirname, "../..");

describe("DjangoBackendContainer R2 & Migration Readiness Wiring", () => {
  it("DjangoBackendContainer probes Django's /v1/health route on port readiness instead of 404 root", () => {
    const container = new DjangoBackendContainer({}, {});
    assert.equal(container.defaultPort, 8000);
    assert.equal(container.pingEndpoint, "localhost/v1/health");
  });

  it("worker.fetch forwards the exact same X-Request-Id to Django that it returns to the client", async () => {
    const seenForwardIds = [];
    setContainerFetchForTests(async (req) => {
      seenForwardIds.push(req.headers.get("X-Request-Id"));
      return Response.json({ status: "ok", service: "readerpod-backend", version: "0.7.0" });
    });
    try {
      const env = { DJANGO_BACKEND: {} };
      const ctx = { waitUntil() {} };

      // 1. Missing X-Request-Id: generated UUID must match between Worker response and Django forward
      const generatedResp = await worker.fetch(new Request("https://api.readerpod.app/v1/health"), env, ctx);
      assert.equal(generatedResp.status, 200);
      const generatedClientId = generatedResp.headers.get("X-Request-Id");
      assert.match(generatedClientId ?? "", /^[0-9a-f-]{36}$/i);
      assert.equal(seenForwardIds[0], generatedClientId);

      // 2. Valid incoming X-Request-Id: preserved identically across both hops
      const explicitResp = await worker.fetch(
        new Request("https://api.readerpod.app/v1/health", { headers: { "X-Request-Id": "req-hop-trace-001" } }),
        env,
        ctx
      );
      assert.equal(explicitResp.headers.get("X-Request-Id"), "req-hop-trace-001");
      assert.equal(seenForwardIds[1], "req-hop-trace-001");

      // 3. Unsafe incoming X-Request-Id: sanitized once into one shared UUID across both hops
      const unsafeResp = await worker.fetch(
        new Request("https://api.readerpod.app/v1/health", {
          headers: { "X-Request-Id": "eyJhbGciOiJIUzI1NiJ9.payload.sig" },
        }),
        env,
        ctx
      );
      const sanitizedClientId = unsafeResp.headers.get("X-Request-Id");
      assert.match(sanitizedClientId ?? "", /^[0-9a-f-]{36}$/i);
      assert.equal(seenForwardIds[2], sanitizedClientId);
    } finally {
      setContainerFetchForTests(null);
    }
  });

  it("wrangler.jsonc declares CLOUDFLARE_R2_ENDPOINT matching CF_ACCOUNT_ID", () => {
    const wranglerRaw = fs.readFileSync(path.join(INFRA_DIR, "wrangler.jsonc"), "utf8");
    const parsed = JSON.parse(wranglerRaw);
    const accountId = parsed.vars?.CF_ACCOUNT_ID;
    assert.ok(accountId, "CF_ACCOUNT_ID must be defined in wrangler.jsonc");
    assert.equal(
      parsed.vars?.CLOUDFLARE_R2_ENDPOINT,
      `https://${accountId}.r2.cloudflarestorage.com`,
      "CLOUDFLARE_R2_ENDPOINT must be configured in wrangler.jsonc vars"
    );
    assert.equal(parsed.vars?.CLOUDFLARE_R2_BUCKET, "readerpod-content");
  });

  it("DjangoBackendContainer forwards DATABASE_URL and all R2 S3 credentials to container envVars", () => {
    const container = new DjangoBackendContainer(
      {},
      {
        CF_ACCOUNT_ID: "d8f6630c7869111a5139bc5ed4d24ace",
        CLOUDFLARE_R2_BUCKET: "readerpod-content",
        CLOUDFLARE_R2_ENDPOINT: "https://d8f6630c7869111a5139bc5ed4d24ace.r2.cloudflarestorage.com",
        CLOUDFLARE_R2_ACCESS_KEY_ID: "r2-test-key-id",
        CLOUDFLARE_R2_SECRET_ACCESS_KEY: "r2-test-secret",
        DATABASE_URL: "postgres://user:pass@gcp-us-east4-1.pg.psdb.cloud/postgres?sslmode=require",
        DJANGO_AUTO_MIGRATE: "false",
      }
    );
    assert.equal(
      container.envVars.CLOUDFLARE_R2_ENDPOINT,
      "https://d8f6630c7869111a5139bc5ed4d24ace.r2.cloudflarestorage.com"
    );
    assert.equal(container.envVars.CLOUDFLARE_R2_ACCESS_KEY_ID, "r2-test-key-id");
    assert.equal(container.envVars.CLOUDFLARE_R2_SECRET_ACCESS_KEY, "r2-test-secret");
    assert.equal(container.envVars.CLOUDFLARE_R2_BUCKET, "readerpod-content");
    assert.equal(
      container.envVars.DATABASE_URL,
      "postgres://user:pass@gcp-us-east4-1.pg.psdb.cloud/postgres?sslmode=require"
    );
    assert.equal(container.envVars.DJANGO_AUTO_MIGRATE, "false");
    assert.equal(container.envVars.DJANGO_DEBUG, "false");
  });

  it("DjangoBackendContainer fails closed with DEBUG false unless explicitly overridden", () => {
    const container = new DjangoBackendContainer({}, {});
    assert.equal(container.envVars.DJANGO_DEBUG, "false");
    const debugContainer = new DjangoBackendContainer({}, { DJANGO_DEBUG: "true" });
    assert.equal(debugContainer.envVars.DJANGO_DEBUG, "true");
  });

  it("passes only the current deployment's native Vertex project to Django", () => {
    const isolated = new DjangoBackendContainer({}, {});
    const configured = new DjangoBackendContainer({}, { VERTEX_PROJECT_ID: "isolated-vertex-project" });
    assert.equal(isolated.envVars.VERTEX_PROJECT_ID, undefined);
    assert.equal(configured.envVars.VERTEX_PROJECT_ID, "isolated-vertex-project");
  });

  it("DjangoBackendContainer forwards DJANGO_SECRET_KEY when configured", () => {
    const container = new DjangoBackendContainer({}, { DJANGO_SECRET_KEY: "test-django-secret" });
    assert.equal(container.envVars.DJANGO_SECRET_KEY, "test-django-secret");
  });

  it("DjangoBackendContainer forwards EMAIL_WORKER_SECRET and READERPOD_NEWSLETTER_DOMAIN when configured", () => {
    const container = new DjangoBackendContainer(
      {},
      {
        EMAIL_WORKER_SECRET: "synthetic-email-secret",
        READERPOD_NEWSLETTER_DOMAIN: "mail.getreaderpod.app",
      }
    );
    assert.equal(container.envVars.EMAIL_WORKER_SECRET, "synthetic-email-secret");
    assert.equal(container.envVars.READERPOD_NEWSLETTER_DOMAIN, "mail.getreaderpod.app");

    const wranglerText = fs.readFileSync(path.join(INFRA_DIR, "wrangler.jsonc"), "utf8");
    assert.match(wranglerText, /"READERPOD_NEWSLETTER_DOMAIN"\s*:\s*"mail\.getreaderpod\.app"/);
  });

  it("DjangoBackendContainer derives CLOUDFLARE_R2_ENDPOINT from CF_ACCOUNT_ID when omitted", () => {
    const container = new DjangoBackendContainer(
      {},
      {
        CF_ACCOUNT_ID: "abc123account",
      }
    );
    assert.equal(
      container.envVars.CLOUDFLARE_R2_ENDPOINT,
      "https://abc123account.r2.cloudflarestorage.com"
    );
  });

  it("Dockerfile installs and runs entrypoint.sh without synchronous cold-boot django.setup()", () => {
    const dockerfile = fs.readFileSync(path.join(INFRA_DIR, "containers", "Dockerfile"), "utf8");
    const entrypointPath = path.join(INFRA_DIR, "containers", "entrypoint.sh");
    assert.ok(fs.existsSync(entrypointPath), "infra/containers/entrypoint.sh must exist");
    assert.match(dockerfile, /COPY infra\/containers\/entrypoint\.sh \/app\/entrypoint\.sh/);
    assert.match(dockerfile, /CMD \["\/app\/entrypoint\.sh"\]/);

    const entrypoint = fs.readFileSync(entrypointPath, "utf8");
    const activeLines = entrypoint
      .split("\n")
      .filter((line) => !line.trimStart().startsWith("#"))
      .join("\n");
    assert.match(
      activeLines,
      /ensure_db_migrations --apply/,
      "entrypoint.sh must preserve opt-in DJANGO_AUTO_MIGRATE=true migration path"
    );
    assert.doesNotMatch(
      activeLines,
      /django\.setup\(/,
      "entrypoint.sh must NOT run synchronous django.setup() on default cold boot (adds ~15s on 0.0625 vCPU)"
    );
    assert.match(
      activeLines,
      /exec "\$\{GUNICORN_BIN\}" readerpod\.wsgi:application/,
      "entrypoint.sh must exec Gunicorn directly"
    );
  });

  it("publishes with existing Cloudflare secrets and no database or secret writes", () => {
    const workflow = fs.readFileSync(path.resolve(INFRA_DIR, "..", ".github", "workflows", "backend-ci.yml"), "utf8");
    const publish = workflow.split("\n  publish-backend:")[1];
    assert.match(publish, /^    environment: production$/m);
    assert.match(publish, /CLOUDFLARE_API_TOKEN:\s+\$\{\{ secrets\.CLOUDFLARE_API_TOKEN \}\}/);
    assert.doesNotMatch(publish, /SECRET_KEY|secrets? put|--keep-vars|manage\.py|ensure_db_migrations|\/v1\/health/);
    const vars = JSON.parse(fs.readFileSync(path.join(INFRA_DIR, "wrangler.jsonc"), "utf8")).vars;
    assert.notEqual(vars.DJANGO_DEBUG, "true");
    assert.notEqual(vars.DJANGO_AUTO_MIGRATE, "true");
  });

  it("pending migrations stay outside the ordinary publish lane across later merges", () => {
    const workflow = fs.readFileSync(path.resolve(INFRA_DIR, "..", ".github", "workflows", "backend-ci.yml"), "utf8");
    assert.match(workflow, /APPLIED_MIGRATION_SOURCE: [a-f0-9]{40}/);
    assert.match(workflow, /git diff --quiet "\$APPLIED_MIGRATION_SOURCE" "\$GITHUB_SHA" -- ':\(glob\)backend\/\*\*\/migrations\/\*\*'/);
    assert.match(workflow, /needs\.changes\.outputs\.should_publish == 'true'/);
    assert.doesNotMatch(workflow.split("\n  publish-backend:")[1], /PROD_DATABASE_URL|manage\.py migrate/);
  });
});

it("optional storage, database and mail settings stay isolated across successive container starts", () => {
  const settings = {
    CF_ACCOUNT_ID: "fixture-account", CLOUDFLARE_R2_ENDPOINT: "https://storage.example.org",
    CLOUDFLARE_R2_ACCESS_KEY_ID: "fixture-key", CLOUDFLARE_R2_SECRET_ACCESS_KEY: "fixture-value",
    DATABASE_URL: "postgres://localhost/fixture", EMAIL_WORKER_SECRET: "synthetic-inbound",
    READERPOD_NEWSLETTER_DOMAIN: "mail.getreaderpod.app", DJANGO_DEBUG: "false",
  };
  const keys = Object.keys(settings);
  for (let mask = 0; mask < (1 << keys.length); mask++) {
    const input = Object.fromEntries(keys.filter((_, i) => mask & (1 << i)).map(key => [key, settings[key]]));
    const vars = new DjangoBackendContainer({}, input).envVars;
    const fallback = input.CF_ACCOUNT_ID ? "https://fixture-account.r2.cloudflarestorage.com" : undefined;
    assert.equal(vars.CLOUDFLARE_R2_ENDPOINT, input.CLOUDFLARE_R2_ENDPOINT ?? fallback);
    assert.equal(vars.DJANGO_DEBUG, "false");
    assert.notEqual(vars.DJANGO_AUTO_MIGRATE, "true");
    for (const key of keys.filter(key => !["CLOUDFLARE_R2_ENDPOINT", "DJANGO_DEBUG"].includes(key))) {
      assert.equal(vars[key], input[key], "setting " + key + " for combination " + mask);
    }
  }
});

it("independent account, billing and analytics settings survive restarts without carrying over", () => {
  const options = {
    CLERK_SECRET_KEY: "fixture-account-only",
    REVENUECAT_WEBHOOK_SECRET: "fixture-billing-only",
    POSTHOG_PROJECT_TOKEN: "fixture-analytics-only",
    POSTHOG_HOST: "https://analytics.example.org",
    EMAIL_WORKER_SECRET: "fixture-mail-only",
  };
  const entries = Object.entries(options);
  for (const store of ["sandbox", "production", undefined]) {
    for (const enabled of ["true", "false", undefined]) {
      for (let mask = (1 << entries.length) - 1; mask >= 0; mask--) {
        const input = {
          ...Object.fromEntries(entries.filter((_, bit) => mask & (1 << bit))),
          REVENUECAT_DJANGO_PURCHASE_ENVIRONMENT: store,
          REVENUECAT_DJANGO_MEMBERSHIP_ENABLED: enabled,
          REVENUECAT_DJANGO_READ_ONLY_API_KEY: "fixture-gateway-only",
        };
        const { envVars } = new DjangoBackendContainer({}, input);
        assert.equal(envVars.REVENUECAT_DJANGO_PURCHASE_ENVIRONMENT, store ?? "production");
        assert.equal(envVars.REVENUECAT_DJANGO_MEMBERSHIP_ENABLED, enabled ?? "false");
        assert.equal(Object.hasOwn(envVars, "REVENUECAT_DJANGO_READ_ONLY_API_KEY"), false);
        for (const [name] of entries) {
          assert.equal(envVars[name], input[name], name + " in combination " + mask);
        }
      }
    }
  }
});
