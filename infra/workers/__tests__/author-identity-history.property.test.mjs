import assert from "node:assert/strict";
import test from "node:test";
import {
  canonicalizeIdentityUrl, computeDeterministicAuthorId, disambiguateAuthorIdentityWithJev,
  isSharedHostingApexHost, authorRegistryByCompositeKey, normalizeAuthorKeyName,
} from "../author-registry.ts";
import {
  extractTargetPersonIdentityLinksFromHtml, googleNewsTitleConflict, isArticleStrictlyForXAuthor,
} from "../authors.ts";
import { extractEmployerClaims, resolvePublisherCandidates } from "../author-crossplatform.ts";
import { verifyCrossWebCandidatesWithJev } from "../author-firecrawl.ts";

const profile = (domain, displayName, sameAs) => ({ displayName, domain, sameAs, bio: null });
const identity = (sameAs, authorName = "Taylor Reed", domain = "journal.example") =>
  computeDeterministicAuthorId({ sameAs, authorName, domain, isPersonalSite: false });

test("strong links support name variants symmetrically without collapsing namesakes", async () => {
  for (const [left, right, together] of [
    ["Taylor Reed", "Taylor Q. Reed", true],
    ["Taylor Q Reed", "Taylor G Reed", false],
    ["Ana Silva", "ANA DA SILVA", true],
    ["Tomás Vega", "Vega, Tomás".normalize("NFD"), true],
    ["Jose Rivera", "José Silva", false],
    ["François Levé", "Francois Leve", true],
  ]) {
    for (const reverse of [false, true]) {
      const a = profile("journal.example", left, ["https://x.com/writer"]);
      const b = profile("magazine.example", right, ["https://twitter.com/Writer?lang=fr"]);
      const verdict = await disambiguateAuthorIdentityWithJev(reverse ? b : a, reverse ? a : b, {});
      assert.equal(verdict.decision === "same_person", together, [left, right, reverse].join("/"));
    }
  }
});

test("a shared publication alone cannot establish an omitted middle name", async () => {
  for (const names of [["Ana Silva", "Ana Maria Silva"], ["Nguyen Văn An", "Nguyen An"], ["Taylor Reed", "Taylor John Reed"]]) {
    for (const [left, right] of [names, names.toReversed()]) {
      for (const conflict of [false, true]) {
        const shared = "https://publisher.example/team";
        const a = profile("journal.example", left, [shared, ...(conflict ? ["https://www.wikidata.org/wiki/Q1234"] : [])]);
        const b = profile("magazine.example", right, [shared, ...(conflict ? ["https://www.wikidata.org/wiki/Q5678"] : [])]);
        const result = await disambiguateAuthorIdentityWithJev(a, b, {});
        assert.equal(result.decision, conflict ? "different_person" : "uncertain_keep_separate");
        assert.equal(result.method, conflict ? "strong_identity_conflict" : "unconfigured_fail_closed");
      }
    }
  }
});

test("profile storage preserves case while platform matching ignores only permitted variants", async () => {
  for (const [base, same, different] of [
    ["https://en.wikipedia.org/wiki/river_Lee", "https://en.wikipedia.org/wiki/River_Lee", "https://en.wikipedia.org/wiki/River_lee"],
    ["https://tr.wikipedia.org/wiki/istanbul", "https://tr.wikipedia.org/wiki/İstanbul", "https://tr.wikipedia.org/wiki/Istanbul"],
    ["https://az.wikipedia.org/wiki/ıraq", "https://az.wikipedia.org/wiki/Iraq", "https://az.wikipedia.org/wiki/iraq"],
    ["https://www.wikidata.org/wiki/Q2345", "https://wikidata.org/wiki/q2345", "https://wikidata.org/wiki/Q2346"],
    ["https://x.com/Writer", "http://twitter.com/writer", "https://x.com/writers"],
    ["https://github.com/Writer", "https://github.com/writer", "https://github.com/writer2"],
    ["https://bsky.app/profile/writer.example", "https://bsky.app/profile/WRITER.example", "https://bsky.app/profile/other.example"],
  ]) {
    const expected = await identity([base]);
    for (const alternate of [base, same, same + "?utm_source=share#section"]) {
      assert.equal(await identity([alternate], "Taylor Reed", "elsewhere.example"), expected, alternate);
      assert.equal(await identity([alternate, base, alternate]), expected);
      const stored = canonicalizeIdentityUrl(alternate);
      assert.equal(canonicalizeIdentityUrl(stored), stored);
      if (base.includes("wikipedia.org")) assert.equal(new URL(stored).pathname, new URL(alternate).pathname);
    }
    assert.notEqual(await identity([different]), expected, different);
  }
});

test("a shared homepage cannot identify contributors or overwrite legacy unicode keys", async () => {
  for (const domain of ["x.com", "github.com", "medium.com", "substack.com", "wordpress.com", "bsky.app"]) {
    assert.equal(isSharedHostingApexHost(domain), true);
    const ids = new Set();
    const keys = new Set();
    for (const name of ["Rina Élan", "Rina Elan", "张三", "张思", "Ali Kaya"]) {
      const home = "https://www." + domain + "/?ref=profile";
      const id = await identity([home], name, domain);
      assert.equal(id, await identity([], name, domain));
      assert.equal(normalizeAuthorKeyName(name), name.toLowerCase());
      ids.add(id);
      keys.add(authorRegistryByCompositeKey(domain, name));
    }
    assert.equal(ids.size, 5);
    assert.equal(keys.size, 5);
  }
});

test("only the requested person contributes profile links across graph and byline orders", () => {
  for (const name of ["Tomás Vega", "金明", "Sofia Li", "A. Reed"]) {
    const person = { "@type": "Person", name: name.normalize("NFD"), url: "/by/owner", sameAs: ["https://x.com/owner"] };
    const guest = { ...person, name: name + "son", url: "/by/guest", sameAs: ["https://x.com/guest"] };
    const org = { ...person, "@type": "Organization", url: "/about", sameAs: ["https://x.com/org"] };
    for (const authors of [[person, guest, org], [guest, org, person], [org, person, guest], [guest, org]]) {
      for (const data of [{ "@type": "Article", author: authors }, { "@graph": authors }]) {
        const html = '<script type="application/ld+json">' + JSON.stringify(data) + "</script>";
        const links = extractTargetPersonIdentityLinksFromHtml(html, "https://journal.example/story", name);
        const expected = authors.includes(person) ? "https://journal.example/by/owner" : null;
        assert.equal(links.authorUrl, expected);
        assert.deepEqual(links.sameAs.sort(), expected ? [expected, "https://x.com/owner"] : []);
      }
    }
  }
});

test("exact JSON-LD article credits outrank conflicting print bylines in either graph order", async t => {
  const url = "https://journal.example/articles/coastal-field-notes";
  const candidate = { url, title: "Field notes from the coast" };
  const authorName = "Taylor Reed";
  const other = "Sam Lane";
  let html;
  t.mock.method(globalThis, "fetch", async () => new Response(html, { headers: { "content-type": "text/html" } }));
  for (const field of ["url", "@id", "mainEntityOfPage"]) {
    const article = (address, author) => ({
      "@type": "NewsArticle", author, [field]: field === "mainEntityOfPage" ? { "@id": address } : address,
    });
    for (const exactAuthor of [authorName, other]) {
      const exact = article(url, exactAuthor);
      const print = article("https://journal.example/print/articles/coastal-field-notes", exactAuthor === authorName ? other : authorName);
      for (const graph of [[exact, print], [print, exact], [print]]) {
        html = '<script type="application/ld+json">' + JSON.stringify({ "@graph": graph }) + "</script>";
        const result = await verifyCrossWebCandidatesWithJev({}, [candidate],
          { authorName, primaryDomain: "writer.example" }, { fetchPageEvidence: true, unattributedFallback: "reject" });
        const credited = (graph.includes(exact) ? exact.author : print.author) === authorName;
        assert.deepEqual(result.accepted.map(row => row.url), credited ? [url] : [], JSON.stringify(graph));
        assert.equal(result.rejectedCount, credited ? 0 : 1);
        assert.deepEqual(result.unevaluated, []);
      }
    }
  }
});

test("X long-form works require both the requested account and positive verification", () => {
  for (const host of ["twitter.com", "x.com", "www.x.com"]) {
    for (const handle of ["writer", "WRITER", "writers", "write", "guest"]) {
      for (const kind of ["article", "status", "media"]) {
        for (const verified of [true, false]) {
          const url = "https://" + host + "/" + handle + "/" + kind + "/11223344556677";
          assert.equal(isArticleStrictlyForXAuthor(url, "Taylor Reed", "Taylor Reed", "writer", "Taylor Reed", null, verified),
            verified && handle.toLowerCase() === "writer" && kind !== "media", url);
        }
      }
    }
  }
});

test("a title mismatch survives matching publisher and byline evidence", () => {
  for (const title of ["Politics in SÃO PAULO", "山河故人", "Annual report 23", "The long-run future"]) {
    for (const suffix of ["", " | Journal", " – Morning Edition"]) {
      const evidence = "meta_author: Taylor Reed\npage_title: " + title.normalize("NFD").toLowerCase() + suffix;
      assert.equal(googleNewsTitleConflict(title, evidence), false);
      assert.equal(googleNewsTitleConflict(title + "x", evidence), true);
    }
  }
});

test("book awards do not hide an independent employer claim or become employers", () => {
  for (const [publication, domain] of [["Vox", "vox.com"], ["The Atlantic", "theatlantic.com"]]) {
    for (const tenure of ["three", "11", "seventeen"]) {
      for (const role of ["staff writer", "columnist", "correspondent"]) {
        const award = "Her book was a New York Times bestseller.";
        const work = "She spent " + tenure + " years as a " + role + " at " + publication + " covering economics.";
        for (const bio of [award, work, award + " " + work, work + " " + award, work + " " + work]) {
          const rows = resolvePublisherCandidates(extractEmployerClaims(bio));
          assert.deepEqual(rows.map(row => row.domain), bio === award ? [] : [domain], bio);
        }
      }
    }
  }
});
