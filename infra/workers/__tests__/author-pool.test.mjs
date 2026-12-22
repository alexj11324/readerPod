import { test } from "node:test";
import { readdirSync, readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import assert from "node:assert/strict";
import { DJANGO_INTERACTIVE_POOL } from "../index.ts";

function stripJsoncCommentsAndTrailingCommas(raw) {
  let out = "";
  let inString = false;
  let escape = false;
  for (let i = 0; i < raw.length; i += 1) {
    const ch = raw[i];
    const next = raw[i + 1];
    if (inString) {
      out += ch;
      if (escape) {
        escape = false;
      } else if (ch === "\\") {
        escape = true;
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
      i += 1;
      while (i + 1 < raw.length && raw[i + 1] !== "\n") {
        i += 1;
      }
      continue;
    }
    if (ch === "/" && next === "*") {
      i += 1;
      while (i + 1 < raw.length && !(raw[i] === "*" && raw[i + 1] === "/")) {
        i += 1;
      }
      i += 1;
      continue;
    }
    out += ch;
  }
  return out.replace(/,\s*([}\]])/g, "$1");
}

function collectWorkerTsFiles(dir) {
  const results = [];
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    if (entry.name === "__tests__" || entry.name === "node_modules") continue;
    const fullPath = path.join(dir, entry.name);
    if (entry.isDirectory()) {
      results.push(...collectWorkerTsFiles(fullPath));
    } else if (entry.isFile() && entry.name.endsWith(".ts")) {
      results.push(fullPath);
    }
  }
  return results.sort();
}

test("bulk author writes use a separate Django container from user requests and health checks", () => {
  const registry = readFileSync(new URL("../author-registry.ts", import.meta.url), "utf8");
  const sync = registry.slice(registry.indexOf("export function scheduleDjangoAuthorSync"), registry.indexOf("async function enrichDedupKey"));
  assert.match(sync, /getContainer\(env.DJANGO_BACKEND as never, "author-sync"\)/);
  assert.doesNotMatch(sync, /getContainer\(.*"primary"/);
  assert.match(readFileSync(new URL("../index.ts", import.meta.url), "utf8"), /getContainer\(env.DJANGO_BACKEND, "primary"\)/);
});

test("total unique DJANGO_BACKEND container instance names across all workers never exceed wrangler.jsonc max_instances", () => {
  const wranglerPath = fileURLToPath(new URL("../../wrangler.jsonc", import.meta.url));
  const wranglerConfig = JSON.parse(
    stripJsoncCommentsAndTrailingCommas(readFileSync(wranglerPath, "utf8"))
  );
  const djangoContainerConfig = wranglerConfig.containers?.find(
    (entry) => entry.class_name === "DjangoBackendContainer"
  );
  assert.ok(djangoContainerConfig, "wrangler.jsonc must declare DjangoBackendContainer");
  const maxInstances = djangoContainerConfig.max_instances;
  assert.equal(
    typeof maxInstances === "number" && Number.isInteger(maxInstances) && maxInstances > 0,
    true,
    `DjangoBackendContainer.max_instances must be a positive integer, got ${String(maxInstances)}`
  );

  const infraRoot = fileURLToPath(new URL("../..", import.meta.url));
  const workersRoot = path.join(infraRoot, "workers");
  const workflowsRoot = path.join(infraRoot, "workflows");
  const workerFiles = [
    ...collectWorkerTsFiles(workersRoot),
    ...collectWorkerTsFiles(workflowsRoot),
  ];
  assert.ok(workerFiles.length > 0, "expected worker/workflow .ts files under infra/");

  const uniqueDjangoContainerNames = new Set();
  const unexpectedDynamicCalls = [];

  // 1. Parse DJANGO_INTERACTIVE_POOL entries from infra/workers/index.ts and cross-check runtime export.
  const indexSource = readFileSync(path.join(workersRoot, "index.ts"), "utf8");
  const poolMatch = indexSource.match(
    /DJANGO_INTERACTIVE_POOL\s*=\s*\[([^\]]*)\]/
  );
  assert.ok(poolMatch, "infra/workers/index.ts must define DJANGO_INTERACTIVE_POOL");
  const parsedPoolEntries = Array.from(
    poolMatch[1].matchAll(/["']([^"']+)["']/g),
    (m) => m[1]
  );
  assert.deepEqual(
    parsedPoolEntries,
    [...DJANGO_INTERACTIVE_POOL],
    "Parsed DJANGO_INTERACTIVE_POOL must match runtime export"
  );
  assert.deepEqual(
    parsedPoolEntries,
    ["primary", "replica-1"],
    "Interactive Django pool must stay bounded to primary + replica-1 so author-sync fits within max_instances"
  );
  for (const name of parsedPoolEntries) {
    uniqueDjangoContainerNames.add(name);
  }

  // 2. Scan every infra/workers/**/*.ts and infra/workflows/**/*.ts file for getContainer(...DJANGO_BACKEND...) and DJANGO_BACKEND.idFromName(...).
  const getContainerRe = /\bgetContainer\s*\(\s*([^,)]*DJANGO_BACKEND[^,)]*)(?:,\s*([^)]+))?\)/g;
  const idFromNameRe = /DJANGO_BACKEND(?:\s+as\s+[^.)]+)?\s*\.\s*idFromName\s*\(\s*([^)]+)\)/g;

  for (const filePath of workerFiles) {
    const relPath = path.relative(infraRoot, filePath);
    const source = readFileSync(filePath, "utf8");

    for (const match of source.matchAll(getContainerRe)) {
      const rawNameArg = match[2]?.trim();
      if (!rawNameArg) {
        uniqueDjangoContainerNames.add("default");
        continue;
      }
      const literalMatch = rawNameArg.match(/^["']([^"']+)["']$/);
      if (literalMatch) {
        uniqueDjangoContainerNames.add(literalMatch[1]);
        continue;
      }
      // Allow ONLY the audited interactive pool selector variable in workers/index.ts.
      if (relPath === "workers/index.ts" && rawNameArg === "instanceName") {
        continue;
      }
      unexpectedDynamicCalls.push(`${relPath}: getContainer(${match[1].trim()}, ${rawNameArg})`);
    }

    for (const match of source.matchAll(idFromNameRe)) {
      const rawNameArg = match[1]?.trim();
      const literalMatch = rawNameArg?.match(/^["']([^"']+)["']$/);
      if (literalMatch) {
        uniqueDjangoContainerNames.add(literalMatch[1]);
      } else {
        unexpectedDynamicCalls.push(`${relPath}: DJANGO_BACKEND.idFromName(${rawNameArg})`);
      }
    }
  }

  assert.deepEqual(
    unexpectedDynamicCalls,
    [],
    `Found unverified dynamic DJANGO_BACKEND container name(s) that could bypass max_instances guard: ${unexpectedDynamicCalls.join("; ")}`
  );

  assert.ok(uniqueDjangoContainerNames.has("primary"), "expected primary container instance");
  assert.ok(uniqueDjangoContainerNames.has("author-sync"), "expected author-sync container instance");
  assert.equal(
    uniqueDjangoContainerNames.size <= maxInstances,
    true,
    `Unique DJANGO_BACKEND container instances (${uniqueDjangoContainerNames.size}: ${[...uniqueDjangoContainerNames].sort().join(", ")}) exceed infra/wrangler.jsonc DjangoBackendContainer.max_instances (${maxInstances})`
  );
});
