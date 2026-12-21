import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { createFileBackedR2Bucket } from "../../scripts/coldstart-validation.mjs";
import { enrichAuthorAndPersist } from "../authors.ts";
import { lookupAuthorRegistry } from "../author-registry.ts";
import {
  extractEmployerClaims,
  resolvePublisherCandidates,
  corroboratePublisherArchive,
} from "../author-crossplatform.ts";

function htmlResponse(body, status = 200) {
  return {
    ok: status >= 200 && status < 300,
    status,
    text: async () => body,
  };
}

describe("cross-platform employer claim extraction", () => {
  it("extracts Atlantic from Derek Thompson's real About text (positive)", () => {
    const bio = "I'm a writer, podcaster, and author. Abundance, the book I wrote with Ezra Klein, is a #1 New York Times bestseller. After 17 years as a staff writer at The Atlantic, I left to start my own thing here on Substack in the summer of 2025. (I'm still a contributing writer at the magazine.)";
    const claims = extractEmployerClaims(bio);
    const publications = claims.map((c) => c.publication);
    assert.ok(publications.includes("The Atlantic"), `expected The Atlantic, got ${JSON.stringify(publications)}`);
  });

  it("rejects mention-only contexts: NYT bestseller is not an employer (negative)", () => {
    const bio = "His book was a #1 New York Times bestseller and won the Financial Times book of the year award.";
    const claims = extractEmployerClaims(bio);
    assert.equal(claims.length, 0, `expected no employer claims, got ${JSON.stringify(claims)}`);
  });

  it("rejects generic filler words as publications", () => {
    const bio = "She is a contributing writer at the magazine and editor at the press.";
    const claims = extractEmployerClaims(bio);
    assert.equal(claims.length, 0, `filler words must not become claims: ${JSON.stringify(claims)}`);
  });

  it("extracts former employers for historical recall (Krugman-shaped)", () => {
    const bio = "I was a columnist at The New York Times from 2000 to 2024, writing about economics and politics.";
    const claims = extractEmployerClaims(bio);
    const candidates = resolvePublisherCandidates(claims);
    assert.ok(candidates.some((c) => c.domain === "nytimes.com"), `expected nytimes.com candidate, got ${JSON.stringify(candidates)}`);
    assert.ok(claims.some((c) => c.tense === "historical"), "former employment must be tagged historical");
  });

  it("extracts Rupar-shaped Vox employment", () => {
    const bio = "I spent three years as a senior correspondent at Vox covering politics before launching this newsletter.";
    const candidates = resolvePublisherCandidates(extractEmployerClaims(bio));
    assert.ok(candidates.some((c) => c.domain === "vox.com"), `expected vox.com, got ${JSON.stringify(candidates)}`);
  });
});

describe("publisher archive corroboration", () => {
  it("positive: archive page with exact-name role evidence corroborates", async () => {
    const fetchImpl = async (url) => {
      if (url.includes("theatlantic.com") && url.includes("derek-thompson")) {
        return htmlResponse(`<html><body><h1>Derek Thompson</h1><p>Derek Thompson is a staff writer at The Atlantic and the author of Hit Makers.</p><div>More from Derek Thompson</div></body></html>`);
      }
      return htmlResponse("not found", 404);
    };
    const url = await corroboratePublisherArchive(
      { publication: "The Atlantic", domain: "theatlantic.com", claim: { publication: "The Atlantic", claimText: "", tense: "unknown" } },
      "Derek Thompson",
      fetchImpl
    );
    assert.ok(url, "positive case must corroborate");
    assert.ok(url.includes("theatlantic.com"));
  });

  it("namesake slug collision: page naming someone else in the role slot fails closed", async () => {
    const fetchImpl = async (url) => {
      if (url.includes("/author/")) {
        // Namesake: the slug matches but the archive belongs to a different Derek Thompson
        // (a sports photographer), with zero writer-role evidence for the writer.
        return htmlResponse(`<html><body><h1>Derek Thompson</h1><p>Photo archive. Derek Thompson is a contributing photographer covering sports.</p></body></html>`);
      }
      return htmlResponse("not found", 404);
    };
    const url = await corroboratePublisherArchive(
      { publication: "The Atlantic", domain: "theatlantic.com", claim: { publication: "The Atlantic", claimText: "", tense: "unknown" } },
      "Derek Thompson",
      fetchImpl
    );
    // Photographer ≠ writer roles: the role evidence regex requires writer-family roles,
    // so this must fail closed rather than corroborate a namesake.
    assert.equal(url, null);
  });

  it("archive page mentioning the name only in passing fails closed", async () => {
    const fetchImpl = async () => htmlResponse(`<html><body><h1>Latest news</h1><p>In an interview, Derek Thompson said the economy is changing.</p></body></html>`);
    const url = await corroboratePublisherArchive(
      { publication: "The Atlantic", domain: "theatlantic.com", claim: { publication: "The Atlantic", claimText: "", tense: "unknown" } },
      "Derek Thompson",
      fetchImpl
    );
    assert.equal(url, null);
  });

  it("404 pages never corroborate", async () => {
    const fetchImpl = async () => htmlResponse("page not found", 404);
    const url = await corroboratePublisherArchive(
      { publication: "The Atlantic", domain: "theatlantic.com", claim: { publication: "The Atlantic", claimText: "", tense: "unknown" } },
      "Derek Thompson",
      fetchImpl
    );
    assert.equal(url, null);
  });
});

describe("publisher archive identity boundaries", () => {
  const candidate = { publication: "Journal", domain: "journal.example" };

  for (const [name, slug] of [["Jane Smith", "jane-smith"], ["Anne Noël", "anne-noel"], ["Jo Reed", "jo-reed"], ["金明", encodeURIComponent("金明")]]) {
    it("checks complete role names on all archive paths for " + name, async () => {
      for (const route of ["authors", "author", "by", "contributors"]) {
        const expected = "https://www.journal.example/" + route + "/" + slug;
        for (const credit of [name, name.normalize("NFD"), name + "son", name + "é", name + "1", "X" + name]) {
          const same = credit.normalize("NFC") === name;
          for (const text of ["Articles by " + credit, credit + " is a staff writer here."]) {
            const actual = await corroboratePublisherArchive(candidate, name, async url =>
              url === expected ? htmlResponse("<h1>" + text + "</h1>") : htmlResponse("", 404));
            assert.equal(actual, same ? expected : null, text + " at " + expected);
          }
        }
      }
    });
  }

  it("recognizes child feeds and feed extensions without borrowing a similar profile", async () => {
    const { feedUrlMatchesProfilePrefix } = await import("../author-rsshub.ts");
    for (const slug of ["jane-smith", "josé", "金明", "a.b"]) {
      const base = "https://journal.example/author/" + slug;
      for (const suffix of ["", "/", "/rss", "/feed/", ".rss", ".xml", ".atom", ".json", "/feed/atom.xml"]) {
        assert.equal(feedUrlMatchesProfilePrefix(base + suffix + "?lang=en", base + "/"), true, suffix);
      }
      for (const extra of ["son", "2", "宇", "-other", ".writer", ".rss-other"]) {
        assert.equal(feedUrlMatchesProfilePrefix(base + extra + "/rss", base), false, slug + extra);
      }
    }
  });
});

const writer = "Example Writer";

async function discover(t, { links = [], description, page }) {
  const env = { CONTENT_BUCKET: createFileBackedR2Bucket(new Map()) };
  t.mock.method(globalThis, "fetch", async input => {
    const url = new URL(input);
    if (url.pathname.endsWith("app.bsky.actor.getProfile")) {
      return Response.json({ handle: "examplewriter.bsky.social", displayName: writer, description });
    }
    if (url.pathname.endsWith("app.bsky.feed.getAuthorFeed")) {
      return Response.json({ feed: links.map(link => ({ post: { record: { text: "My story " + link } } })) });
    }
    return page(url) ?? new Response(null, { status: 404 });
  });
  const result = await enrichAuthorAndPersist({ domain: "examplewriter.example", authorName: writer }, env);
  return (await lookupAuthorRegistry(env, { authorId: result.author_id })).record;
}

it("parsed coauthors prevent a false exclusion while empty or malformed bylines prove nothing", async t => {
  const person = name => ({ "@type": "Person", name });
  const owner = person(writer);
  const guest = person("Guest Author");
  const other = person("Other Contributor");
  const cases = [
    [[owner, guest], false], [[guest, owner], false], [[guest, other, owner], false],
    [[guest, other], true], [[other, guest], true],
    [[], false], [[{ "@id": "#missing" }], false], [null, false],
  ];
  const links = cases.map((_, i) => "https://journal-" + i + ".example/story/winter-in-a-meadow");
  const record = await discover(t, { links, page(url) {
    const index = links.indexOf(url.href);
    if (index < 0) return;
    const [author] = cases[index];
    const json = JSON.stringify({ "@type": "Article", author: author ?? [guest] });
    return new Response('<meta name="author" content="Guest Author"><script type="application/ld+json">' +
      (author ? json : json.slice(0, -1)) + '</script>');
  } });
  for (const [i, [people, negative]] of cases.entries()) {
    const edge = record.cross_platform_evidence.find(e => e.claim_text === links[i]);
    assert.ok(edge, links[i]);
    assert.equal(edge.disposition === "negative_verified", negative, JSON.stringify(people));
    if (!people?.includes(owner)) {
      assert.equal(edge.corroborated, false);
      assert.ok(!record.articles.some(a => a.url === links[i]));
    }
  }
  assert.ok(record.articles.some(a => a.url === links[0]));
});

for (const [path, bio] of [
  ["/about", "Over three years at Vox covering oceans."],
  ["/about/", "She spent 11 years at Vox covering oceans."],
  ["/bio", "She worked as a Vox opinion writer from 2000 to 2024."],
  [null, null],
]) {
  it("looks beyond a tagline for verified employment on " + (path ?? "unavailable About pages"), async t => {
    const archive = "https://www.vox.com/authors/example-writer";
    const tagline = "Example Writer covers the climate and the people facing a changing world.";
    const record = await discover(t, { page(url) {
      if (url.href === "https://examplewriter.example/") {
        return new Response('<meta name="description" content="' + tagline + '">', { headers: { "content-type": "text/html" } });
      }
      if (url.hostname === "examplewriter.example" && url.pathname === path) {
        return new Response("<script>writer at Wired</script><p>" + bio + "</p>");
      }
      if (url.href === archive) return new Response("<h1>Articles by Example Writer</h1>");
    } });
    assert.equal(record.bio, tagline);
    assert.deepEqual((record.cross_platform_evidence ?? []).map(e => [e.publisher_domain, e.corroboration_url]),
      bio ? [["vox.com", archive]] : []);
  });
}

for (const status of [401, 403]) {
  for (const kind of ["cross_platform_employer", "social_bio", "social_post_link"]) {
    it("leaves denied bodies unread and records publisher-specific reasons for " + kind + " " + status, async t => {
      const bio = "I was a columnist at New York Times, then a reporter at Vox in 2015.";
      const publishers = [["nytimes.com", "credential_missing"], ["vox.com", "bot_blocked"]];
      const links = kind === "social_post_link" ? publishers.map(([host]) => "https://www." + host + "/story/report") : [];
      const denied = [];
      const record = await discover(t, {
        links, description: kind === "social_bio" ? bio : null,
        page(url) {
          if (kind === "cross_platform_employer" && url.href === "https://examplewriter.example/about") return new Response(bio);
          if (!publishers.some(([host]) => url.hostname.replace(/^www\./, "") === host)) return;
          const response = new Response('<meta name="author" content="Example Writer"><h1>Articles by Example Writer</h1>', { status });
          denied.push({ url: url.href, response });
          return response;
        },
      });
      for (const [domain, cause] of publishers) {
        const edge = record.cross_platform_evidence.find(e => e.publisher_domain === domain);
        assert.ok(edge, domain);
        assert.equal(edge.kind, kind);
        assert.equal(edge.corroboration_failure_status, status);
        assert.equal(edge.incomplete_cause, cause);
        assert.equal(edge.corroborated, false);
        assert.equal(edge.corroboration_url, null);
        assert.notEqual(edge.disposition, "negative_verified");
      }
      assert.ok(denied.every(({ response }) => !response.bodyUsed));
      const requests = denied.map(d => d.url);
      assert.equal(new Set(requests).size, requests.length);
      if (links.length) assert.deepEqual(requests.toSorted(), links.toSorted());
      assert.deepEqual(record.articles, []);
      assert.deepEqual(record.source_feeds, []);
    });
  }
}
