import assert from "node:assert/strict";
import { describe, it } from "node:test";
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
