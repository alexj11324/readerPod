// Independent baseline comparison machinery for the Issue #12 final matrix.
//
// INDEPENDENCE RULE: this script reimplements every upstream enumeration directly
// against ground-truth endpoints. It imports NOTHING from the pipeline under test —
// an adapter bug must never be copied into the baseline where it could hide.
//
// Usage (from infra/):
//   node scripts/matrix-baseline.mjs   (plain node — no TS imports anywhere)
//
// Environment knobs:
//   BASELINE_SEEDS            pipe-separated entries "Name@domain" / "Name (@handle)@x.com"
//   BASELINE_R2_STORE_PATH    file-backed R2 store with persisted author records
//   BASELINE_OUTPUT_PATH      where to write the comparison artifact JSON

import fs from "node:fs";

const seedsRaw = process.env.BASELINE_SEEDS || "";
const storePath = process.env.BASELINE_R2_STORE_PATH || "";
const outPath = process.env.BASELINE_OUTPUT_PATH || "/tmp/matrix-baseline.json";

const FX_API = "https://api.fxtwitter.com/2";
const UA = { "user-agent": "Mozilla/5.0 (compatible; ReaderPodBaseline/1.0)", accept: "application/json" };

function parseSeeds(raw) {
  const out = [];
  // Rows may carry an explicit person id prefix "person:<id> | Name@domain" — the canonical
  // person key for artifact grouping, immune to namesake collision. Without a prefix the
  // fallback key is derived from the display name (documented as unsafe for namesakes).
  // Parser contract (unambiguous): rows are newline-delimited; a leading
  // "person:<id> | " prefix is the in-row person key. Pipe-separated single-line input is
  // legacy and structurally cannot carry person prefixes — entries are split on every pipe.
  // The matrix harness always invokes with the seed FILE contents (newline form).
  let entries;
  if (raw.includes("\n")) {
    entries = raw.split("\n").map((l) => l.trim()).filter((l) => l && !l.startsWith("#"));
  } else if (/^person:[a-z0-9-]+\s*\|/i.test(raw.trim())) {
    // Single-row pipe form with explicit person prefix: split only on the FIRST pipe.
    entries = [raw.trim()];
  } else {
    entries = raw.split("|").map((e) => e.trim()).filter(Boolean);
  }
  for (const entry of entries) {
    let personId = null;
    let rest = entry;
    if (/^person:[a-z0-9-]+\s*\|\s*/i.test(entry)) {
      const pm = /^(person:[a-z0-9-]+)\s*\|\s*(.+)$/i.exec(entry);
      personId = pm[1].toLowerCase().replace(/^person:/, "");
      rest = pm[2];
    }
    const at = rest.lastIndexOf("@");
    if (at <= 0) continue;
    const namePart = rest.slice(0, at).trim();
    const domain = rest.slice(at + 1).trim().toLowerCase();
    const handleMatch = /\(@?([A-Za-z0-9_]+)\)\s*$/.exec(namePart);
    const handle = handleMatch ? handleMatch[1] : null;
    const name = handleMatch ? namePart.replace(/\s*\(@?[A-Za-z0-9_]+\)\s*$/, "").trim() : namePart;
    out.push({ name, domain, handle, personId });
  }
  return out;
}

function loadPersistedAuthors(path) {
  if (!path || !fs.existsSync(path)) return [];
  const raw = JSON.parse(fs.readFileSync(path, "utf8"));
  const authors = [];
  for (const [key, entry] of Object.entries(raw.objects || {})) {
    if (!key.startsWith("authors/by-key/") || key.endsWith("::__site__.json")) continue;
    try {
      const rec = JSON.parse(Buffer.from(entry.value, "base64").toString("utf8"));
      // Preserve composite-key provenance: seed resolution must match through the same
      // registry identity surface it validates. Balaji's canonical record is keyed under
      // x.com::balajis even though the canonical display domain is ns.com — discarding
      // the key makes correct identity resolution score as failure.
      rec.__composite_key = key.replace("authors/by-key/", "").replace(/\.json$/, "");
      authors.push(rec);
    } catch { /* skip malformed */ }
  }
  return authors;
}

const normUrl = (u) => {
  try {
    const p = new URL(u);
    return `${p.hostname.toLowerCase().replace(/^www\./, "")}${p.pathname.replace(/\/+$/, "")}`.toLowerCase();
  } catch { return String(u || "").toLowerCase(); }
};

const urlHost = (u) => {
  try { return new URL(u).hostname.toLowerCase().replace(/^www\./, ""); } catch { return ""; }
};

// --- Independent X baseline: direct x.com SSR parse + direct FxTwitter enumeration ---

async function baselineX(seed) {
  const xWalkStarted = Date.now();
  let xPagesRequested = 0;
  const handle = seed.handle || seed.name.replace(/\s+/g, "").toLowerCase();
  let uid = null;
  let officialTotal = null;
  try {
    const resp = await fetch(`https://x.com/${encodeURIComponent(handle)}`, {
      headers: { "user-agent": "Mozilla/5.0 (compatible; ReaderPodBaseline/1.0)", accept: "text/html" },
    });
    if (!resp.ok) throw new Error(`http_${resp.status}`);
    const html = await resp.text();
    const target = handle.toLowerCase();
    for (const match of html.matchAll(/\\"screen_name\\":\\"([A-Za-z0-9_]+)\\"([\s\S]{0,3000}?)\\"rest_id\\":\\"(\d+)\\"/g)) {
      if (match[1].toLowerCase() === target) {
        uid = match[3];
        const window = html.slice(match.index ?? 0, (match.index ?? 0) + 3600);
        const sm = /\\"user_seed_tweet_count\\":(\d+)/.exec(window);
        officialTotal = sm ? parseInt(sm[1], 10) : null;
        break;
      }
    }
    if (!uid) {
      for (const match of html.matchAll(/\\"rest_id\\":\\"(\d+)\\"([\s\S]{0,3000}?)\\"screen_name\\":\\"([A-Za-z0-9_]+)\\"/g)) {
        if (match[3].toLowerCase() === target) {
          uid = match[1];
          const after = html.slice((match.index ?? 0) + match[0].length, (match.index ?? 0) + match[0].length + 3000);
          const sm = /\\"user_seed_tweet_count\\":(\d+)/.exec(after);
          officialTotal = sm ? parseInt(sm[1], 10) : null;
          break;
        }
      }
    }
  } catch (e) {
    return {
      crawl_cutoff: new Date().toISOString(),
    source: "x_direct_independent", exhaustive: false, error: "ssr_resolution_failed", expected_urls: [], expected_count: null,
      walk_telemetry: {
        pages_requested: 0,
        pages_succeeded: 0,
        terminal_page: 0,
        stop_reason: "ssr_resolution_failed",
        last_cursor: null,
        page_size: 20,
        elapsed_ms: Date.now() - xWalkStarted,
        max_pages_constant: 60,
        request_url_pattern: "https://api.fxtwitter.com/2/profile/id:<uid>/articles?count=20&cursor=<cursor>",
      },
    };
  }
  if (!uid) {
    return {
      crawl_cutoff: new Date().toISOString(),
    source: "x_direct_independent", exhaustive: false, error: "ssr_resolution_failed", expected_urls: [], expected_count: null,
      walk_telemetry: {
        pages_requested: 0,
        pages_succeeded: 0,
        terminal_page: 0,
        stop_reason: "ssr_resolution_failed",
        last_cursor: null,
        page_size: 20,
        elapsed_ms: Date.now() - xWalkStarted,
        max_pages_constant: 60,
        request_url_pattern: "https://api.fxtwitter.com/2/profile/id:<uid>/articles?count=20&cursor=<cursor>",
      },
    };
  }
  // Direct enumeration of the numeric articles endpoint — independent reimplementation.
  const urls = [];
  const seenEntities = new Set();
  let cursor = null;
  let pages = 0;
  let failure = null;
  while (pages < 60) {
    if (pages > 0) await new Promise((r) => setTimeout(r, 350));
    xPagesRequested += 1;
    const api = `${FX_API}/profile/id:${encodeURIComponent(uid)}/articles?count=20${cursor ? `&cursor=${encodeURIComponent(cursor)}` : ""}`;
    let data = null;
    let attempt = 0;
    const MAX_ATTEMPTS = 5;
    while (attempt < MAX_ATTEMPTS) {
      try {
        const resp = await fetch(api, { headers: UA });
        if (resp.ok) { data = await resp.json(); break; }
        if ((resp.status === 429 || resp.status >= 500) && attempt < MAX_ATTEMPTS - 1) {
          // Honor Retry-After when present, bounded exponential backoff otherwise.
          const retryAfter = Number(resp.headers.get("retry-after") || 0);
          const waitMs = retryAfter > 0 ? Math.min(retryAfter * 1000, 60000) : Math.min(2000 * 2 ** attempt, 30000);
          await new Promise((r) => setTimeout(r, waitMs));
          attempt += 1;
          continue;
        }
        failure = `http_${resp.status}`;
        break;
      } catch {
        if (attempt < MAX_ATTEMPTS - 1) {
          await new Promise((r) => setTimeout(r, Math.min(2000 * 2 ** attempt, 30000)));
          attempt += 1;
          continue;
        }
        failure = "fetch_error";
        break;
      }
      break;
    }
    if (!data && !failure) failure = "fetch_error";
    if (failure) break;
    pages += 1;
    const rows = Array.isArray(data?.articles) ? data.articles : Array.isArray(data?.results) ? data.results : [];
    if (rows.length === 0) {
      if (officialTotal !== null && seenEntities.size >= officialTotal) break;
      const nc = typeof data?.cursor?.bottom === "string" && data.cursor.bottom ? data.cursor.bottom : null;
      if (!nc) break;
      cursor = nc;
      continue;
    }
    for (const item of rows) {
      const authorId = item?.author?.id !== undefined ? String(item.author.id) : "";
      if (authorId !== uid) continue;
      const article = item?.article;
      const entityId = article?.id !== undefined && article?.id !== null ? String(article.id) : "";
      if (!article || !entityId) continue;
      if (seenEntities.has(entityId)) continue;
      seenEntities.add(entityId);
      const rawUrl = typeof item.url === "string" ? item.url : "";
      const postId = typeof item.id === "string" ? item.id : "";
      const screenName = typeof item?.author?.screen_name === "string" ? item.author.screen_name : handle;
      const articleUrl = rawUrl
        ? rawUrl.replace(/\/status\/(\d+)/, "/article/$1")
        : postId
          ? `https://x.com/${screenName}/article/${postId}`
          : "";
      if (articleUrl) urls.push(articleUrl);
    }
    if (officialTotal !== null && seenEntities.size >= officialTotal) break;
    const nc = typeof data?.cursor?.bottom === "string" && data.cursor.bottom ? data.cursor.bottom : null;
    if (!nc) break;
    cursor = nc;
  }
  return {
    crawl_cutoff: new Date().toISOString(),
    source: "x_direct_independent",
    baseline_query: `direct fxtwitter /2/profile/id:${uid}/articles + x.com SSR user_seed_tweet_count (no pipeline imports)`,
    // Missing SSR official total can NEVER prove exhaustion: rotating cursors make
    // cursor-end alone worthless as count-correctness evidence.
    exhaustive: failure === null && officialTotal !== null && seenEntities.size >= officialTotal,
    official_total: officialTotal,
    expected_count: seenEntities.size,
    expected_urls: urls,
    expected_entity_ids: [...seenEntities],
    pages_walked: pages,
    walk_failure: failure,
    walk_telemetry: {
      pages_requested: xPagesRequested,
      pages_succeeded: pages,
      terminal_page: pages,
      stop_reason: failure || (officialTotal !== null && urls.length >= officialTotal ? "official_total_reached" : cursor === null && pages > 0 ? "cursor_exhausted_total_unproven" : (pages >= 60 ? "page_cap_reached" : "unknown")),
      last_cursor: cursor,
      page_size: 20,
      elapsed_ms: Date.now() - xWalkStarted,
      max_pages_constant: 60,
      request_url_pattern: "https://api.fxtwitter.com/2/profile/id:<uid>/articles?count=20&cursor=<cursor>",
    },
  };
}

// --- Independent Substack baseline: correct nextCursor contract ---

async function baselineSubstack(seed) {
  const walkStarted = Date.now();
  let attempts = 0;
  const host = seed.domain;
  const urls = [];
  const substackTypeCounts = {};
  const personIds = new Set();
  const personHandles = new Set();
  let excludedNonText = 0;
  let cursor = null;
  let pages = 0;
  let failure = null;
  let chainComplete = false;
  const PAGE_CAP = Number(process.env.BASELINE_SUBSTACK_PAGE_CAP || 200);
  while (pages < PAGE_CAP) {
    if (pages > 0) await new Promise((r) => setTimeout(r, 800));
    const api = `https://${host}/api/v1/archive?sort=new&limit=20${cursor ? `&cursor=${encodeURIComponent(cursor)}` : ""}`;
    let data = null;
    // Production-grade throttling: honor Retry-After on 429, bounded exponential backoff on
    // 429/5xx/transient errors. High-volume archives (1600+ posts) hit real rate limits —
    // a single-shot failure here silently falsifies the baseline.
    let attempt = 0;
    const MAX_ATTEMPTS = 5;
    while (attempt < MAX_ATTEMPTS && data === null && !failure) {
      try {
        attempts += 1;
        const resp = await fetch(api, { headers: UA });
        if (resp.ok) {
          data = await resp.json();
          break;
        }
        if ((resp.status === 429 || resp.status >= 500) && attempt < MAX_ATTEMPTS - 1) {
          const retryAfter = Number(resp.headers.get("retry-after") || 0);
          const waitMs = retryAfter > 0 ? Math.min(retryAfter * 1000, 60000) : Math.min(2000 * 2 ** attempt, 30000);
          await new Promise((r) => setTimeout(r, waitMs));
          attempt += 1;
          continue;
        }
        failure = `http_${resp.status}`;
        break;
      } catch {
        if (attempt < MAX_ATTEMPTS - 1) {
          await new Promise((r) => setTimeout(r, Math.min(2000 * 2 ** attempt, 30000)));
          attempt += 1;
          continue;
        }
        failure = "fetch_error";
        break;
      }
    }
    if (failure) break;
    pages += 1;
    const rows = Array.isArray(data) ? data : Array.isArray(data?.posts) ? data.posts : [];
    if (rows.length === 0) { chainComplete = true; break; }
    for (const row of rows) {
      const bylines = Array.isArray(row.publishedBylines) ? row.publishedBylines : [];
      const exact = bylines.some((b) => String(b?.name || "").trim().toLowerCase() === seed.name.trim().toLowerCase());
      // Text bibliography types per the observed API contract: Public Notice text rows are
      // type "newsletter", classic posts type "post". Podcast/thread/restack rows are never
      // text articles — exclude by type, never by absence of the field.
      const type = String(row.type || "post").toLowerCase();
      if (exact) {
        substackTypeCounts[type] = (substackTypeCounts[type] || 0) + 1;
        for (const byline of bylines) {
          if (String(byline?.name || "").trim().toLowerCase() !== seed.name.trim().toLowerCase()) continue;
          if (byline?.id !== undefined && byline?.id !== null && String(byline.id).trim()) personIds.add(String(byline.id).trim());
          if (typeof byline?.handle === "string" && byline.handle.trim()) personHandles.add(byline.handle.trim().toLowerCase());
        }
      }
      const isTextWork = type !== "podcast" && type !== "thread" && type !== "restack" && type !== "video";
      if (exact && !isTextWork) excludedNonText += 1;
      if (exact && isTextWork && row.canonical_url) urls.push(row.canonical_url);
    }
    // The API contract: pass the returned nextCursor verbatim. Falling back to post_date
    // mis-walks or terminates early.
    const nextCursor = typeof data?.nextCursor === "string" && data.nextCursor ? data.nextCursor
      : typeof data?.next_cursor === "string" && data.next_cursor ? data.next_cursor
        : null;
    if (!nextCursor || rows.length < 20) { chainComplete = true; break; }
    cursor = nextCursor;
  }
  // Positive-exhaustion invariant: hitting the page cap with a live cursor is NEVER
  // exhaustion — it is a retryable partial baseline.
  if (!chainComplete && !failure) failure = "page_budget_exhausted";
  return {
    crawl_cutoff: new Date().toISOString(),
    source: "substack_archive_api_direct",
    baseline_query: `https://${host}/api/v1/archive?sort=new (nextCursor contract, exact byline + type=post filter)`,
    exhaustive: failure === null && chainComplete,
    baseline_partial_reason: failure === null && chainComplete ? null : `incomplete: ${failure || "chain not closed"}`,
    type_counts: substackTypeCounts,
    excluded_non_text_count: excludedNonText,
    platform_person: personIds.size === 1 || personHandles.size === 1
      ? {
          platform: "substack",
          ...(personIds.size === 1 ? { user_id: [...personIds][0] } : {}),
          ...(personHandles.size === 1 ? { handle: [...personHandles][0] } : {}),
          ambiguous: personIds.size > 1 || personHandles.size > 1,
        }
      : null,
    expected_count: (failure === null && chainComplete) ? urls.length : null,
    collected_count: urls.length,
    expected_urls: urls,
    pages_walked: pages,
    walk_failure: failure,
    walk_telemetry: {
      pages_requested: attempts,
      pages_succeeded: pages,
      terminal_page: pages,
      stop_reason: chainComplete ? "chain_complete" : (failure || "unknown"),
      last_cursor: cursor,
      page_size: 20,
      elapsed_ms: Date.now() - walkStarted,
      max_pages_constant: PAGE_CAP,
      request_url_pattern: `https://${host}/api/v1/archive?sort=new&limit=20&cursor=<cursor>`,
    },
  };
}

async function baselineGeneric(seed) {
  // Automated independent web-search baseline per Alex's rule ("use web search to check how
  // many articles the author really has"). Direct Bing HTML search, independent of any
  // pipeline search channel. Search baselines are inherently partial (engines cap recall),
  // so exhaustive is ALWAYS false — the comparison measures overlap/missing-in-search,
  // never claims total recall. Externally supplied baselines (BASELINE_EXTERNAL_PATH) win.
  const external = loadExternalBaseline(seed);
  if (external) return external;
  const query = `"${seed.name}" site:${seed.domain}`;
  const urls = [];
  const seen = new Set();
  let failure = null;
  try {
    for (const first of [1, 11, 21, 31]) {
      if (first > 1) await new Promise((r) => setTimeout(r, 700));
      const resp = await fetch(`https://www.bing.com/search?q=${encodeURIComponent(query)}&count=10&first=${first}`, {
        headers: { "user-agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36", accept: "text/html" },
      });
      if (!resp.ok) { failure = `http_${resp.status}`; break; }
      const html = await resp.text();
      let found = 0;
      for (const m of html.matchAll(/<a[^>]+href="(https?:\/\/[^"]+)"[^>]*>/g)) {
        const u = m[1];
        try {
          const host = new URL(u).hostname.toLowerCase().replace(/^www\./, "");
          if (host !== seed.domain && !host.endsWith(`.${seed.domain}`)) continue;
          if (/bing\.com|microsoft\.com|go\.microsoft/.test(host)) continue;
          const key = normUrl(u);
          if (seen.has(key)) continue;
          seen.add(key);
          urls.push(u);
          found += 1;
        } catch { /* skip */ }
      }
      if (found === 0) break;
    }
  } catch { failure = failure || "fetch_error"; }
  return {
    source: "independent_web_search_bing",
    baseline_query: query,
    exhaustive: false,
    baseline_partial_reason: "search-engine recall ceiling — overlap comparison only, never total recall",
    expected_count: null,
    collected_count: urls.length,
    expected_urls: urls,
    walk_failure: failure,
      walk_telemetry: {
      pages_requested: 1,
      pages_succeeded: 1,
      terminal_page: 1,
      stop_reason: "recall_ceiling",
      last_cursor: null,
      page_size: 0,
      elapsed_ms: 0,
      max_pages_constant: 1,
      request_url_pattern: "bing search single-shot — not a paginated walk",
    },
  };
}

function loadExternalBaseline(seed) {
  // Defined external input path: BASELINE_EXTERNAL_PATH JSON artifact populated per matrix
  // run, keyed "Name@domain" -> { expected_urls, exhaustive, source, baseline_query }.
  const path = process.env.BASELINE_EXTERNAL_PATH || "";
  if (!path || !fs.existsSync(path)) return null;
  try {
    const all = JSON.parse(fs.readFileSync(path, "utf8"));
    const entry = all[`${seed.name}@${seed.domain}`];
    if (!entry || !Array.isArray(entry.expected_urls)) return null;
    // Same contract as internal collectors: non-exhaustive external baselines expose
    // collected_count evidence only — expected_count stays null or partial counts would
    // masquerade as verified expectations.
    const extExhaustive = entry.exhaustive === true;
    // Pinned baselines are time-sensitive: the frozen collection cutoff must survive into the
    // matrix artifact distinctly from comparison time. Missing cutoff = incomplete provenance.
    const extCutoff = typeof entry.crawl_cutoff === "string" && entry.crawl_cutoff ? entry.crawl_cutoff : null;
    return {
      source: entry.source || "external_supplied",
      baseline_query: entry.baseline_query || "external",
      exhaustive: extExhaustive,
      expected_count: extExhaustive ? entry.expected_urls.length : null,
      collected_count: entry.expected_urls.length,
      expected_urls: entry.expected_urls,
      platform_person: entry.platform_person && typeof entry.platform_person === "object" ? entry.platform_person : null,
      crawl_cutoff: extCutoff,
      crawl_cutoff_provenance: typeof entry.crawl_cutoff_provenance === "string" ? entry.crawl_cutoff_provenance : (extCutoff ? "collector_recorded_or_unspecified" : null),
      walk_telemetry: entry.walk_telemetry && typeof entry.walk_telemetry === "object" ? entry.walk_telemetry : undefined,
      provenance_incomplete: extCutoff === null,
    };
  } catch { return null; }
}

async function collectBaseline(seed) {
  // Externally pinned baselines win FIRST — independent frozen inventories keep the
  // comparison immune to live-source drift between baseline collection and matrix walks,
  // and halve network cost/rate-limit exposure. Falling through to live walks makes the
  // loader dead code and silently invalidates pinned comparisons.
  {
    const external = loadExternalBaseline(seed);
    if (external) return external;
  }
  if (seed.domain === "x.com") return baselineX(seed);
  if (seed.domain.endsWith(".substack.com") || seed.domain === "substack.com") return baselineSubstack(seed);
  // Substack custom domains (e.g. publicnotice.co) don't carry the platform host: probe
  // the archive API contract directly before falling back to search baselines.
  try {
    const probe = await fetch(`https://${seed.domain}/api/v1/archive?sort=new&limit=1`, { headers: UA });
    if (probe.ok) {
      const data = await probe.json();
      if (Array.isArray(data) || Array.isArray(data?.posts)) return baselineSubstack(seed);
    }
  } catch { /* not a substack — fall through */ }
  if (seed.domain === "vox.com" || seed.domain.endsWith(".vox.com")) return baselineVox(seed);
  if (seed.domain === "newyorker.com" || seed.domain.endsWith(".newyorker.com")) return baselineNewYorker(seed);
  if (seed.domain === "aeon.co" || seed.domain.endsWith(".aeon.co")) return baselineAeon(seed);
  if (seed.domain === "theatlantic.com" || seed.domain.endsWith(".theatlantic.com")) return baselineAtlantic(seed);
  return baselineGeneric(seed);
}


// --- Independent Vox baseline: SSR __NEXT_DATA__ author archive pagination ---
// Contract validated 2026-12-11: /authors/{slug} hydration responses[].data.node.posts
// carries 10 nodes/page + pageInfo.totalPages. Nodes are byline-bearing: exact-author
// filtering on authors[].name is the baseline truth, independent of pipeline logic.

const BROWSER_UA = { "user-agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36", accept: "text/html" };

function authorSlugOf(name) {
  return name.toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-+|-+$/g, "");
}

const normNameKey = (n) => String(n || "").toLowerCase().replace(/\s+/g, " ").trim();

async function baselineVox(seed) {
  const voxWalkStarted = Date.now();
  let pagesRequested = 0;
  const slug = authorSlugOf(seed.name);
  const target = normNameKey(seed.name);
  const urls = [];
  const voxTypeCounts = {};
  let voxExcluded = 0;
  const seen = new Set();
  let failure = null;
  let totalPages = null;
  let pagesWalked = 0;
  const MAX_PAGES = 250;
  for (let page = 1; page <= MAX_PAGES; page++) {
    if (page > 1) await new Promise((r) => setTimeout(r, 800));
    // Vox SSR pagination is path-based, NOT query-param: /authors/{slug}/archives/N.
    // Query params are silently ignored and return the identical first page.
    const pageUrl = page === 1
      ? `https://www.vox.com/authors/${slug}`
      : `https://www.vox.com/authors/${slug}/archives/${page}`;
    let html;
    try {
      pagesRequested += 1;
      const resp = await fetch(pageUrl, { headers: BROWSER_UA });
      if (!resp.ok) { failure = `http_${resp.status}`; break; }
      html = await resp.text();
    } catch { failure = "fetch_error"; break; }
    const m = /<script id="__NEXT_DATA__" type="application\/json">([\s\S]*?)<\/script>/.exec(html);
    if (!m) { failure = "next_data_missing"; break; }
    let data;
    try { data = JSON.parse(m[1]); } catch { failure = "next_data_malformed"; break; }
    const responses = data?.props?.pageProps?.hydration?.responses || [];
    let posts = null;
    for (const r of responses) {
      const node = r?.data?.node;
      if (node?.posts?.nodes) { posts = node.posts; break; }
    }
    if (!posts) { failure = "posts_missing"; break; }
    if (totalPages === null) totalPages = posts.pageInfo?.totalPages ?? null;
    pagesWalked += 1;
    for (const node of posts.nodes) {
      const authors = Array.isArray(node?.authors) ? node.authors : [];
      const exact = authors.some((a) => normNameKey(a?.name) === target);
      if (!exact) continue;
      // Evidence-based text scope: text rows are resourceType "post" (typename
      // PostResourceType). Video/gallery/audio resource types are non-text surface —
      // same scope as the adapter, auditable via type_counts.
      const rtype = String(node?.resourceType ?? node?.__typename ?? "unknown").toLowerCase();
      voxTypeCounts[rtype] = (voxTypeCounts[rtype] || 0) + 1;
      if (rtype !== "post") { voxExcluded += 1; continue; }
      const permalink = typeof node?.permalink === "string" ? node.permalink : null;
      if (!permalink) continue;
      const key = normUrl(permalink);
      if (seen.has(key)) continue;
      seen.add(key);
      urls.push(permalink);
    }
    if (page % 25 === 0) console.error(`vox walk ${slug}: page ${page}/${totalPages ?? "?"}, urls ${urls.length}`);
    if (posts.pageInfo?.hasNextPage !== true) break;
    if (totalPages !== null && page >= totalPages) break;
  }
  const exhaustive = failure === null && totalPages !== null && pagesWalked >= totalPages && urls.length > 0;
  return {
    source: "independent_vox_ssr_author_archive",
    baseline_query: `https://www.vox.com/authors/${slug}[?page=N]`,
    crawl_cutoff: new Date().toISOString(),
    exhaustive,
    baseline_partial_reason: exhaustive ? null : (failure ? `walk incomplete: ${failure}` : "totalPages not fully walked"),
    expected_count: exhaustive ? urls.length : null,
    collected_count: urls.length,
    expected_urls: urls,
    walk_failure: failure,
    type_counts: voxTypeCounts,
    excluded_non_text_count: voxExcluded,
    walk_telemetry: {
      pages_requested: pagesRequested ?? pagesWalked,
      pages_succeeded: pagesWalked,
      terminal_page: totalPages,
      stop_reason: failure || (pagesWalked >= (totalPages || Infinity) ? "total_pages_reached" : "chain_open"),
      last_cursor: pagesWalked > 0 ? `page:${pagesWalked}` : null,
      page_size: 10,
      elapsed_ms: Date.now() - voxWalkStarted,
      max_pages_constant: MAX_PAGES,
      request_url_pattern: `https://www.vox.com/authors/${slug}/archives/<N>`,
    },
  };
}

// --- Independent New Yorker baseline: __PRELOADED_STATE__ recentWork pagination ---

async function baselineNewYorker(seed) {
  const nyWalkStarted = Date.now();
  let nyPagesWalked = 0;
  const slug = authorSlugOf(seed.name);
  const urls = [];
  const nyTypeCounts = {};
  let nyExcluded = 0;
  let nyScanned = 0;
  let chainEnded = false;
  const seen = new Set();
  let failure = null;
  let total = null;
  let pageCount = 0;
  const MAX_PAGES = 120;
  // First page is the contributor SSR; subsequent pages use the nextPage URL pattern
  // exposed in window.__PRELOADED_STATE__.transformed.recentWork.
  let nextUrl = `https://www.newyorker.com/contributors/${slug}`;
  while (nextUrl && pageCount < MAX_PAGES) {
    if (pageCount > 0) await new Promise((r) => setTimeout(r, 400));
    pageCount += 1;
    let html;
    try {
      const resp = await fetch(nextUrl, { headers: BROWSER_UA });
      if (!resp.ok) { failure = `http_${resp.status}`; break; }
      html = await resp.text();
    } catch { failure = "fetch_error"; break; }
    const m = /window\.__PRELOADED_STATE__\s*=\s*(\{[\s\S]*?\});\s*<\/script>/.exec(html);
    if (!m) { failure = "preloaded_state_missing"; break; }
    let data;
    try { data = JSON.parse(m[1]); } catch { failure = "preloaded_state_malformed"; break; }
    nyPagesWalked += 1;
    const rw = data?.transformed?.recentWork || {};
    if (total === null && typeof rw.total === "number") total = rw.total;
    for (const item of rw.items || []) {
      nyScanned += 1;
      const ctype = String(item?.contentType ?? "unknown").toLowerCase();
      nyTypeCounts[ctype] = (nyTypeCounts[ctype] || 0) + 1;
      if (ctype !== "article") { nyExcluded += 1; continue; }
      const raw = typeof item?.url === "string" ? item.url : typeof item?.permalink === "string" ? item.permalink : null;
      if (!raw) continue;
      const permalink = raw.startsWith("http") ? raw : `https://www.newyorker.com${raw}`;
      const key = normUrl(permalink);
      if (seen.has(key)) continue;
      seen.add(key);
      urls.push(permalink);
    }
    const np = rw.nextPage;
    const npRaw = typeof np === "string" && np ? np : (np && typeof np.url === "string" ? np.url : null);
    const npResolved = npRaw ? (npRaw.startsWith("http") ? npRaw : `https://www.newyorker.com${npRaw}`) : null;
    if (!npResolved) { chainEnded = true; break; } // pagination chain positively ended
    if (npResolved === nextUrl) { failure = "cursor_not_advancing"; break; } // loop guard — never positive closure
    nextUrl = npResolved;
  }
  // Exhaustion semantics: the pagination CHAIN must positively end or the scan must cover
  // the archive's declared ALL-content total. expected_count is the filtered TEXT subset —
  // total is all-content, so text-count >= total is the wrong invariant whenever any
  // non-text row exists. Reconciliation: scanned ≈ text + excluded_non_text.
  const exhaustive = failure === null && total !== null && (chainEnded || nyScanned >= total);
  return {
    source: "independent_newyorker_preloaded_state",
    baseline_query: `https://www.newyorker.com/contributors/${slug}[+nextPage chain]`,
    crawl_cutoff: new Date().toISOString(),
    exhaustive,
    baseline_partial_reason: exhaustive ? null : (failure ? `walk incomplete: ${failure}` : `scanned ${nyScanned}/${total ?? "?"} — chain not positively ended`),
    scanned_rows: nyScanned,
    expected_count: exhaustive ? urls.length : null,
    collected_count: urls.length,
    expected_urls: urls,
    walk_failure: failure,
    type_counts: nyTypeCounts,
    excluded_non_text_count: nyExcluded,
    walk_telemetry: {
      pages_requested: nyPagesWalked,
      pages_succeeded: nyPagesWalked,
      terminal_page: nyPagesWalked,
      scanned_rows: nyScanned,
      stop_reason: failure || (chainEnded ? "chain_positive_end" : "chain_open"),
      last_cursor: nextUrl ?? null,
      page_size: 20,
      elapsed_ms: Date.now() - nyWalkStarted,
      max_pages_constant: null, // NY walk is total-count bounded, not page-cap bounded
      request_url_pattern: `https://www.newyorker.com/contributors/${slug}?page=<N>`,
    },
  };
}

// --- Independent Aeon baseline: official GraphQL authoredArticles cursor chain ---
// Reimplemented directly (no pipeline import) per the independence rule.

async function baselineAeon(seed) {
  const aeonWalkStarted = Date.now();
  const slug = authorSlugOf(seed.name);
  const urls = [];
  const seen = new Set();
  let failure = null;
  let afterCursor = null;
  let pages = 0;
  const MAX_PAGES = 100;
  let chainComplete = false;
  const QUERY = `query getAeonUserAuthoredArticles($slug: String!, $afterCursor: String) {
  author(slug: $slug) {
    authoredArticles: articles(site: aeon, first: 12, after: $afterCursor) {
      nodes { slug title type publishedAt }
      pageInfo { hasNextPage endCursor }
    }
  }
}`;
  while (pages < MAX_PAGES) {
    pages += 1;
    if (pages > 1) await new Promise((r) => setTimeout(r, 500));
    let payload;
    try {
      const resp = await fetch("https://api.aeonmedia.co/graphql", {
        method: "POST",
        headers: { "content-type": "application/json", "user-agent": UA["user-agent"] },
        body: JSON.stringify({ query: QUERY, variables: { slug, afterCursor } }),
      });
      if (!resp.ok) { failure = `http_${resp.status}`; break; }
      payload = JSON.parse(await resp.text());
    } catch { failure = "fetch_error"; break; }
    const author = payload?.data?.author;
    if (author === null) { failure = "author_not_found"; break; }
    const authored = author?.authoredArticles;
    if (!authored || !Array.isArray(authored.nodes)) { failure = "malformed_graphql_response"; break; }
    for (const node of authored.nodes) {
      const type = String(node?.type ?? "");
      if (type !== "essay" && type !== "idea") continue;
      const nslug = String(node?.slug ?? "");
      if (!nslug || seen.has(nslug)) continue;
      seen.add(nslug);
      urls.push(`https://aeon.co/${type === "idea" ? "ideas" : "essays"}/${nslug}`);
    }
    const pi = authored.pageInfo || {};
    if (pi.hasNextPage !== true) { chainComplete = true; break; }
    const end = typeof pi.endCursor === "string" && pi.endCursor ? pi.endCursor : null;
    if (!end || end === afterCursor) { failure = "cursor_not_advancing"; break; }
    afterCursor = end;
  }
  const exhaustive = failure === null && chainComplete;
  return {
    source: "independent_aeon_graphql_authored",
    baseline_query: "api.aeonmedia.co/graphql authoredArticles cursor chain",
    crawl_cutoff: new Date().toISOString(),
    exhaustive,
    baseline_partial_reason: exhaustive ? null : `walk incomplete: ${failure || "budget exhausted"}`,
    expected_count: exhaustive ? urls.length : null,
    collected_count: urls.length,
    walk_telemetry: {
      pages_requested: pages,
      pages_succeeded: pages,
      terminal_page: pages,
      stop_reason: exhaustive ? "exhausted" : "bounded_walk",
      last_cursor: afterCursor ?? null,
      page_size: 12,
      elapsed_ms: Date.now() - aeonWalkStarted,
      max_pages_constant: MAX_PAGES,
      request_url_pattern: "aeon GraphQL authoredArticles cursor chain first:12",
    },
    expected_urls: urls,
    walk_failure: failure,
  };
}


// --- Independent Atlantic baseline: SSR runtime-config key + AuthorLatestPage cursor chain ---
// Contract verified live 2026-12-11: SSR exposes GRAPHQL_API_URL/GRAPHQL_API_KEY public
// frontend config; river edges carry exact authors[].displayName. Independent
// reimplementation — zero pipeline imports.

async function baselineAtlantic(seed) {
  const atlWalkStarted = Date.now();
  const atlFailTelemetry = (requested, succeeded, stopReason, cursor = null) => ({
    pages_requested: requested,
    pages_succeeded: succeeded,
    terminal_page: succeeded,
    stop_reason: stopReason,
    last_cursor: cursor,
    page_size: 40,
    elapsed_ms: Date.now() - atlWalkStarted,
    max_pages_constant: 150,
    request_url_pattern: "theatlantic.com author SSR + GraphQL cursor chain first:40",
  });
  const slug = authorSlugOf(seed.name);
  const target = normNameKey(seed.name);
  const urls = [];
  const seen = new Set();
  let failure = null;
  // Step 1: SSR fetch for runtime config + first-page river.
  let html;
  try {
    const resp = await fetch(`https://www.theatlantic.com/author/${slug}/`, {
      headers: { "user-agent": "Frontend/1.0 (The Atlantic)", accept: "text/html" },
    });
    if (!resp.ok) return { source: "independent_atlantic_graphql", baseline_query: slug, crawl_cutoff: new Date().toISOString(), exhaustive: false, baseline_partial_reason: `ssr http_${resp.status}`, expected_count: null, expected_urls: [], walk_failure: `http_${resp.status}`, walk_telemetry: atlFailTelemetry(1, 0, "transport_failure") };
    html = await resp.text();
  } catch { return { source: "independent_atlantic_graphql", baseline_query: slug, crawl_cutoff: new Date().toISOString(), exhaustive: false, baseline_partial_reason: "ssr fetch_error", expected_count: null, expected_urls: [], walk_failure: "fetch_error", walk_telemetry: atlFailTelemetry(1, 0, "transport_failure") }; }
  const keyMatch = /GRAPHQL_API_KEY\\?":\\?"([^"\\]+)"/.exec(html) || /GRAPHQL_API_KEY[^a-zA-Z0-9]+([A-Za-z0-9_-]{8,})/.exec(html);
  const apiKey = keyMatch ? keyMatch[1] : null;
  if (!apiKey) {
    return { source: "independent_atlantic_graphql", baseline_query: slug, crawl_cutoff: new Date().toISOString(), exhaustive: false, baseline_partial_reason: "graphql api key not found in SSR", expected_count: null, expected_urls: [], walk_failure: "api_key_missing", walk_telemetry: atlFailTelemetry(1, 1, "parse") };
  }
  const collectEdges = (edges) => {
    for (const edge of edges || []) {
      const node = edge?.node || {};
      // Text bibliography scope only: VideoArticle rows are non-text surface and must be
      // excluded exactly like substack podcast/restack/thread rows (independent evidence:
      // 8/4305 Derek rows are VideoArticle).
      const typename = String(node.__typename ?? "");
      if (typename && typename !== "BlogArticle" && typename !== "MagazineArticle") continue;
      const authors = Array.isArray(node.authors) ? node.authors : [];
      if (!authors.some((a) => normNameKey(a?.displayName) === target)) continue;
      const url = typeof node.url === "string" ? node.url : null;
      if (!url) continue;
      const key = normUrl(url);
      if (seen.has(key)) continue;
      seen.add(key);
      urls.push(url);
    }
  };
  // Step 2: first-page river from dehydrated urqlState.
  let endCursor = null;
  let hasNext = false;
  const nm = /<script id="__NEXT_DATA__" type="application\/json">([\s\S]*?)<\/script>/.exec(html);
  if (!nm) return { source: "independent_atlantic_graphql", baseline_query: slug, crawl_cutoff: new Date().toISOString(), exhaustive: false, baseline_partial_reason: "next_data missing", expected_count: null, expected_urls: [], walk_failure: "next_data_missing", walk_telemetry: atlFailTelemetry(1, 1, "parse") };
  try {
    const nd = JSON.parse(nm[1]);
    const urqlState = nd?.props?.pageProps?.urqlState || {};
    for (const entry of Object.values(urqlState)) {
      const d = typeof entry?.data === "string" ? JSON.parse(entry.data) : entry?.data;
      const river = d?.author?.river;
      if (river?.edges) {
        collectEdges(river.edges);
        endCursor = river.pageInfo?.endCursor || null;
        hasNext = river.pageInfo?.hasNextPage === true;
        break;
      }
    }
  } catch { failure = "ssr_parse_error"; }
  // Step 3: cursor chain via GraphQL.
  const QUERY = "query AuthorLatestPage($slug: String!, $after: String) { author(slug: $slug) { river(first: 40, after: $after) { edges { cursor node { __typename id title dek url authors { id displayName url } datePublished } } pageInfo { hasNextPage endCursor } } } }";
  let pages = 0;
  const MAX_PAGES = 150;
  while (hasNext && endCursor && pages < MAX_PAGES && !failure) {
    pages += 1;
    if (pages > 1) await new Promise((r) => setTimeout(r, 350));
    try {
      const resp = await fetch("https://graphql.theatlantic.com/", {
        method: "POST",
        headers: {
          "content-type": "application/json",
          "x-api-key": apiKey,
          "x-forwarded-host": "www.theatlantic.com",
          "user-agent": "Frontend/1.0 (The Atlantic)",
        },
        body: JSON.stringify({ operationName: "AuthorLatestPage", query: QUERY, variables: { slug, after: endCursor } }),
      });
      if (!resp.ok) { failure = `http_${resp.status}`; break; }
      const payload = JSON.parse(await resp.text());
      const river = payload?.data?.author?.river;
      if (!river) { failure = payload?.errors ? "graphql_errors" : "malformed_response"; break; }
      collectEdges(river.edges);
      const pi = river.pageInfo || {};
      const newCursor = typeof pi.endCursor === "string" && pi.endCursor ? pi.endCursor : null;
      hasNext = pi.hasNextPage === true;
      if (hasNext && (!newCursor || newCursor === endCursor)) { failure = "cursor_not_advancing"; break; }
      endCursor = newCursor;
    } catch { failure = "fetch_error"; break; }
  }
  const exhausted = failure === null && hasNext === false && urls.length > 0;
  return {
    source: "independent_atlantic_graphql_author_river",
    baseline_query: `graphql.theatlantic.com AuthorLatestPage slug=${slug}`,
    crawl_cutoff: new Date().toISOString(),
    exhaustive: exhausted,
    baseline_partial_reason: exhausted ? null : `walk incomplete: ${failure || (hasNext ? "budget/chain incomplete" : "zero exact-author rows")}`,
    expected_count: exhausted ? urls.length : null,
    collected_count: urls.length,
    walk_telemetry: {
      // Logical archive pages = initial SSR archive page + GraphQL cursor pages.
      pages_requested: pages + 1,
      pages_succeeded: pages + 1,
      terminal_page: pages + 1,
      stop_reason: exhausted ? "exhausted" : "bounded_walk",
      last_cursor: endCursor ?? null,
      page_size: 40,
      elapsed_ms: Date.now() - atlWalkStarted,
      max_pages_constant: MAX_PAGES,
      request_url_pattern: "theatlantic.com author SSR + GraphQL cursor chain first:40",
    },
    expected_urls: urls,
    walk_failure: failure,
  };
}


// Independent copies of the production registry normalization contract. This comparator
// must remain implementation-independent, but key canonicalization itself is part of the
// public registry contract being measured: www prefixes are not distinct hosts and X
// underscores/punctuation normalize exactly like author-key slugs.
function normalizeRegistryDomainIndependent(raw) {
  const trimmed = String(raw || "").trim().toLowerCase();
  if (!trimmed) return "";
  try {
    const parsed = new URL(trimmed.includes("://") ? trimmed : `https://${trimmed}`);
    return parsed.hostname.toLowerCase().replace(/^www\./, "").replace(/\.$/, "");
  } catch {
    return trimmed.replace(/^www\./, "").replace(/\.$/, "");
  }
}
function normalizeAuthorKeySlugIndependent(raw) {
  const norm = String(raw || "")
    .trim()
    .toLowerCase()
    .replace(/^@+/, "")
    .replace(/[^\p{L}\p{N}]+/gu, " ")
    .replace(/\s+/g, " ")
    .trim();
  return norm.replace(/\s+/g, "-").slice(0, 120);
}
function productionCompositeKeyOfSeed(seed) {
  const domain = normalizeRegistryDomainIndependent(seed.domain);
  const slug = seed.handle ? normalizeAuthorKeySlugIndependent(seed.handle) : normalizeAuthorKeySlugIndependent(seed.name);
  return `${domain}::${slug}`;
}

// --- Comparison, scoped to the baseline's source domain ---

function baselineDomainOf(seed, baseline) {
  if (normalizeRegistryDomainIndependent(seed.domain) === "x.com") return ["x.com", "twitter.com"];
  return [normalizeRegistryDomainIndependent(seed.domain)];
}

function compare(seed, baseline, persistedAuthors, keyCollisionCount = 1) {
  const seedName = seed.name.trim().toLowerCase();
  // Identity-masking fix: collect ALL non-alias candidate records (exact domain+name first,
  // then same-name cross-domain). Composite-alias copies are deduped by canonical author_id;
  // genuinely divergent live ids surface as duplicates rather than being masked by .find().
  const fullRecords = persistedAuthors.filter((rec) => rec && typeof rec.alias_of !== "string");
  // Resolution order mirrors the registry identity surface being validated:
  // 1. exact composite key (x.com::balajis) — strongest seed-level binding;
  // 2. strong person-level anchor (x.com/<handle>, bsky profile) in same_as/cross-platform evidence;
  // 3. display-name fallback — weakest, still surfaces divergent live ids.
  // personId is matrix measurement metadata ONLY — it must never create or match production
  // identity evidence. Production composite surface is actual handle when present, otherwise
  // normalized display-name slug. Explicit person id outranks display name only for
  // comparator-mechanics probes (synthetic keys, labeled comparator-only).
  const seedDomainCanonical = normalizeRegistryDomainIndependent(seed.domain);
  const seedHandle = (seed.handle || "").toLowerCase();
  const seedHandleSlug = normalizeAuthorKeySlugIndependent(seed.handle);
  const seedSlug = normalizeAuthorKeySlugIndependent(seed.name);
  const seedKeyExact = `${seedDomainCanonical}::${seedHandleSlug || seedSlug}`;
  // Namesake collision guard: when multiple seeds in the same run resolve to the same
  // production key (same display-name slug on the same host, no distinguishing handle), the
  // name-derived composite is diagnostic-only — neither seed may inherit the catalog through
  // slug collision. Strong keyed platform anchors (x.com/<handle>) remain verifying evidence.
  // Uncorroborated name-derived composite keys are diagnostic-only in ALL cases — a
  // single-seed retry/shard for person B must never inherit person A's same-host same-name
  // record through slug collision. Only HANDLE-derived composite keys (platform-person
  // corroboration at seed level) count as verification evidence. The collision guard stays
  // as an additional multi-seed mask, but the single-seed case is now closed too.
  const compositeMatches = keyCollisionCount > 1 ? [] : fullRecords.filter((rec) => {
    const ck = String(rec.__composite_key || "").toLowerCase();
    if (!seedHandleSlug) return false; // name-derived keys never verify
    if (ck === seedKeyExact) return true;
    if (ck === `${seedDomainCanonical}::${seedHandleSlug}`) return true;
    return false;
  });
  const profileMatches = fullRecords.filter((rec) => {
    if (!seed.profileUrl) return false;
    const target = normUrl(seed.profileUrl);
    if (!target) return false;
    const urls = [rec.profile_url, ...(rec.same_as || [])].map((u) => normUrl(u));
    return urls.includes(target);
  });
  const platformPerson = baseline?.platform_person && typeof baseline.platform_person === "object" ? baseline.platform_person : null;
  const platformPersonMatches = platformPerson && platformPerson.platform === "substack" && platformPerson.ambiguous !== true
    ? fullRecords.filter((rec) => (rec.articles || []).some((article) => {
        const uid = article?.substack_user_id !== undefined && article?.substack_user_id !== null ? String(article.substack_user_id) : "";
        const handle = typeof article?.substack_byline_handle === "string" ? article.substack_byline_handle.trim().toLowerCase() : "";
        return (platformPerson.user_id && uid === String(platformPerson.user_id)) ||
          (platformPerson.handle && handle && handle === String(platformPerson.handle).toLowerCase());
      }))
    : [];
  const anchorMatches = fullRecords.filter((rec) => {
    if (!seedHandle) return false;
    const urls = [
      ...(rec.same_as || []),
      ...(rec.cross_platform_evidence || []).map((e) => e?.claim_source || ""),
    ].map((u) => String(u).toLowerCase());
    return urls.some((u) =>
      u.endsWith(`x.com/${seedHandle}`) || u.endsWith(`twitter.com/${seedHandle}`)
    );
  });
  const exactDomainMatches = fullRecords.filter((rec) =>
    String(rec.display_name || "").trim().toLowerCase() === seedName &&
    String(rec.domain || "").toLowerCase() === seed.domain
  );
  const sameNameMatches = fullRecords.filter((rec) =>
    String(rec.display_name || "").trim().toLowerCase() === seedName
  );
  // Union, never either/or: an exact-domain match must not hide divergent live same-name
  // records on other domains — those are precisely the duplicate-identity failures the
  // matrix exists to catch. Composite aliases dedupe by canonical id; divergent live ids survive.
  // Verified-match scoring (Alex review): weak display-name/domain evidence is DIAGNOSTIC ONLY.
  // Scoring requires a verified person-scoped match — exact composite key or strong person
  // anchor. Two same-name same-host people must NEVER inherit each other's catalog: when the
  // verified pool contains divergent live ids the row is ambiguous and excluded from verified
  // totals; when no verified match exists the row is unverified, never silently scored.
  const verifiedPool = [...new Map(
    [...compositeMatches, ...profileMatches, ...platformPersonMatches, ...anchorMatches].map((rec) => [String(rec.author_id || "").toLowerCase(), rec])
  ).values()];
  const diagnosticPool = [...new Map(
    [...exactDomainMatches, ...sameNameMatches].map((rec) => [String(rec.author_id || "").toLowerCase(), rec])
  ).values()];
  const candidatePool = [...new Map(
    [...verifiedPool, ...diagnosticPool].map((rec) => [String(rec.author_id || "").toLowerCase(), rec])
  ).values()];
  const verifiedIds = [...new Set(verifiedPool.map((rec) => String(rec.author_id || "").toLowerCase()).filter(Boolean))];
  const matchingIds = [...new Set(candidatePool.map((rec) => String(rec.author_id || "").toLowerCase()).filter(Boolean))];
  const matchVerified = verifiedIds.length === 1;
  const matchAmbiguous = verifiedIds.length > 1;
  const match = matchVerified ? verifiedPool.find((rec) => String(rec.author_id || "").toLowerCase() === verifiedIds[0]) || null : null;
  const TEXT_KINDS = new Set(["article", "newsletter", "x_article", "discussion", "qanda", undefined]);
  const allUrls = match
    ? (match.articles || [])
        .filter((a) => a.url && TEXT_KINDS.has(a.content_kind))
        .map((a) => a.url)
    : [];
  // Scope: baseline comparison only counts rows from the baseline's own source domain.
  // Cross-platform rows are reported separately — they are recall evidence for OTHER
  // baselines, never precision failures or recall successes for this one.
  const sourceDomains = baselineDomainOf(seed, baseline);
  // Canonical-host awareness: the archive API host (aaronrupar.substack.com) and the
  // canonical URL host (www.publicnotice.co) differ on custom-domain publications. Hosts
  // evidenced by the baseline's own canonical URLs are in-scope identity; unrelated
  // cross-platform domains stay out.
  for (const u of baseline.expected_urls || []) {
    const h = urlHost(u);
    if (h && !sourceDomains.includes(h)) sourceDomains.push(h);
  }
  const inScope = allUrls.filter((u) => sourceDomains.some((d) => urlHost(u) === d || urlHost(u).endsWith(`.${d}`)));
  const crossSource = allUrls.filter((u) => !inScope.includes(u));
  const expectedSet = new Map((baseline.expected_urls || []).map((u) => [normUrl(u), u]));
  const observedSet = new Map(inScope.map((u) => [normUrl(u), u]));
  const missing = [...expectedSet.keys()].filter((k) => !observedSet.has(k)).map((k) => expectedSet.get(k));
  // Extra-url semantics depend on baseline completeness: with an EXHAUSTIVE baseline,
  // observed-not-expected rows are proven false positives. With a partial baseline the same
  // rows may simply be uncollected truth — they are reported as unverifiable observations,
  // never as precision failures.
  const extra = [...observedSet.keys()].filter((k) => !expectedSet.has(k)).map((k) => observedSet.get(k));
  // Cutoff-aware extra semantics: pinned baselines are time-sensitive. Rows published after
  // the baseline crawl cutoff are legitimate new articles, not precision failures; undated
  // rows are precision-evidence incomplete; only pre-cutoff extras are proven false positives.
  const cutoffMs = baseline.crawl_cutoff ? Date.parse(baseline.crawl_cutoff) : NaN;
  const pubByUrl = new Map();
  for (const rec of candidatePool) {
    for (const a of rec.articles || []) {
      const nk = normUrl(a.url || "");
      if (nk && !pubByUrl.has(nk)) pubByUrl.set(nk, a.published_at || null);
    }
  }
  const classifyExtra = (u) => {
    const pub = pubByUrl.get(normUrl(u));
    const ms = pub ? Date.parse(pub) : NaN;
    if (!Number.isFinite(ms)) return "temporal_unknown";
    // Missing/unparseable cutoff means provenance incomplete: dated extras cannot be PROVEN
    // pre-cutoff, so they join temporal_unknown rather than masquerading as false positives.
    if (!Number.isFinite(cutoffMs)) return "temporal_unknown";
    if (ms > cutoffMs) return "post_cutoff_unscored";
    return "proven_false_positive";
  };
  const extraClassified = { post_cutoff_unscored: [], proven_false_positive: [], temporal_unknown: [] };
  for (const u of extra) extraClassified[classifyExtra(u)].push(u);
  const extrasAreProvenFalsePositives = baseline.exhaustive === true;
  return {
    author: seed.name,
    person_id: seed.personId || null,
    domain: seed.domain,
    baseline,
    persisted_found: Boolean(match),
    persisted_author_id: match?.author_id || null,
    // Verification semantics: unverified/ambiguous rows are excluded from verified totals —
    // weak name evidence remains visible only as diagnostics.
    match_verified: matchVerified,
    verified_author_ids: verifiedIds,
    match_ambiguous: matchAmbiguous,
    diagnostic_candidate_ids: [...new Set(diagnosticPool.map((rec) => String(rec.author_id || "").toLowerCase()).filter(Boolean))],
    matching_author_ids: matchingIds,
    x_article_proofs: seed.domain === "x.com" && match
      ? (match.articles || [])
          .filter((a) => a.content_kind === "x_article")
          .map((a) => ({
            x_article_id: a.x_article_id || null,
            x_source_post_id: a.x_source_post_id || null,
            url: a.url || null,
            title: a.title || null,
            verified: a.x_article_verified === true,
            exact_match_reason: "user_id_scoped_timeline_enumeration",
          }))
      : undefined,
    x_scope_identity: seed.domain === "x.com" && match
      ? {
          handle: seed.handle || null,
          resolved_uid: (match.cross_platform_evidence || []).find((e) =>
            String(e?.publisher_domain || '').toLowerCase() === 'x.com' && e?.x_user_id
          )?.x_user_id || match.x_user_id || null,
        }
      : undefined,
    x_enumeration_matches_seed_count: seed.domain === "x.com" && match
      ? (() => {
          const entities = new Set(
            (match.articles || []).filter((a) => a.content_kind === "x_article" && a.x_article_id).map((a) => a.x_article_id)
          );
          // Official total lives on the corroborated x.com cross-platform edge as
          // recall_official_total (17 GitHub / 85 X / 3 Balaji / 0 Sven), never on the record root.
          const edge = (match.cross_platform_evidence || []).find((e) =>
            String(e?.publisher_domain || "").toLowerCase() === "x.com" && typeof e?.recall_official_total === "number"
          );
          const declared = edge ? edge.recall_official_total
            : typeof match.x_user_seed_tweet_count === "number" ? match.x_user_seed_tweet_count : null;
          return declared === null ? null : declared === entities.size;
        })()
      : undefined,
    observed_count_in_scope: inScope.length,
    observed_count_cross_source: crossSource.length,
    cross_source_urls_sample: crossSource.slice(0, 10),
    expected_count: baseline.expected_count,
    missing_urls: missing,
    extra_urls: extra,
    recall_vs_baseline: matchVerified && baseline.expected_count > 0 ? (baseline.expected_count - missing.length) / baseline.expected_count : null,
    precision_positive_zero: baseline.exhaustive === true && baseline.expected_count === 0 ? (inScope.length === 0) : null,
    extras_proven_false_positives: extrasAreProvenFalsePositives,
    extra_temporal_split: {
      post_cutoff_unscored: extraClassified.post_cutoff_unscored,
      post_cutoff_unscored_count: extraClassified.post_cutoff_unscored.length,
      proven_false_positive: extraClassified.proven_false_positive,
      proven_false_positive_count: baseline.exhaustive === true ? extraClassified.proven_false_positive.length : null,
      temporal_unknown: extraClassified.temporal_unknown,
      temporal_unknown_count: extraClassified.temporal_unknown.length,
      precision_evidence_incomplete: extraClassified.temporal_unknown.length > 0,
    },
    observed_not_in_partial_baseline: baseline.exhaustive === true ? [] : extra,
    baseline_exhaustive: baseline.exhaustive,
    pipeline_closure: !match
      ? "missing_registry_record"
      : matchVerified !== true
        ? "unverified_or_ambiguous"
        : match.bibliography_exhausted === true && (Array.isArray(match.next_archive_urls) ? match.next_archive_urls.length : 0) === 0
          ? "positive_exhausted"
          : Array.isArray(match.next_archive_urls) && match.next_archive_urls.length > 0
            ? "open_continuation"
            : "not_proven",
    pipeline_open_continuation_count: match && Array.isArray(match.next_archive_urls) ? match.next_archive_urls.length : null,
    pipeline_enrichment_status: match?.enrichment_status || null,
  };
}

const matrixStartedAt = new Date().toISOString();
const seeds = parseSeeds(seedsRaw);
// X mechanism controls: exact-account recall proofs (official-total closure) and negative
// controls. These rows are mechanism evidence, NEVER natural-person sample slots.
const X_CONTROL_HANDLES = new Set(["x", "github", "balajis", "sven_beckert"]);
// Discriminator: natural-person overlay rows carry explicit person:<id> measurement metadata;
// mechanism-control rows are bare handles. Handle-only matching would wrongly exclude the
// legitimate balajis natural-person overlay row from person aggregation.
const isMechanismControl = (seed) => seed.domain === "x.com" && X_CONTROL_HANDLES.has((seed.handle || "").toLowerCase()) && !seed.personId;
if (seeds.length === 0) {
  console.error("FATAL: BASELINE_SEEDS empty or unparseable");
  process.exit(2);
}
const persisted = loadPersistedAuthors(storePath);
// Google News ledger counts per author. Real ledger shape: {schema_version, updated_at,
// candidates:[{decode_reason, target_url, verification_state, ...}]} keyed by
// sha256(normalizeAuthorKeyName(name).toLowerCase()) — the matrix HAS the seed names, so it
// computes the same hash and looks the key up directly; no reverse mapping needed.
import { createHash } from "node:crypto";
const normalizeAuthorKeyNameLocal = (n) => String(n || "").trim().toLowerCase().replace(/^@+/, "").replace(/[^\p{L}\p{N}]+/gu, " ").replace(/\s+/g, " ").trim();
const sha256HexLocal = (v) => createHash("sha256").update(v, "utf8").digest("hex");
const googleNewsStoreObjects = (() => {
  try {
    if (storePath && fs.existsSync(storePath)) {
      return JSON.parse(fs.readFileSync(storePath, "utf8")).objects || {};
    }
  } catch { /* absent store = honest null */ }
  return {};
})();
// Jev budget-ledger batch truth: fresh matrix store → final monthly ledger IS the batch cost.
// Placed strictly after googleNewsStoreObjects initialization — no TDZ hazard, no
// catch-swallowed reference bugs.
const jevBudgetLedger = (() => {
  const month = new Date().toISOString().slice(0, 7);
  const key = `discover/jev-budget/v1/${month}.json`;
  const entry = googleNewsStoreObjects[key];
  if (!entry) return null;
  try {
    return JSON.parse(Buffer.from(entry.value, "base64").toString("utf8"));
  } catch { return null; }
})();

const googleNewsCountsFor = (name) => {
  const key = `authors/google-news-candidates/v1/${sha256HexLocal(normalizeAuthorKeyNameLocal(name))}.json`;
  const entry = googleNewsStoreObjects[key];
  if (!entry) return null;
  try {
    const ledger = JSON.parse(Buffer.from(entry.value, "base64").toString("utf8"));
    const candidates = Array.isArray(ledger.candidates) ? ledger.candidates : [];
    // Decode taxonomy truth: budget/circuit states are cost-control behavior (no decode
    // attempt happened), NEVER decode failures. Only attempted failure classes count.
    const ATTEMPTED_FAILURE = new Set(["google_news_decode_error", "google_news_decode_failed", "google_news_decode_missing_target", "decode_error", "decode_failed", "decode_missing_target", "decode_timeout"]);
    const NOT_ATTEMPTED = new Set(["google_news_decode_not_requested", "google_news_decode_budget_exhausted", "google_news_decode_circuit_open", "not_requested", "budget_exhausted", "circuit_open"]);
    const withReason = candidates.filter((c) => c && c.target_url == null && typeof c.decode_reason === "string" && c.decode_reason);
    const decodeFails = withReason.filter((c) => ATTEMPTED_FAILURE.has(c.decode_reason) || (!NOT_ATTEMPTED.has(c.decode_reason))).length;
    const decodeNotAttempted = withReason.filter((c) => NOT_ATTEMPTED.has(c.decode_reason)).length;
    return { candidates: candidates.length, decode_failures: decodeFails, decode_not_attempted: decodeNotAttempted };
  } catch { return null; }
};
// Optional fixed-overlay seed evidence manifest (the same audited manifest used by the
// enrichment harness). Exact author-archive/profile URLs are seed-level corroboration;
// bare publication roots are intentionally NOT person-scoped and cannot verify identity.
const seedEvidenceByKey = (() => {
  const path = process.env.BASELINE_OVERLAY_MANIFEST || process.env.COLD_START_OVERLAY_MANIFEST || "";
  if (!path || !fs.existsSync(path)) return new Map();
  try {
    const raw = JSON.parse(fs.readFileSync(path, "utf8"));
    const out = new Map();
    for (const [key, entry] of Object.entries(raw)) {
      const profileUrl = typeof entry?.profileUrl === "string" ? entry.profileUrl.trim() : "";
      if (!profileUrl) continue;
      try {
        const parsed = new URL(profileUrl);
        if (parsed.pathname.replace(/\/+$/, "") === "") continue; // publication root is not person evidence
        out.set(key.toLowerCase(), profileUrl);
      } catch { /* malformed manifest entries carry no evidence */ }
    }
    return out;
  } catch {
    return new Map();
  }
})();
for (const seed of seeds) {
  const rawMeasurementKey = `${seed.domain.trim().toLowerCase()}::${(seed.handle || seed.name).toLowerCase().replace(/\s+/g, "-")}`;
  const evidenceUrl = seedEvidenceByKey.get(rawMeasurementKey)
    || seedEvidenceByKey.get(productionCompositeKeyOfSeed(seed).toLowerCase());
  if (evidenceUrl) seed.profileUrl = evidenceUrl;
}

// Harness cost-instrumentation sidecar: written by coldstart-validation next to the R2 dump.
const costInstr = (() => {
  try {
    const summaryPath = process.env.BASELINE_SUMMARY_PATH || process.env.COLD_START_SUMMARY_PATH
      || (storePath ? storePath.replace(/\.json$/, "") + ".summary.json" : "");
    if (summaryPath && fs.existsSync(summaryPath)) {
      const parsed = JSON.parse(fs.readFileSync(summaryPath, "utf8"));
      return parsed.cost_instrumentation || null;
    }
  } catch { /* absent sidecar = unmeasured, honestly null */ }
  return null;
})();
const cutoff = new Date().toISOString();
const rows = [];
const keyOfSeed = (s) => productionCompositeKeyOfSeed(s);
const rawMeasurementKeyOfSeed = (s) => `${s.domain}::${(s.handle || "").toLowerCase() || s.name.trim().toLowerCase().replace(/\s+/g, "-")}`;
const keyCollisionCounts = new Map();
for (const s of seeds) {
  const k = keyOfSeed(s);
  keyCollisionCounts.set(k, (keyCollisionCounts.get(k) || 0) + 1);
}
for (const seed of seeds) {
  process.stderr.write(`baseline: ${seed.name}@${seed.domain}\n`);
  const baseline = await collectBaseline(seed);
  {
    const row = compare(seed, baseline, persisted, keyCollisionCounts.get(keyOfSeed(seed)) || 1);
    // Failure taxonomy + wall-clock per author row: diagnosable rather than numeric silence.
    const wf = baseline.walk_failure || null;
    row.failure_class = wf === null ? "none"
      : /429/.test(wf) ? "http_429"
      : /http_5\d\d/.test(wf) ? "http_5xx"
      : /cursor|chain/.test(wf) ? "chain_integrity"
      : /timeout|fetch|network|abort/i.test(wf) ? "network"
      : "unknown";
    row.walk_elapsed_ms = baseline.walk_telemetry?.elapsed_ms ?? null;
    // Cost/latency acceptance contract: explicit zeros for measured-but-unused, explicit null
    // + incomplete flag for unmeasured — "free" and "unmeasured" must never look identical.
    row.baseline_walk_elapsed_ms = baseline.walk_telemetry?.elapsed_ms ?? null;
    // total = baseline walk + measured enrichment. Discovery is a batch-level phase, honestly
    // not row-allocatable — it stays out rather than being faked into row totals.
    const baseMs = baseline.walk_telemetry?.elapsed_ms;
    const enrichMs = costInstr?.per_seed_enrich_ms?.[rawMeasurementKeyOfSeed(seed)];
    row.total_row_elapsed_ms = (baseMs != null && enrichMs != null) ? baseMs + enrichMs : null;
    row.discovery_elapsed_ms = null;   // worker-side discovery timing: not yet persisted on records
    // Worker-side enrichment wall-clock: real measured values from the instrumented harness
    // summary sidecar when present — zeros/nulls are configuration truth, never unmeasured.
    row.enrich_elapsed_ms = costInstr?.per_seed_enrich_ms?.[rawMeasurementKeyOfSeed(seed)] ?? null;
    row.jev_configured = costInstr ? costInstr.jev_configured === true : null;
    row.firecrawl_configured = costInstr ? costInstr.firecrawl_configured === true : null;
    // Provider request truth: when instrumentation is active, host-keyed counts are MEASURED.
    // Zero means the instrumented worker chain really made zero calls to that provider host.
    const instrumented = costInstr?.active === true;
    const hostCount = (re) => instrumented
      ? Object.entries(costInstr.http_requests_by_host || {}).filter(([h]) => re.test(h)).reduce((a, [, n]) => a + n, 0)
      : null;
    row.firecrawl_requests = hostCount(/firecrawl/i) ?? (instrumented ? 0 : null);
    row.firecrawl_credits_estimated = row.firecrawl_requests;
    row.jev_requests = hostCount(/typesafe|jev/i) ?? (instrumented ? 0 : null);
    row.jev_input_tokens = null;   // token-level metering not exposed by the Jev client yet
    row.jev_output_tokens = null;
    row.jev_cost_usd_estimated = null;
    row.http_requests_by_host = instrumented ? costInstr.http_requests_by_host : null;
    const gn = googleNewsCountsFor(seed.name);
    // invoked truth: a persisted ledger (even empty) proves the recall layer ran — zero results
    // is a measured true negative, NEVER conflated with not-invoked null.
    row.google_news_invoked = gn !== null;
    row.google_news_candidate_count = gn ? gn.candidates : null;
    row.google_news_decode_failures = gn ? gn.decode_failures : null;
    row.google_news_decode_not_attempted = gn ? gn.decode_not_attempted : null;
    row.error_counts_by_class = {
      http_429: /429/.test(wf || "") ? 1 : 0,
      http_5xx: /http_5\d\d/.test(wf || "") ? 1 : 0,
      timeout: /timeout|abort/i.test(wf || "") ? 1 : 0,
      parse: 0,
      chain_integrity: /cursor|chain/.test(wf || "") ? 1 : 0,
      credential_missing: 0,
      bot_blocked: 0,
    };
    // Honest accounting state: when harness instrumentation is active, measured zeros are real
    // zeros. Token-level Jev metering and discovery timing remain unmeasured — incomplete stays
    // true until those are null-free, but cost evidence is no longer absent.
    // Acceptance model: incomplete means an APPLICABLE measurement is absent. Unconfigured Jev
    // (zero tokens = configuration truth) and policy-stripped Firecrawl (zero = policy truth)
    // do NOT make accounting incomplete. Discovery is batch-level, never row-allocatable.
    row.cost_accounting_incomplete = !(instrumented
      && row.enrich_elapsed_ms !== null
      && row.google_news_invoked === true);
    rows.push({ ...row, mechanism_control: isMechanismControl(seed), crawl_cutoff: cutoff, baseline_crawl_cutoff: baseline.crawl_cutoff ?? null, baseline_crawl_cutoff_provenance: baseline.crawl_cutoff_provenance ?? null, matrix_generated_at: cutoff, baseline_provenance_incomplete: baseline.provenance_incomplete === true });
  }
}
// --- Person-level aggregation ---
// Canonical person key = normalized natural-person name. Cross-platform seed rows for
// the same person are evidence rows underneath one person object — never extra sample
// slots. Person-level recall/precision aggregates per-platform truth WITHOUT averaging
// away a failed platform: any platform with missing rows or a non-exhaustive baseline
// is reported explicitly in failed_platforms/partial_platforms.
function personKeyOf(name, explicitId) {
  // Explicit seed-inventory person ids are the canonical key — normalized display names
  // are NOT safe (namesakes collide) and remain only a legacy fallback for unprefixed seeds.
  if (explicitId) return explicitId;
  return String(name || "").toLowerCase().replace(/\s+/g, " ").trim();
}
const personMap = new Map();
for (const row of rows) {
  // Mechanism controls (@X/@github org/brand accounts) are NEVER natural-person sample
  // slots — excluded from person aggregation entirely, retained only in mechanism_controls.
  if (row.mechanism_control === true) continue;
  const key = personKeyOf(row.author, row.person_id);
  if (!personMap.has(key)) {
    personMap.set(key, {
      canonical_person_key: key,
      display_name: row.author,
      platform_rows: [],
      distinct_platforms: [],
      person_recall_min: null, // worst platform recall — a failed platform is never hidden by the mean
      person_precision_positive_zero_failures: 0,
      failed_platforms: [],
      partial_platforms: [],
      all_platform_baselines_exhaustive: true,
    });
  }
  const person = personMap.get(key);
  person.platform_rows.push({
    domain: row.domain,
    baseline_source: row.baseline.source,
    baseline_query: row.baseline.baseline_query,
    crawl_cutoff: row.crawl_cutoff,
    exhaustive: row.baseline_exhaustive,
    expected_count: row.expected_count,
    observed_in_scope: row.observed_count_in_scope,
    observed_cross_source: row.observed_count_cross_source,
    missing_urls: row.missing_urls,
    extra_urls: row.extra_urls,
    recall: row.recall_vs_baseline,
    precision_positive_zero: row.precision_positive_zero,
    persisted_found: row.persisted_found,
    persisted_author_id: row.persisted_author_id,
    matching_author_ids: row.matching_author_ids,
    match_verified: row.match_verified,
    verified_author_ids: row.verified_author_ids || [],
    pipeline_closure: row.pipeline_closure,
    pipeline_open_continuation_count: row.pipeline_open_continuation_count,
    pipeline_enrichment_status: row.pipeline_enrichment_status,
  });
  if (!person.distinct_platforms.includes(row.domain)) person.distinct_platforms.push(row.domain);
  if (row.recall_vs_baseline !== null) {
    person.person_recall_min = person.person_recall_min === null
      ? row.recall_vs_baseline
      : Math.min(person.person_recall_min, row.recall_vs_baseline);
  }
  if ((row.missing_urls.length > 0 || row.match_verified !== true) && !person.failed_platforms.includes(row.domain)) person.failed_platforms.push(row.domain);
  if (!row.baseline_exhaustive) {
    person.partial_platforms.push(row.domain);
    person.all_platform_baselines_exhaustive = false;
  }
  if (row.precision_positive_zero === false) person.person_precision_positive_zero_failures += 1;
}
// Canonical consolidation verdict per person: an explicit person:<id> spanning multiple
// platform rows MUST converge to exactly one canonical author id. Distinct live ids across
// rows = duplicate_live (matrix failure independent of URL recall). One platform only with
// no cross-platform evidence rows = insufficient_evidence (not a failure, but flagged).
for (const person of personMap.values()) {
  const allIds = new Set();
  for (const prow of person.platform_rows) {
    for (const id of prow.matching_author_ids || []) allIds.add(id);
    if (prow.persisted_author_id) allIds.add(String(prow.persisted_author_id).toLowerCase());
  }
  person.canonical_author_ids = [...allIds];
  // Consolidation semantics (exact): verified canonical ids only — diagnostic candidates are
  // exposed separately but can never prove merge or single-platform success.
  const verifiedIdSet = new Set();
  const diagnosticIdSet = new Set();
  for (const prow of person.platform_rows) {
    for (const id of prow.verified_author_ids || []) verifiedIdSet.add(String(id).toLowerCase());
  }
  // Diagnostics computed only after the verified set is complete: an id diagnostic in one row
  // but verified in another must not remain incorrectly diagnostic.
  for (const prow of person.platform_rows) {
    for (const id of prow.matching_author_ids || []) {
      const lid = String(id).toLowerCase();
      if (!verifiedIdSet.has(lid)) diagnosticIdSet.add(lid);
    }
  }
  const matchedDomains = new Set(
    person.platform_rows.filter((prow) => prow.match_verified === true && prow.persisted_author_id).map((prow) => prow.domain)
  );
  const personRowCount = person.platform_rows.length;
  person.matched_platform_count = matchedDomains.size;
  person.canonical_author_ids = [...verifiedIdSet];
  person.diagnostic_candidate_ids = [...diagnosticIdSet];
  person.canonical_consolidation_status =
    verifiedIdSet.size > 1 ? "duplicate_live"
    : verifiedIdSet.size === 1 && matchedDomains.size >= 2 ? "merged"
    : verifiedIdSet.size === 1 && personRowCount === 1 ? "single_platform_verified"
    : verifiedIdSet.size === 1 && personRowCount > 1 ? "partial_insufficient_evidence"
    : personRowCount > 1 ? "partial_insufficient_evidence"
    : "single_platform_unverified";
}
const persons = [...personMap.values()];
// Batch-level cost summary per the acceptance model: discovery is batch-level truth
// (not_applicable in overlay-only regression mode), jev costs come from the persisted monthly
// budget ledger, provider-zero semantics distinguish unconfigured/stripped truth from gaps.
const googleAgg = rows.reduce((acc, r) => ({
  candidates: acc.candidates + (r.google_news_candidate_count || 0),
  decode_failures: acc.decode_failures + (r.google_news_decode_failures || 0),
  decode_not_attempted: acc.decode_not_attempted + (r.google_news_decode_not_attempted || 0),
  invoked_rows: acc.invoked_rows + (r.google_news_invoked === true ? 1 : 0),
  uninvoked_rows: acc.uninvoked_rows + (r.google_news_invoked === true ? 0 : 1),
}), { candidates: 0, decode_failures: 0, decode_not_attempted: 0, invoked_rows: 0, uninvoked_rows: 0 });
const { execSync: provExec } = await import("node:child_process");
const { createHash: provHash } = await import("node:crypto");
for (const person of personMap.values()) {
  // Pipeline closure is distinct from baseline exhaustiveness. A baseline can be perfectly
  // exhaustive while the system under test remains open/incomplete; never conflate them.
  person.pipeline_closure_states = person.platform_rows.map((prow) => ({
    domain: prow.domain,
    closure: prow.pipeline_closure,
    open_continuation_count: prow.pipeline_open_continuation_count,
    enrichment_status: prow.pipeline_enrichment_status,
  }));
  person.all_platforms_pipeline_exhausted = person.platform_rows.length > 0 &&
    person.platform_rows.every((prow) => prow.pipeline_closure === "positive_exhausted");
}

const artifact = {
  generated_at: cutoff,
  provenance: {
    git_head_sha: (() => { try { return provExec("git rev-parse HEAD", { encoding: "utf8" }).trim(); } catch { return null; } })(),
    git_branch: (() => { try { return provExec("git rev-parse --abbrev-ref HEAD", { encoding: "utf8" }).trim(); } catch { return null; } })(),
    matrix_started_at: matrixStartedAt,
    matrix_ended_at: new Date().toISOString(),
    seed_inventory_sha256: provHash("sha256").update(seedsRaw, "utf8").digest("hex"),
    seed_input: process.env.BASELINE_SEEDS_FILE || "env:BASELINE_SEEDS",
    store_path: storePath || null,
  },
  seed_count: seeds.length,
  distinct_person_count: persons.length,
  rows,
  persons,
  ordinary_post_negative_controls: {
    // Ordinary posts/replies/reposts encountered-but-not-admitted evidence. Rows do not yet
    // carry per-post rejection ledgers — the section is explicitly INCOMPLETE rather than
    // omitted, per acceptance honesty.
    status: "incomplete",
    reason: "row-level ordinary-post rejection evidence not yet persisted on x rows; negative control proof requires encountered-and-not-admitted counts",
  },
  mechanism_controls: rows.filter((r) => r.mechanism_control === true).map((r) => ({
    handle: r.handle || r.author,
    expected_count: r.expected_count,
    observed_count_in_scope: r.observed_count_in_scope,
    recall_vs_baseline: r.recall_vs_baseline ?? null,
    baseline_exhaustive: r.baseline_exhaustive,
    x_proof: r.x_proof || null,
    x_enumeration_matches_seed_count: r.x_enumeration_matches_seed_count ?? null,
    failure_class: r.failure_class,
  })),
  cost_summary: {
    discovery_elapsed_ms: costInstr?.discovery_elapsed_ms ?? null,
    discovery_phase: costInstr ? "measured_or_absent" : "not_applicable_regression_mode",
    enrich_elapsed_ms_total: costInstr ? Object.values(costInstr.per_seed_enrich_ms || {}).reduce((a, b) => a + b, 0) : null,
    baseline_walk_elapsed_ms_total: rows.reduce((a, r) => a + (r.baseline_walk_elapsed_ms || 0), 0),
    instrumented: costInstr?.active === true,
    http_requests_by_host: costInstr?.http_requests_by_host ?? null,
    http_status_classes: costInstr?.by_status_class ?? null,
    transport_elapsed_ms_total: costInstr?.transport_elapsed_ms_total ?? null,
    firecrawl: {
      key_present: costInstr?.firecrawl_key_present ?? null,
      configured_effective: costInstr?.firecrawl_configured ?? null,
      requests: costInstr?.active === true
        ? Object.entries(costInstr.http_requests_by_host || {}).filter(([h]) => /firecrawl/i.test(h)).reduce((a, [, n]) => a + n, 0)
        : null,
      zero_meaning: costInstr == null ? "unmeasured_regression_mode"
        : costInstr.firecrawl_key_present !== true ? "unconfigured_truth"
        : costInstr.firecrawl_configured === false ? "policy_stripped_truth"
        : "configured",
    },
    jev: {
      configured: costInstr?.jev_configured ?? null,
      requests: jevBudgetLedger ? jevBudgetLedger.calls : 0,
      input_tokens: jevBudgetLedger ? jevBudgetLedger.input_tokens : 0,
      output_tokens: jevBudgetLedger ? jevBudgetLedger.output_tokens : 0,
      estimated_cost_usd: jevBudgetLedger ? jevBudgetLedger.estimated_cost_usd : 0,
      zero_meaning: costInstr?.jev_configured === false ? "unconfigured_truth" : costInstr?.jev_configured === true ? "configured" : "unmeasured_regression_mode",
      source: jevBudgetLedger ? "persisted_budget_ledger" : "no_ledger_no_calls",
      cost_basis: process.env.MATRIX_WARM_STORE === "1"
        ? "warm_store_cumulative_not_batch_scoped"
        : "fresh_run_total",
    },
    google_news: googleAgg,
  },
  summary: {
    distinct_persons: persons.length,
    persons_duplicate_live: persons.filter((p) => p.canonical_consolidation_status === "duplicate_live").length,
    persons_all_platform_baselines_exhaustive: persons.filter((p) => p.all_platform_baselines_exhaustive).length,
    persons_all_platforms_pipeline_exhausted: persons.filter((p) => p.all_platforms_pipeline_exhausted).length,
    persons_pipeline_closure_not_positive: persons.filter((p) => !p.all_platforms_pipeline_exhausted).length,
    persons_with_failed_platform: persons.filter((p) => p.failed_platforms.length > 0).length,
    persons_with_partial_platform: persons.filter((p) => p.partial_platforms.length > 0).length,
    positive_zero_precision_failures: rows.filter((r) => r.precision_positive_zero === false).length,
    mean_recall: rows.filter((r) => r.recall_vs_baseline !== null).length > 0
      ? rows.filter((r) => r.recall_vs_baseline !== null).reduce((a, r) => a + r.recall_vs_baseline, 0) / rows.filter((r) => r.recall_vs_baseline !== null).length
      : null,
    min_person_recall: persons.filter((p) => p.person_recall_min !== null).length > 0
      ? Math.min(...persons.filter((p) => p.person_recall_min !== null).map((p) => p.person_recall_min))
      : null,
  },
};
fs.writeFileSync(outPath, JSON.stringify(artifact, null, 2));
console.log(JSON.stringify(artifact.summary));
console.log(`artifact: ${outPath}`);
