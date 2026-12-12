import { test } from "node:test";
import { readFileSync } from "node:fs";
import assert from "node:assert/strict";

test("bulk author writes use a separate Django container from user requests and health checks", () => {
  const registry = readFileSync(new URL("../author-registry.ts", import.meta.url), "utf8");
  const sync = registry.slice(registry.indexOf("export function scheduleDjangoAuthorSync"), registry.indexOf("async function enrichDedupKey"));
  assert.match(sync, /getContainer\(env.DJANGO_BACKEND as never, "author-sync"\)/);
  assert.doesNotMatch(sync, /getContainer\(.*"primary"/);
  assert.match(readFileSync(new URL("../index.ts", import.meta.url), "utf8"), /getContainer\(env.DJANGO_BACKEND, "primary"\)/);
});
