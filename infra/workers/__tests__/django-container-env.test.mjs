import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";

import { DjangoBackendContainer } from "../index.ts";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const INFRA_DIR = path.resolve(__dirname, "../..");

describe("DjangoBackendContainer R2 & Migration Readiness Wiring", () => {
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

  it("DjangoBackendContainer forwards DJANGO_SECRET_KEY when configured", () => {
    const container = new DjangoBackendContainer({}, { DJANGO_SECRET_KEY: "test-django-secret" });
    assert.equal(container.envVars.DJANGO_SECRET_KEY, "test-django-secret");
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

  it("checks the production signing key before any schema changes", () => {
    const workflow = fs.readFileSync(path.resolve(INFRA_DIR, "..", ".github", "workflows", "deploy-cloudflare.yml"), "utf8");
    const migration = workflow.split("\n  migrate-production:")[1].split("\n  deploy:")[0];
    const deploy = workflow.split("\n  deploy:")[1];
    for (const job of [migration, deploy]) {
      assert.match(job, /^    environment: production$/m);
      assert.match(job, /DJANGO_SECRET_KEY: \$\{\{ secrets\.DJANGO_SECRET_KEY \}\}/);
    }
    const check = migration.indexOf('if [ -z "${DJANGO_SECRET_KEY}" ]; then');
    assert.ok(check >= 0 && check < migration.indexOf("ensure_db_migrations --apply"));
    assert.match(migration.slice(check).split("fi\n")[0], /exit 1/);
  });

  it("deploy-cloudflare.yml stages DJANGO_SECRET_KEY without deploying an ungated Worker version", () => {
    const workflowPath = path.resolve(INFRA_DIR, "..", ".github", "workflows", "deploy-cloudflare.yml");
    const workflow = fs.readFileSync(workflowPath, "utf8");
    assert.match(workflow, /wrangler versions secret put DJANGO_SECRET_KEY/);
    assert.doesNotMatch(workflow, /wrangler secret put DJANGO_SECRET_KEY/);
  });

  it("deploy-cloudflare.yml retries /v1/health/deep across container cold start and fails closed", () => {
    const workflowPath = path.resolve(INFRA_DIR, "..", ".github", "workflows", "deploy-cloudflare.yml");
    const workflow = fs.readFileSync(workflowPath, "utf8");
    assert.match(workflow, /MAX_ATTEMPTS=6/);
    assert.match(workflow, /--max-time 45/);
    assert.match(workflow, /sleep 10/);
    assert.match(workflow, /if \[ "\$\{DEEP_STATUS\}" != "200" \]; then/);
  });
});
