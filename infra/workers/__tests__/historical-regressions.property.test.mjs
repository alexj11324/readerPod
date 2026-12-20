import { parseHTML } from "linkedom/worker";
import { releaseArrivalHeaders } from "../release-readiness.ts";
import { readDailyCatalog } from "../reading-catalog.ts";
import { DISCOVER_CATALOG_R2_KEY } from "../discover-metadata.ts";
import { countEditorialBibliographyWorks, isArticleStrictlyForXAuthor } from "../authors.ts";
import assert from "node:assert/strict";
import { test } from "node:test";
import { sanitizeArticleUrlForPersistence } from "../author-url.ts";
import { canonicalizeSttCacheUrl } from "../stt-proxy.ts";
import { isCantoneseVoice } from "../voices.ts";
import { normalizePublisherDomain, hexToRgb, normalizeHexColor } from "../publisher-brand.ts";
import { discoverOwnerPaywallUrl } from "../discover-owner-paywall.ts";
import { extractArticleFromHtml, extractOriginMetadataFromHtml, detectInterstitialOrRedirectShell, parseXStatusUrl } from "../extract.ts";
import { extractFigureCaptionsFromDom, parseMarkdownToCanonicalDocument, verifyMarkdownMarkerIntegrity } from "../markdown-content.ts";
import { EdgeBudgetAdmissionGuard, assertExplicitUserTriggerForAI, buildPrivacyScopedEdgeCacheKey } from "../cost-budget-guard.ts";
import { catalogItemIdentityFingerprint, catalogItemsFingerprint, catalogRunFingerprint } from "../discover-catalog-sync.ts";

function property(name, seed, check) {
  test(name, async () => {
    let state = seed;
    const int = (n) => {
      state = (Math.imul(state, 1664525) + 1013904223) >>> 0;
      return Math.floor(state / 2 ** 32 * n);
    };
    for (let trial = 0; trial < 80; trial++) {
      try {
        await check(int, int(1e9));
      } catch (error) {
        throw new Error(`seed=${seed} trial=${trial}`, { cause: error });
      }
    }
  });
}

property("Catalog retries distinguish identity, metadata and audit revisions (#209–219)", 214, async (int, id) => {
  const rows = Array.from({ length: 2 + int(9) }, (_, i) => ({
    canonical_url: `https://publisher.example/${id}/${i}`, title: "Initial", external_bookmarks: int(999),
  }));
  const identity = await catalogItemIdentityFingerprint(rows);
  const snapshot = await catalogItemsFingerprint(rows);
  rows.reverse();
  assert.equal(await catalogItemsFingerprint(rows), snapshot);
  rows[int(rows.length)].title = "Corrected";
  assert.equal(await catalogItemIdentityFingerprint(rows), identity);
  assert.notEqual(await catalogItemsFingerprint(rows), snapshot);
  rows.pop();
  assert.notEqual(await catalogItemIdentityFingerprint(rows), identity);

  const audit = { jev_input_tokens: id, zero_background_ai: { tts_calls: 0, stt_calls: 0 } };
  const digest = await catalogRunFingerprint(audit);
  assert.equal(await catalogRunFingerprint({
    zero_background_ai: { stt_calls: 0, tts_calls: 0 }, jev_input_tokens: id,
  }), digest);
  audit.jev_input_tokens++;
  assert.notEqual(await catalogRunFingerprint(audit), digest);
});

property("Tracking variations cannot duplicate works or merge distinct episodes (#117, #423)", 423, (int, id) => {
  const base = `https://publisher.example/${id}`;
  const page = int(1000);
  const noisy = `${base}?utm_campaign=${id}&pg=${page}&fbclid=${id}#part`;
  const clean = `${base}?pg=${page}`;
  for (const canonical of [sanitizeArticleUrlForPersistence, canonicalizeSttCacheUrl]) {
    assert.equal(canonical(noisy), clean);
    assert.equal(canonical(clean), clean);
    assert.notEqual(canonical(`${base}?pg=${page + 1}`), clean);
  }
  assert.equal(sanitizeArticleUrlForPersistence(`${clean}&token=${id}&signature=x`), clean);
  const status = String(id) + "1234567890";
  for (const host of ["twitter.com", "x.com"]) {
    assert.equal(parseXStatusUrl(`https://${host}/writer/status/${status}?s=20`)?.statusId, status);
  }
});

property("Public policy uses host boundaries and keeps WeChat distinct from QQ (#46, #440)", 440, (_, id) => {
  const domain = `news${id}.example`;
  for (const [prefix, suffix, held] of [["", "", true], ["a.b.", ".", true], ["other", "", false], ["", ".other", false]]) {
    const url = `https://${prefix}${domain.toUpperCase()}${suffix}:443/path?q=${domain}`;
    assert.equal(discoverOwnerPaywallUrl(url, new Set([domain])), held);
  }
  assert.equal(normalizePublisherDomain(null, `https://mp.weixin.qq.com/s/${id}`), "wechat.com");
  assert.notEqual(normalizePublisherDomain(`other${id}.qq.com`), "wechat.com");
});

property("Publisher swatches retain each channel through shorthand expansion (#39)", 39, (int) => {
  const channels = Array.from({ length: 3 }, () => int(16));
  const color = channels.map(x => x.toString(16)).join("");
  const normalized = normalizeHexColor(` #${color} `);
  assert.deepEqual(hexToRgb(normalized), channels.map(x => x * 17));
  assert.equal(normalizeHexColor(normalized), normalized);
});

property("Challenge pages and Apple News redirects never become article prose (#83, #207)", 207, (int, id) => {
  const blocks = [{ block_type: "paragraph", plain_text: ("Story " + id + " ").repeat(1 + int(30)) }];
  const title = ["Just a moment", "403 Forbidden", "Verify you are human"][int(3)];
  assert.equal(detectInterstitialOrRedirectShell(blocks, `<title>${title}…</title>`).reason, "bot_challenge_shell");
  assert.equal(detectInterstitialOrRedirectShell(blocks, "", `https://apple.news/${id}`).reason, "apple_news_interstitial");
  assert.equal(detectInterstitialOrRedirectShell(blocks, "", `https://notapple.news/${id}`).isInterstitial, false);
});

property("Markdown preserves UTF-16 link locations and rejects changed translation targets (#275, #429)", 429, (int, id) => {
  const url = `https://publisher.example/${id}`;
  const prefix = "📖漢e\u0301".repeat(1 + int(20));
  const source = `${prefix} [read](${url})`;
  const markdown = `## ${prefix}\n\n${source}`;
  const doc = parseMarkdownToCanonicalDocument(markdown);
  assert.equal(doc.blocks.length, 2);
  const block = doc.blocks[1];
  assert.equal(markdown.slice(block.md_start, block.md_end), source);
  const link = block.rich_spans.find(span => span.kind === "link");
  assert.equal(link.href, url);
  assert.equal(verifyMarkdownMarkerIntegrity(source, `[阅读](${url})`).ok, true);
  assert.equal(verifyMarkdownMarkerIntegrity(source, `[阅读](${url}/other)`).ok, false);
});

property("Private translations separate owners and versions, public cache is shared (#377)", 377, async (int, id) => {
  const args = { namespace: "translation", contentId: String(id), contentVersion: int(999),
    language: "zh-Hans", modelOrVoice: "model", visibilityZone: "private" };
  const key = (ownerUserId, extra) => buildPrivacyScopedEdgeCacheKey({ ...args, ownerUserId, ...extra });
  const owner = "reader-" + id;
  const other = owner + "-2";
  await assert.rejects(key("  "), /ownerUserId/);
  assert.notEqual(await key(owner), await key(other));
  assert.notEqual(await key(owner), await key(owner, { contentVersion: args.contentVersion + 1 }));
  const shared = { visibilityZone: "public" };
  assert.equal(await key(owner, shared), await key(other, shared));
});

property("AI admission requires explicit intent and voices exclude Cantonese (#87, #137, #173, #362)", 173, (int, id) => {
  const capability = ["tts", "stt", "translate", "summary"][int(4)];
  assert.doesNotThrow(() => assertExplicitUserTriggerForAI("user_tap_" + capability, capability));
  assert.doesNotThrow(() => assertExplicitUserTriggerForAI("user_request_entity_resolve", "entity"));
  for (const trigger of ["feed_refresh", "app_launch", "user_tap_" + id]) {
    assert.throws(() => assertExplicitUserTriggerForAI(trigger, capability),
      error => error.reason === "implicit_ai_trigger_forbidden");
  }
  assert.equal(isCantoneseVoice({ voiceId: `yue-HK-${id}` }), true);
  assert.equal(isCantoneseVoice({ voiceId: `en-US-${id}` }), false);
});

property("R2 accepts exactly complete UTF-8 catalog ranges (#261, #262)", 262, async (int, id) => {
  const completed = new Date().toISOString();
  const day = completed.slice(0, 10);
  const snapshot = { daily_run_date: day, run_completed_at: completed,
    items: [{ title: "漢📖".repeat(1 + int(80)) + id }] };
  const bytes = new TextEncoder().encode(JSON.stringify(snapshot));
  const size = bytes.length;
  const read = (range, body = bytes) => readDailyCatalog({ CONTENT_BUCKET: {
    get: async key => {
      assert.equal(key, DISCOVER_CATALOG_R2_KEY);
      return { key, range, size, arrayBuffer: async () => body.buffer, json: async () => snapshot };
    },
  } }, day);
  const full = { offset: 0, length: size, suffix: undefined };
  assert.deepEqual(await read(full), snapshot);
  const missing = 1 + int(size - 1);
  for (const change of [{ offset: missing }, { length: size - missing }, { suffix: missing }]) {
    await assert.rejects(read({ ...full, ...change }), /invalid_catalog_object/);
  }
  await assert.rejects(read(full, bytes.slice(0, -missing)), /invalid_catalog_object/);
});

property("X attribution requires both verified evidence and matching handle (#129, #135, #420)", 420, (_, id) => {
  const handle = "w" + id;
  for (const verified of [false, true]) {
    for (const author of [handle, handle + "x"]) {
      const url = `https://x.com/${author}/status/1234567890123456789`;
      const accepted = isArticleStrictlyForXAuthor(url, "Writing about cities", "Same Name",
        handle.toUpperCase(), "Same Name", null, verified);
      assert.equal(accepted, verified && author === handle);
    }
  }
});

property("Books and podcasts cannot exhaust editorial discovery limits (#140, #178)", 140, (int, id) => {
  const rows = Array.from({ length: 5 + int(20) }, (_, i) => ({
    url: `https://writer.example/essays/on-urban-planning-${id}-${i}`,
    title: `How we design cities for future generations, part ${i}`,
    kind_authoritative: true, content_kind: ["book", "podcast", "article"][int(3)],
  }));
  const target = 1 + int(6);
  const count = rows.filter(row => row.content_kind === "article").length;
  assert.equal(countEditorialBibliographyWorks(rows), count);
  assert.equal(countEditorialBibliographyWorks(rows.reverse(), target), Math.min(count, target));
});

property("Repeated settlements never charge twice or bill cache hits (#149, #443)", 443, (int, id) => {
  const guard = new EdgeBudgetAdmissionGuard();
  const nowMs = Date.parse("2026-12-15T00:00:00Z");
  let charged = 0;
  for (let i = 0; i < 6; i++) {
    const cacheHit = int(2) === 0;
    const reservation = guard.reserve({
      skuId: "google_vertex_ai:gemini-3.8-flash", action: "translate:blocks",
      userId: "reader-" + id, estimatedUnits: 100 * (1 + int(100)),
      trigger: "user_tap_translate", allowPaidFallback: true, cacheHit, nowMs,
    });
    const audit = guard.reconcile(reservation.reservationId, { succeeded: true, nowMs });
    const cost = cacheHit ? 0 : reservation.reservedGrossMicroUsd;
    assert.equal(audit.grossMicroUsd, cost);
    charged += cost;
    const retries = 1 + int(5);
    for (let retry = 0; retry < retries; retry++) {
      const duplicate = guard.reconcile(reservation.reservationId, {
        succeeded: false, cancelled: true, actualUnits: int(1000), nowMs,
      });
      assert.equal(duplicate.auditId, audit.auditId);
      assert.equal(guard.getSpendSummary().grossSettledMicroUsd, charged);
    }
  }
});

property("Image alt text belongs to each image, the caption appears once per figure (#460)", 460, (int, id) => {
  const images = Array.from({ length: 1 + int(8) }, (_, i) => `https://images.example/${id}/${i}.jpg`);
  const markup = images.map((src, i) => `<img src="${src}" alt="Image ${i}">`).join("");
  const { document } = parseHTML(`<html><body><figure>${markup}<figcaption>Group ${id}</figcaption></figure></body></html>`);
  const captions = extractFigureCaptionsFromDom(document);
  images.forEach((src, i) => {
    assert.equal(captions.get(src)?.alt, "Image " + i);
    assert.equal(captions.get(src)?.caption, i === images.length - 1 ? "Group " + id : "");
  });
});

property("Datawrapper embeds become ordered links only on the publisher's exact embed host (#568)", 568, async (int, id) => {
  const path = `/Chart${id}/${1 + int(50)}/`;
  const link = "https://datawrapper.dwcdn.net" + path;
  const text = "The regional survey compared weather records from stations along the entire coastline. ".repeat(4);
  const html = `<!doctype html><html><head><title>Regional survey</title></head><body><main><article>
    <h1>Regional survey</h1><p>Before chart. ${text}</p>
    <iframe title="Survey [${id}]" aria-label="Table" src="${link}"></iframe>
    <iframe title="Wrong site" aria-label="Table" src="https://datawrapper.dwcdn.net.other.example${path}"></iframe>
    <p>After chart. ${text}</p><p>${text}</p></article></main></body></html>`;
  const { markdown_body: body } = await extractArticleFromHtml(html, "https://publisher.example/report");
  assert.ok(body.includes("Before chart") && body.indexOf("Before chart") < body.indexOf(link));
  assert.ok(body.indexOf(link) < body.indexOf("After chart"));
  assert.doesNotMatch(body, /iframe|other\.example/i);
});

property("Release arrival reports only the current version on the designated health request (#360)", 360, (_, id) => {
  const version = "01234567-89ab-cdef-0123-" + String(id).padStart(12, "0");
  const env = { RELEASE_VERIFY_HOST: "ops.example", RELEASE_PAIR_MODE: "artifact-v1", RELEASE_VERSION: { id: version } };
  const base = "https://ops.example/health";
  const headers = { "X-ReaderPod-Observe-Version": "1" };
  const marker = releaseArrivalHeaders(new Request(base, { headers }), env);
  assert.equal(marker["X-ReaderPod-Worker-Version"], version);
  assert.equal(marker["Cache-Control"], "private, no-store");
  for (const request of [new Request(base), new Request(base + "?id=" + id, { headers }),
    new Request(base, { method: "POST", headers }), new Request("https://other.example/health", { headers })]) {
    assert.equal(releaseArrivalHeaders(request, env), undefined);
  }
});

property("Publisher evidence survives arbitrary tag order and missing publication dates (#82, #641)", 82, (int, id) => {
  const page = "https://journal.example/essay/" + id;
  const title = "A field guide to migrating birds " + id;
  const image = "https://cdn.example/photos/" + id + ".jpg";
  const published = int(2) ? "2021-07-04T10:30:00Z" : null;
  const meta = [
    '<meta property="og:title" content="' + title + '">',
    '<meta property="og:image" content="' + image + '">',
    '<meta name="author" content="Ada Writer">',
    '<meta property="og:site_name" content="The Journal">',
    '<link rel="canonical" href="' + page + '">',
  ];
  if (published) meta.push('<meta property="article:published_time" content="' + published + '">');
  const split = int(meta.length);
  const markup = meta.slice(split).concat(meta.slice(0, split)).join("\n");
  const document = '<html lang="en"><head>' + markup + '</head><body><article><h1>' + title +
    '</h1><p>' + "We studied the habits of birds on the northern coast of Scotland. ".repeat(15) +
    '</p></article></body></html>';
  const result = extractOriginMetadataFromHtml(document, page);
  assert.equal(result.canonical_url, page);
  assert.equal(result.title, title);
  assert.ok(result.authors.includes("Ada Writer"));
  assert.equal(result.cover?.url, image);
  assert.equal(result.published_at && Date.parse(result.published_at), published && Date.parse(published));
  assert.equal(result.extraction_scope, "metadata_only");
});

property("Decorative initials stay attached while navigation and related links stay out of the article (#559)", 559, async (int, id) => {
  const initial = String.fromCharCode(65 + int(26));
  const lead = initial + "istory begins in a small town by the sea.";
  const prose = "Residents recorded the changes they saw along the coast in their diaries every year. ".repeat(4);
  const markup = '<html><head><title>Field work ' + id + '</title></head><body><nav>Navigation-' + id +
    '</nav><main><article><h1>Field work ' + id + '</h1><p><span class="dropcap">' + initial +
    "</span>" + lead.slice(1) + " " + prose + "</p><p>" + prose + '</p></article></main><footer>Related-' +
    id + '</footer></body></html>';
  const result = await extractArticleFromHtml(markup, "https://journal.example/story/" + id);
  assert.ok(result.markdown_body.includes(lead));
  assert.ok(!result.markdown_body.includes("Navigation-" + id));
  assert.ok(!result.markdown_body.includes("Related-" + id));
});
