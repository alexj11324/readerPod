// Run with Node and the same pinned Wrangler executable as the protected rollout.
// Keep R2 objects inside workerd: a host proxy or JSON bridge can drop undefined fields.
import assert from "node:assert/strict";
import { readFileSync, realpathSync } from "node:fs";
import { createRequire } from "node:module";
import { fileURLToPath } from "node:url";

const tools = createRequire(realpathSync(process.argv[2]));
const { Miniflare, convertV4MiniflareOptions } = tools("miniflare");
const { build } = tools("esbuild");
const config = JSON.parse(readFileSync(new URL("../wrangler.jsonc", import.meta.url), "utf8"));
const source = `
import { readDailyCatalog } from "./workers/reading-catalog.ts";
import { scheduleDailyReading } from "./workers/daily-reading.ts";
import { DISCOVER_CATALOG_R2_KEY as key } from "./workers/discover-metadata.ts";

export default {
  async fetch(_request, { LOCAL }) {
    const now = new Date().toISOString(), day = now.slice(0, 10);
    const value = JSON.stringify({ daily_run_date: day, run_completed_at: now, items: [{title:"Local ☀"}] });
    const size = 2448350;
    await LOCAL.put(key, value + " ".repeat(size - new TextEncoder().encode(value).byteLength));
    await LOCAL.put("discover/daily-run/v1/" + day + ".json", "{}");
    const actual = await LOCAL.get(key);
    const held = await LOCAL.get(key, { onlyIf: { etagDoesNotMatch: actual.etag } });
    const ok = obj => obj.key === key && obj.size === size && obj.range.offset === 0 &&
      obj.range.length === size && "suffix" in obj.range && obj.range.suffix === undefined;
    if (!ok(actual) || !ok(held) || held.body != null) throw Error("unexpected_native_metadata");
    const result = await readDailyCatalog({ CONTENT_BUCKET: LOCAL }, day);
    if (result.items[0].title !== "Local ☀") throw Error("invalid_decode");
    let rejected = false;
    try {
      await readDailyCatalog({CONTENT_BUCKET:{get: k => LOCAL.get(k, {range:{offset:1,length:25}})}}, day);
    } catch (error) { rejected = error.message === "invalid_catalog_object"; }
    if (!rejected) throw Error("partial_not_rejected");
    const sent = [];
    await scheduleDailyReading({
      CONTENT_BUCKET: LOCAL, DISCOVER_AUTOMATIC_READING: "true", DISCOVER_PUBLIC_READING: "true",
      IMPORT_QUEUE: { send: async value => sent.push(value) },
    }, new Date(day + "T16:15:00.000Z"));
    return Response.json({ sent });
  }
};`;
const { outputFiles } = await build({
  stdin: { contents: source, resolveDir: fileURLToPath(new URL("../", import.meta.url)) },
  bundle: true, write: false, format: "esm", target: "es2022", conditions: ["workerd", "worker", "browser"],
  external: ["cloudflare:*", "node:async_hooks"], loader: { ".wasm": "binary" },
});
const mf = new Miniflare(convertV4MiniflareOptions({
  cf: false, host: "127.0.0.1", port: 0, modules: true, script: outputFiles[0].text,
  compatibilityDate: config.compatibility_date, compatibilityFlags: config.compatibility_flags,
  r2Buckets: ["LOCAL"], outboundService() { throw Error("offline_fixture"); },
}));
try {
  const result = await mf.dispatchFetch("http://127.0.0.1/");
  if (result.status !== 200) {
    const invalid = (await result.text()).includes("invalid_catalog_object");
    assert.fail(invalid ? "invalid_catalog_object" : "native scheduler regression");
  }
  assert.deepEqual((await result.json()).sent, [{kind:"discover_cycle", day:new Date().toISOString().slice(0,10)}]);
  console.log("Native R2 full, conditional, partial and one local Discover schedule verified");
} finally {
  await mf.dispose();
}
