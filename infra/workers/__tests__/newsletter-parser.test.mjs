import assert from "node:assert/strict";
import { describe, it } from "node:test";

import { handleInboundForwardedEmail } from "../integrations.ts";
import { parseMarkdownToCanonicalDocument } from "../markdown-content.ts";
import {
  NEWSLETTER_CONTENT_FORMAT,
  NEWSLETTER_PARSER_VERSION,
  classifyNewsletterRepairEligibility,
  countVisibleNewsletterWords,
  extractGmailStructuredBodies,
  normalizeNewsletterDocument,
  parseRawEmailWithPostalMime,
  sanitizeNewsletterHtml,
} from "../newsletter-parser.ts";

function toBase64Url(input) {
  return Buffer.from(input, "utf8")
    .toString("base64")
    .replace(/\+/g, "-")
    .replace(/\//g, "_")
    .replace(/=+$/, "");
}

// Sanitized realistic multi-section digest fixture with layout wrapper tables,
// a real metrics data table, short clickable anchor links with long query hrefs,
// tracking pixels, hidden preheader, and footer chrome.
const REAL_DIGEST_HTML = `<!DOCTYPE html>
<html>
<head><style>.preheader{display:none!important;}</style></head>
<body>
  <div class="preheader" style="display:none;font-size:0;max-height:0;overflow:hidden;">Hidden inbox preheader noise that must not leak into reading time</div>
  <img src="https://track.example.com/open?id=abc123" width="1" height="1" alt="" />
  <table role="presentation" width="100%">
    <tr>
      <td>
        <p><a href="https://digest.example.com/view">View this email in your browser</a></p>
        <h2>Morning Markets &amp; AI Digest</h2>
        <p>Cloud infrastructure spending accelerated in Q4. Read the <a href="https://research.example.com/reports/q4-cloud?digest_id=q4_cloud_report_2026_ref&amp;ref=digest">Q4 Cloud Report</a> for the full breakdown, and see <a href="https://benchmarks.example.com/v8-isolates?utm_source=newsletter&amp;sig=9988">Isolate Latency Notes</a>.</p>
        <table>
          <thead>
            <tr><th>Metric</th><th>Q3</th><th>Q4</th></tr>
          </thead>
          <tbody>
            <tr><td>Global Revenue</td><td>$1.1B</td><td>$1.4B</td></tr>
            <tr><td>Active Readers</td><td>420K</td><td>585K</td></tr>
          </tbody>
        </table>
        <ul>
          <li><strong>Edge Workers</strong>: Sub-10ms p95 cold start across regions.</li>
          <li><em>Storage</em>: Immutable Markdown artifacts with deterministic locators.</li>
        </ul>
        <figure>
          <img src="https://cdn.example.com/charts/q4-growth.png" width="640" height="360" alt="Q4 Growth Chart" />
          <figcaption>Quarterly infrastructure growth trend.</figcaption>
        </figure>
        <p>You are receiving this email because you subscribed to Morning Digest. Click here to unsubscribe.</p>
      </td>
    </tr>
  </table>
</body>
</html>`;

const REAL_DIGEST_PLAIN = `Morning Markets & AI Digest

Cloud infrastructure spending accelerated in Q4. Read the Q4 Cloud Report (https://research.example.com/reports/q4-cloud?digest_id=q4_cloud_report_2026_ref&ref=digest) for the full breakdown.

Unsubscribe at any time.`;

describe("Canonical Newsletter MIME & Semantic Parser (Content G — Issue #38, PostalMime + Defuddle)", () => {
  it("produces identical semantic Markdown, data tables, short clickable links, and reading time across BOTH Gmail and Email Routing paths with zero outbound fetch", async () => {
    const originalFetch = globalThis.fetch;
    let fetchCalls = 0;
    globalThis.fetch = async () => {
      fetchCalls += 1;
      throw new Error("Newsletter parsing MUST NOT call Firecrawl, LLM, or external network");
    };

    try {
      // Path 1: Gmail format=full structured MIME tree
      const gmailPayload = {
        mimeType: "multipart/alternative",
        parts: [
          {
            mimeType: "text/plain",
            headers: [{ name: "Content-Type", value: "text/plain; charset=utf-8" }],
            body: { data: toBase64Url(REAL_DIGEST_PLAIN) },
          },
          {
            mimeType: "text/html",
            headers: [{ name: "Content-Type", value: "text/html; charset=utf-8" }],
            body: { data: toBase64Url(REAL_DIGEST_HTML) },
          },
        ],
      };
      const gmailBodies = extractGmailStructuredBodies(gmailPayload);
      const gmailDoc = await normalizeNewsletterDocument({
        id: "msg_digest_1",
        threadId: "thr_1",
        title: "Morning Markets & AI Digest",
        senderName: "Morning Digest",
        senderEmail: "editor@digest.example.com",
        listId: "<digest.example.com>",
        receivedAt: "2026-12-09T08:00:00.000Z",
        html: gmailBodies.html,
        plain: gmailBodies.plain,
        source: "gmail",
      });

      // Path 2: Cloudflare Email Routing raw RFC 822 MIME -> PostalMime
      const boundary = "----=_Part_Digest_001";
      const rawMime = [
        "From: Morning Digest <editor@digest.example.com>",
        "To: user_tok@mail.getreaderpod.app",
        "Subject: Morning Markets & AI Digest",
        "Date: Wed, 09 Dec 2026 08:00:00 +0000",
        "List-Id: <digest.example.com>",
        "MIME-Version: 1.0",
        `Content-Type: multipart/alternative; boundary="${boundary}"`,
        "",
        `--${boundary}`,
        'Content-Type: text/plain; charset="utf-8"',
        "Content-Transfer-Encoding: base64",
        "",
        Buffer.from(REAL_DIGEST_PLAIN, "utf8").toString("base64"),
        `--${boundary}`,
        'Content-Type: text/html; charset="utf-8"',
        "Content-Transfer-Encoding: base64",
        "",
        Buffer.from(REAL_DIGEST_HTML, "utf8").toString("base64"),
        `--${boundary}--`,
      ].join("\r\n");

      const parsedMime = await parseRawEmailWithPostalMime(new TextEncoder().encode(rawMime));
      const fwdDoc = await normalizeNewsletterDocument({
        id: "fwd_digest_1",
        threadId: parsedMime.messageId,
        title: parsedMime.subject,
        senderName: parsedMime.fromName,
        senderEmail: parsedMime.fromAddress,
        listId: parsedMime.listId,
        receivedAt: "2026-12-09T08:00:00.000Z",
        html: parsedMime.html,
        plain: parsedMime.plain,
        source: "forwarding",
        malformedMime: parsedMime.malformedMime,
        mimeFallbackReason: parsedMime.fallbackReason,
      });

      // Exact semantic parity between Gmail and Cloudflare Email Routing!
      assert.equal(gmailDoc.markdown_body, fwdDoc.markdown_body);
      assert.equal(gmailDoc.content_sha256, fwdDoc.content_sha256);
      assert.equal(gmailDoc.word_count, fwdDoc.word_count);
      assert.equal(gmailDoc.estimated_read_minutes, fwdDoc.estimated_read_minutes);
      assert.equal(gmailDoc.blocks.length, fwdDoc.blocks.length);

      // Verify canonical metadata & Zone B/C privacy isolation
      assert.equal(gmailDoc.parser_version, NEWSLETTER_PARSER_VERSION);
      assert.equal(gmailDoc.content_format, NEWSLETTER_CONTENT_FORMAT);
      assert.equal(gmailDoc.quality_status, "ready");
      assert.equal(gmailDoc.visibility_zone, "private");
      assert.equal(gmailDoc.has_data_tables, true);
      assert.ok(gmailDoc.link_count >= 2);

      // Verify GFM table preserved in Markdown AND structured table block
      assert.ok(gmailDoc.markdown_body.includes("| Metric | Q3 | Q4 |"));
      assert.ok(gmailDoc.markdown_body.includes("| Global Revenue | $1.1B | $1.4B |"));
      const tableBlock = gmailDoc.blocks.find((b) => b.block_type === "table");
      assert.ok(tableBlock, "Expected structured table block");
      assert.ok(tableBlock.plain_text.includes("Global Revenue | $1.1B | $1.4B"));

      // Verify clickable short anchor links with full destination href (including query params)
      // AND zero raw URL leakage into visible plain_text!
      const introBlock = gmailDoc.blocks.find((b) => b.plain_text.includes("Q4 Cloud Report"));
      assert.ok(introBlock, "Expected intro paragraph block");
      assert.equal(introBlock.plain_text.includes("https://"), false, "Raw URL must NOT appear in visible body text");
      assert.equal(introBlock.plain_text.includes("q4_cloud_report_2026_ref"), false, "Query param must NOT leak into visible body text");
      const reportLink = (introBlock.rich_spans || []).find(
        (s) => s.kind === "link" && introBlock.plain_text.slice(s.start, s.end) === "Q4 Cloud Report"
      );
      assert.ok(reportLink, "Expected clickable rich_span for Q4 Cloud Report");
      assert.equal(
        reportLink.href,
        "https://research.example.com/reports/q4-cloud?digest_id=q4_cloud_report_2026_ref&ref=digest"
      );

      // Verify hidden preheader, tracking pixel, and unsubscribe chrome were stripped
      assert.equal(gmailDoc.plain_text.includes("Hidden inbox preheader"), false);
      assert.equal(gmailDoc.plain_text.includes("unsubscribe"), false);
      assert.equal(gmailDoc.html_content.includes("track.example.com/open"), false);
      assert.equal(gmailDoc.hero_image_url, "https://cdn.example.com/charts/q4-growth.png");
      assert.equal(gmailDoc.estimated_read_minutes, 1);

      // Issue #33/#38 round-trip parity lock: reparsing `markdown_body` via canonical markdown-it
      // MUST match `blocks[]` 100% on count, block_type, media_ref, and deterministic locator_id!
      assert.equal(gmailDoc.markdown_body.includes("SENTINEL"), false, "Internal H1 sentinel must never leak");
      assert.equal(gmailDoc.snippet.includes("SENTINEL"), false, "Internal H1 sentinel must never leak into snippet");
      assert.equal(gmailDoc.blocks.length, 6, "Expected exact 6 blocks (no leaked sentinel block)");
      assert.equal(gmailDoc.blocks[0].block_type, "heading");
      assert.equal(gmailDoc.blocks[0].plain_text, "Morning Markets & AI Digest");
      const reparsed = parseMarkdownToCanonicalDocument(gmailDoc.markdown_body);
      assert.equal(reparsed.blocks.length, gmailDoc.blocks.length);
      assert.deepEqual(
        reparsed.blocks.map((b) => ({
          block_type: b.block_type,
          locator_id: b.locator_id,
          media_ref: b.media_ref,
        })),
        gmailDoc.blocks.map((b) => ({
          block_type: b.block_type,
          locator_id: b.locator_id,
          media_ref: b.media_ref,
        }))
      );
      assert.equal(fetchCalls, 0);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("handles nested multipart/mixed + multipart/related, non-UTF-8 RFC 2047 headers, CID images, and never lets HTML attachments hijack the body", async () => {
    // 1. Gmail: HTML attachment must be skipped in favor of real inline HTML body
    const gmailWithAttachment = {
      mimeType: "multipart/mixed",
      parts: [
        {
          mimeType: "text/html",
          filename: "invoice-attachment.html",
          headers: [{ name: "Content-Disposition", value: 'attachment; filename="invoice-attachment.html"' }],
          body: { data: toBase64Url("<html><body><p>WRONG ATTACHMENT HTML</p></body></html>") },
        },
        {
          mimeType: "multipart/alternative",
          parts: [
            {
              mimeType: "text/html",
              headers: [{ name: "Content-Type", value: "text/html; charset=utf-8" }],
              body: { data: toBase64Url("<article><h1>Real Essay Title</h1><p>Actual newsletter prose.</p></article>") },
            },
          ],
        },
      ],
    };
    const extracted = extractGmailStructuredBodies(gmailWithAttachment);
    assert.equal(extracted.skippedHtmlAttachments, 1);
    assert.ok(extracted.html.includes("Actual newsletter prose"));
    assert.equal(extracted.html.includes("WRONG ATTACHMENT HTML"), false);

    // 2. Raw MIME via PostalMime: nested multipart/mixed -> multipart/related -> multipart/alternative + ISO-8859-1 + CID + attachment
    const mixed = "----=_Mixed_01";
    const related = "----=_Related_01";
    const alt = "----=_Alt_01";
    const rawNested = [
      "From: =?UTF-8?B?5rex5bqm5ZGo5YiK?= <weekly@dispatch.example.org>",
      "To: reader@mail.getreaderpod.app",
      "Subject: =?ISO-8859-1?Q?Caf=E9_Dispatch_#12?=",
      "MIME-Version: 1.0",
      `Content-Type: multipart/mixed; boundary="${mixed}"`,
      "",
      `--${mixed}`,
      `Content-Type: multipart/related; boundary="${related}"`,
      "",
      `--${related}`,
      `Content-Type: multipart/alternative; boundary="${alt}"`,
      "",
      `--${alt}`,
      "Content-Type: text/plain; charset=iso-8859-1",
      "Content-Transfer-Encoding: quoted-printable",
      "",
      "Caf=E9 edition plain text.",
      `--${alt}`,
      "Content-Type: text/html; charset=iso-8859-1",
      "Content-Transfer-Encoding: quoted-printable",
      "",
      "<h2>Caf=E9 Dispatch</h2><p>Freshly roasted systems essays.</p><img src=\"cid:hero123\" alt=\"Inline\"/>",
      `--${alt}--`,
      `--${related}`,
      "Content-Type: image/png",
      "Content-Transfer-Encoding: base64",
      "Content-ID: <hero123>",
      "Content-Disposition: inline; filename=\"hero.png\"",
      "",
      "iVBORw0KGgo=",
      `--${related}--`,
      `--${mixed}`,
      "Content-Type: text/html; charset=utf-8",
      'Content-Disposition: attachment; filename="extra.html"',
      "",
      "<p>ATTACHMENT ONLY</p>",
      `--${mixed}--`,
    ].join("\r\n");

    const parsed = await parseRawEmailWithPostalMime(new TextEncoder().encode(rawNested));
    assert.equal(parsed.malformedMime, false);
    assert.equal(parsed.fromName, "深度周刊");
    assert.equal(parsed.subject, "Café Dispatch #12");
    assert.ok(parsed.html.includes("Café Dispatch"));
    assert.equal(parsed.html.includes("ATTACHMENT ONLY"), false);
    assert.equal(parsed.inlineCidMap.has("hero123"), true);
    assert.equal(parsed.attachmentCount, 1);
  });

  it("handles plain-text-only emails with explicit degraded_plain_only status without raw URL word-count inflation", async () => {
    const plainOnly = [
      "Welcome to the weekly links edition.",
      "",
      "Read the Architecture Deep Dive (https://click.mail.example.com/ls/click?upn=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa&sig=xyz123) for details.",
      "",
      "- Check out Cloudflare Workers (https://developers.cloudflare.com/workers/)",
    ].join("\n");

    const doc = await normalizeNewsletterDocument({
      id: "plain_1",
      threadId: null,
      title: "Plain Text Issue",
      senderName: "Plain Author",
      senderEmail: "author@plain.example.com",
      listId: null,
      receivedAt: "2026-12-09T09:00:00.000Z",
      html: "",
      plain: plainOnly,
      source: "forwarding",
    });

    assert.equal(doc.quality_status, "degraded_plain_only");
    assert.equal(doc.fallback_reason, "plain_only_email");
    assert.equal(doc.plain_text.includes("upn=aaaa"), false, "Long tracking URL must not pollute visible plain_text");
    assert.ok(doc.word_count <= 25, `Expected realistic visible word count, got ${doc.word_count}`);
    const linkBlock = doc.blocks.find((b) => (b.rich_spans || []).some((s) => s.kind === "link"));
    assert.ok(linkBlock, "Expected clickable link rich_span extracted from plain-text fallback");
    assert.ok(linkBlock.rich_spans[0].href.includes("sig=xyz123"));
  });

  it("preserves subscription confirmation links and query signatures while stripping XSS and SSRF vectors", async () => {
    const confirmationWithXss = `
      <div>
        <script>alert("xss")</script>
        <iframe src="https://evil.example/frame"></iframe>
        <p onclick="steal()">Please confirm your subscription to Stratechery Weekly.</p>
        <p><a href="https://confirm.example.com/verify?token=tok_9981&amp;sig=hmac_abc123">Confirm your subscription</a></p>
        <p><a href="javascript:alert(1)">Malicious JS Link</a></p>
        <p><a href="http://127.0.0.1:9000/internal">Localhost SSRF Link</a></p>
      </div>
    `;

    const sanitized = sanitizeNewsletterHtml(confirmationWithXss);
    assert.equal(sanitized.safeHtml.includes("<script"), false);
    assert.equal(sanitized.safeHtml.includes("<iframe"), false);
    assert.equal(sanitized.safeHtml.includes("onclick"), false);
    assert.equal(sanitized.safeHtml.includes("javascript:"), false);
    assert.equal(sanitized.safeHtml.includes("127.0.0.1"), false);
    assert.ok(
      sanitized.safeHtml.includes("https://confirm.example.com/verify?token=tok_9981&amp;sig=hmac_abc123"),
      "Confirmation link with signed query params MUST be preserved"
    );

    const doc = await normalizeNewsletterDocument({
      id: "confirm_1",
      threadId: null,
      title: "Confirm your subscription",
      senderName: "Stratechery",
      senderEmail: "confirm@example.com",
      listId: null,
      receivedAt: "2026-12-09T09:00:00.000Z",
      html: confirmationWithXss,
      plain: "",
      source: "forwarding",
    });

    assert.equal(doc.quality_status, "ready");
    const confirmLink = doc.blocks
      .flatMap((b) => b.rich_spans || [])
      .find((s) => s.kind === "link" && s.href?.includes("sig=hmac_abc123"));
    assert.ok(confirmLink, "Confirmation link must remain clickable in normalized blocks");
  });

  it("marks empty and malformed MIME emails explicitly as degraded_empty / malformed_mime", async () => {
    const emptyMime = await parseRawEmailWithPostalMime(new Uint8Array(0));
    assert.equal(emptyMime.malformedMime, true);

    const malformedDoc = await normalizeNewsletterDocument({
      id: "bad_1",
      threadId: null,
      title: "(Untitled)",
      senderName: "",
      senderEmail: "",
      listId: null,
      receivedAt: "2026-12-09T09:00:00.000Z",
      html: "",
      plain: "",
      source: "forwarding",
      malformedMime: true,
      mimeFallbackReason: "empty_raw_email",
    });
    assert.equal(malformedDoc.quality_status, "malformed_mime");
    assert.equal(malformedDoc.fallback_reason, "empty_raw_email");
  });

  it("deterministically classifies historical newsletter repair eligibility for #34 without guessing by block count", () => {
    assert.equal(
      classifyNewsletterRepairEligibility({
        parser_version: NEWSLETTER_PARSER_VERSION,
        content_format: NEWSLETTER_CONTENT_FORMAT,
        quality_status: "ready",
      }).action,
      "none"
    );
    assert.equal(
      classifyNewsletterRepairEligibility({
        parser_version: "legacy_v0",
        has_r2_original_html: true,
      }).action,
      "reparse_from_r2_original_html"
    );
    assert.equal(
      classifyNewsletterRepairEligibility({
        parser_version: "legacy_v0",
        has_forwarding_raw_r2: true,
      }).action,
      "reparse_from_forwarding_raw"
    );
    assert.equal(
      classifyNewsletterRepairEligibility({
        parser_version: "legacy_v0",
        gmail_permission_revoked: true,
      }).action,
      "mark_unrecoverable_revoked"
    );
    assert.equal(
      classifyNewsletterRepairEligibility({
        parser_version: "legacy_v0",
        has_authorized_gmail_source: true,
      }).action,
      "rehydrate_from_gmail_authorized"
    );
    assert.equal(
      classifyNewsletterRepairEligibility({
        parser_version: "legacy_v0",
      }).action,
      "mark_unrecoverable_missing_source"
    );

    // Visible word counter ignores raw URLs
    assert.equal(
      countVisibleNewsletterWords([{ block_type: "paragraph", plain_text: "Hello world https://example.com/a/b/c?x=1&y=2" }]),
      2
    );
  });

  it("strips bare layout-table <td> unsubscribe noise, preserves leading <h1> with zero sentinel leak, and keeps boundary <hr> parity", async () => {
    const htmlWithTableNoiseAndHr = `
      <hr />
      <h1>Weekly Systems Note</h1>
      <p>Careful engineering eliminates silent drops.</p>
      <table><tr><td>Click here to unsubscribe from this newsletter</td></tr></table>
      <hr />
    `;
    const doc = await normalizeNewsletterDocument({
      id: "edge_parity_1",
      threadId: null,
      title: "Weekly Systems Note",
      senderName: "Systems",
      senderEmail: "sys@example.com",
      listId: null,
      receivedAt: "2026-12-10T09:00:00.000Z",
      html: htmlWithTableNoiseAndHr,
      plain: "",
      source: "gmail",
    });

    assert.equal(doc.markdown_body.includes("SENTINEL"), false);
    assert.equal(doc.snippet.includes("SENTINEL"), false);
    assert.equal(doc.markdown_body.toLowerCase().includes("unsubscribe"), false);
    assert.equal(doc.blocks.length, 2);
    assert.equal(doc.blocks[0].block_type, "heading");
    assert.equal(doc.blocks[0].level, 1);
    assert.equal(doc.blocks[0].plain_text, "Weekly Systems Note");
    assert.equal(doc.blocks[1].block_type, "paragraph");

    const reparsed = parseMarkdownToCanonicalDocument(doc.markdown_body);
    assert.deepEqual(
      reparsed.blocks.map((b) => b.locator_id),
      doc.blocks.map((b) => b.locator_id)
    );
  });
});

it("Gmail and forwarded MIME yield identical private prose across encodings and scripts", async t => {
  const external = t.mock.method(globalThis, "fetch", () => assert.fail("mail must be parsed offline"));
  for (const text of ["An editorial letter", "书评与访谈", "Café e\u0301 📖", "مجلة العلوم"]) {
    for (const repeats of [1, 3, 12]) {
      const html = "<html><body>" + ("<p>" + text + " " + text + ".</p>").repeat(repeats) +
        '<p><a href="https://journal.example/essays/12">Read the essay</a></p></body></html>';
      const gmail = extractGmailStructuredBodies({
        mimeType: "text/html", headers: [{ name: "Content-Type", value: "text/html; charset=utf-8" }],
        body: { data: toBase64Url(html) },
      });
      const envelope = { id: "mail-test", threadId: "thread", title: "Newsletter", senderName: "Editor",
        senderEmail: "editor@journal.example", receivedAt: "2026-12-01T00:00:00.000Z" };
      const baseline = await normalizeNewsletterDocument({ ...envelope, source: "gmail", html: gmail.html, plain: gmail.plain });
      assert.ok(baseline.markdown_body.includes(text.normalize("NFC")) || baseline.markdown_body.includes(text));
      for (const encoding of ["base64", "8bit"]) {
        const raw = ["From: Editor <editor@journal.example>", "Subject: Newsletter", "MIME-Version: 1.0",
          "Content-Type: text/html; charset=utf-8", "Content-Transfer-Encoding: " + encoding, "",
          encoding === "8bit" ? html : Buffer.from(html).toString("base64")].join("\r\n");
        const fields = await parseRawEmailWithPostalMime(new TextEncoder().encode(raw));
        const delivered = await normalizeNewsletterDocument({
          ...envelope, source: "forwarding", html: fields.html, plain: fields.plain,
        });
        assert.equal(delivered.visibility_zone, "private");
        assert.equal(delivered.markdown_body, baseline.markdown_body);
        assert.equal(delivered.content_sha256, baseline.content_sha256);
        assert.equal(delivered.word_count, baseline.word_count);
        assert.equal(delivered.estimated_read_minutes, baseline.estimated_read_minutes);
      }
    }
  }
  assert.equal(external.mock.callCount(), 0);
});

it("forwarding preserves the assigned alias and only reports accepted messages as stored", async () => {
  const raw = ["From: Editor <editor@journal.example>", "Message-ID: <issue-42@journal.example>",
    "Subject: Fwd: Fw: Monthly journal", "Content-Type: text/plain; charset=utf-8", "",
    "The editorial body for this edition."].join("\r\n");
  for (const local of ["rp-aa", "RP-Reader12", "rp-first_last", "rp-" + "z".repeat(61)]) {
    for (const to of [local + "@mail.getreaderpod.app", "Reader <" + local + "+latest@MAIL.GETREADERPOD.APP>"]) {
      for (const status of ["queued", "ignored_duplicate", "unavailable", "unconfigured"]) {
        const failures = [];
        const deliveries = [];
        const configured = status !== "unconfigured";
        const message = {
          to, from: "editor@journal.example",
          headers: new Headers({ "Authentication-Results": "mx.example; spf=pass; dkim=pass" }),
          get raw() {
            assert.ok(configured, "read a message with no configured destination");
            return new Response(raw).body;
          },
          setReject: reason => failures.push(reason),
        };
        const result = await handleInboundForwardedEmail(message,
          configured ? { EMAIL_WORKER_SECRET: "fixture" } : {}, undefined, {
            async fetchBackend(request) {
              deliveries.push(await request.json());
              return Response.json({ status, job_id: "issue-42" });
            },
          });
        assert.equal(result.stored, status === "queued");
        assert.equal(Boolean(result.duplicate), status === "ignored_duplicate");
        assert.equal(failures.length, Number(status === "unavailable" || !configured));
        assert.equal(deliveries.length, Number(configured));
        if (!configured) continue;
        const [payload] = deliveries;
        assert.equal(payload.recipient_local_part, local.toLowerCase());
        assert.equal(payload.subject, "Monthly journal");
        assert.equal(payload.sender_email, "editor@journal.example");
        assert.equal(payload.spf_pass, true);
        assert.equal(payload.dkim_pass, true);
        assert.match(payload.markdown_body, /editorial body/);
      }
    }
  }
});
