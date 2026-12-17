import assert from "node:assert/strict";
import { createHash, randomUUID } from "node:crypto";

// Add the original catalog identity and exact classifier evidence to a
// synthetic edition. Keep titles, URLs, editorial decisions and ages intact.
// Authorization is queried separately for every display, never inferred.
export function servingFixture(items, secret = "fixture-only") {
  const origin = "https://catalog.fixture.invalid";
  const state = { calls: [], env: { BACKEND_ORIGIN: origin, WORKER_SHARED_SECRET: secret } };
  const rows = items.map(row => {
    const summary = (row.summary || "").trim();
    const level = summary.length >= 40 ? "excerpt" : "metadata_only";
    const proof = {
      content_kind: row.content_kind || "article", domain: row.source_domain.slice(0, 100),
      evidence_level: level, ...(level === "excerpt" ? { excerpt: summary.slice(0, 420) } : {}),
      source: row.source_name.slice(0, 100), title: row.title.slice(0, 240),
    };
    Object.assign(row, { id: randomUUID(), catalog_source_id: randomUUID(), jev_evidence_level: level,
      jev_evidence_hash: createHash("sha256").update(JSON.stringify(proof)).digest("hex") });
    return { id: row.id, canonical_url: row.canonical_url, title: row.title, summary: row.summary || "",
      source_id: row.catalog_source_id, source_domain: row.source_domain, source_name: row.source_name,
      topics: row.topics || [], published_at: row.published_at, discovered_at: row.discovered_at };
  });
  state.rows = rows;
  state.verify = async (url, init) => {
    assert.equal(String(url), origin + "/v1/discover/catalog/reading-candidates");
    assert.equal(init.method, "POST");
    assert.equal(init.redirect, "manual");
    assert.equal(init.headers["X-Worker-Secret"], secret);
    const query = JSON.parse(init.body);
    assert.deepEqual(Object.keys(query).sort(), ["exclude_domains", "ids", "lane"]);
    assert.equal(query.lane, "verify");
    assert(query.ids.length > 0 && query.ids.length <= 200);
    state.calls.push(query.ids.length);
    const found = state.rows.filter(row => query.ids.includes(row.id));
    return Response.json({ items: found, scanned: found.length, next_cursor: "" });
  };
  return state;
}
