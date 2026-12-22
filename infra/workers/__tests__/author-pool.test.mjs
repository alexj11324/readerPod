import { test } from "node:test";
import { readFileSync } from "node:fs";
import assert from "node:assert/strict";
import { replayDjangoAuthorSync, scheduleDjangoAuthorSync } from "../author-registry.ts";
import {
  DJANGO_ALL_CONTAINER_INSTANCES,
  DJANGO_AUTHOR_SYNC_CONTAINER_INSTANCE,
  DJANGO_AUTHOR_SYNC_FALLBACK_INSTANCE,
  DJANGO_PRIMARY_CONTAINER_INSTANCE,
  selectAuthorSyncContainerInstance,
} from "../django-container.ts";

test("bulk author writes use a separate Django container from user requests and health checks in production and pin to primary in staging", () => {
  assert.equal(selectAuthorSyncContainerInstance(), DJANGO_AUTHOR_SYNC_CONTAINER_INSTANCE);
  assert.equal(
    selectAuthorSyncContainerInstance({ READERPOD_ENVIRONMENT: "production" }),
    DJANGO_AUTHOR_SYNC_CONTAINER_INSTANCE
  );
  assert.equal(
    selectAuthorSyncContainerInstance({ READERPOD_ENVIRONMENT: "staging" }),
    DJANGO_PRIMARY_CONTAINER_INSTANCE
  );
  assert.notEqual(DJANGO_AUTHOR_SYNC_FALLBACK_INSTANCE, DJANGO_PRIMARY_CONTAINER_INSTANCE);
  assert.ok(DJANGO_ALL_CONTAINER_INSTANCES.includes(DJANGO_AUTHOR_SYNC_CONTAINER_INSTANCE));

  const registry = readFileSync(new URL("../author-registry.ts", import.meta.url), "utf8");
  const sync = registry.slice(
    registry.indexOf("export function scheduleDjangoAuthorSync"),
    registry.indexOf("async function enrichDedupKey")
  );
  assert.match(sync, /selectAuthorSyncContainerInstance\(env\)/);
  assert.match(sync, /fetchDjangoWithCapacityFallback\(/);
  assert.doesNotMatch(sync, /getContainer\(.*"primary"/);
});

test("bulk author sync falls back from author-sync to replica-1 on container capacity 500/503 without touching primary", async () => {
  const id = "f9733496-892f-48e4-986a-7f6c153efcac";
  const record = {
    author_id: id,
    domain: "example.com",
    display_name: "A Writer",
    normalized_name: "a writer",
    articles: [],
    article_count: 0,
    same_as: [],
    is_personal_site: false,
    schema_version: 2,
    updated_at: "2026-12-22T14:25:00.000Z",
    enrichment_status: "partial",
  };

  for (const [status, body] of [
    [
      500,
      "Failed to start container: Maximum number of running container instances exceeded. Try again later, or try configuring a higher value for max_instances",
    ],
    [503, "There is no Container instance available at this time."],
  ]) {
    const calledInstances = [];
    const receipts = [];
    const env = {
      CONTENT_BUCKET: {
        get: async (key) => (key.startsWith("authors/by-id/") ? { json: async () => record } : null),
        put: async (key) => receipts.push(key),
      },
      DJANGO_BACKEND: {
        __getContainer(name) {
          return {
            async fetch(req) {
              calledInstances.push(name);
              const payload = await req.json();
              assert.equal(payload.author_id, id);
              if (name === "author-sync") {
                return new Response(body, { status });
              }
              return Response.json({ article_count: 0 });
            },
          };
        },
      },
    };

    const result = await replayDjangoAuthorSync(env, id);
    assert.equal(result, "synced");
    assert.deepEqual(calledInstances, ["author-sync", "replica-1"]);
    assert.equal(receipts.length, 1);
  }
});

test("bulk author sync pins directly to primary in staging (max_instances: 1)", async () => {
  const id = "f9733496-892f-48e4-986a-7f6c153efcac";
  const record = {
    author_id: id,
    domain: "example.com",
    display_name: "A Writer",
    normalized_name: "a writer",
    articles: [],
    article_count: 0,
    same_as: [],
    is_personal_site: false,
    schema_version: 2,
    updated_at: "2026-12-22T14:25:00.000Z",
    enrichment_status: "partial",
  };
  const calledInstances = [];
  let task;
  scheduleDjangoAuthorSync(
    {
      READERPOD_ENVIRONMENT: "staging",
      CONTENT_BUCKET: { get: async () => null, put: async () => {} },
      DJANGO_BACKEND: {
        __getContainer(name) {
          return {
            async fetch(req) {
              calledInstances.push(name);
              await req.json();
              return Response.json({ article_count: 0 });
            },
          };
        },
      },
    },
    record,
    { ctx: { waitUntil(t) { task = t; } } }
  );
  await task;
  assert.deepEqual(calledInstances, ["primary"]);
});
