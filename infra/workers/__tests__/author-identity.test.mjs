import test from "node:test";
import assert from "node:assert/strict";

import { lookupWikidataAuthorIdentity } from "../author-identity.ts";

function wikidataEntity({ id, label, aliases = [], human = true, x = null, medium = null, substack = null, substackId = null, official = null, enwiki = null }) {
  return {
    id,
    labels: { en: { value: label } },
    aliases: { en: aliases.map((value) => ({ value })) },
    descriptions: { en: { value: `${label} description` } },
    sitelinks: enwiki ? { enwiki: { title: enwiki } } : {},
    claims: {
      ...(human ? { P31: [{ mainsnak: { datavalue: { value: { id: "Q5" } } } }] } : {}),
      ...(x ? { P2002: [{ mainsnak: { datavalue: { value: x } } }] } : {}),
      ...(medium ? { P3899: [{ mainsnak: { datavalue: { value: medium } } }] } : {}),
      ...(substack ? { P13568: [{ mainsnak: { datavalue: { value: substack } } }] } : {}),
      ...(substackId ? { P12007: [{ mainsnak: { datavalue: { value: substackId } } }] } : {}),
      ...(official ? { P856: [{ mainsnak: { datavalue: { value: official } } }] } : {}),
    },
  };
}

test("resolves an exact human Wikidata identity into canonical sameAs sources", async () => {
  const originalFetch = globalThis.fetch;
  try {
    globalThis.fetch = async (input) => {
      const url = new URL(typeof input === "string" ? input : input.url);
      if (url.searchParams.get("action") === "wbsearchentities") {
        return Response.json({ search: [{ id: "Q7651945" }] });
      }
      return Response.json({
        entities: {
          Q7651945: wikidataEntity({
            id: "Q7651945",
            label: "Sven Beckert",
            x: "Sven_Beckert",
            official: "https://www.svenbeckert.com/",
            enwiki: "Sven_Beckert",
          }),
        },
      });
    };

    const identity = await lookupWikidataAuthorIdentity("Sven Beckert");
    assert.equal(identity.qid, "Q7651945");
    assert.equal(identity.ambiguous, false);
    assert.deepEqual(identity.sameAs, [
      "https://www.wikidata.org/wiki/Q7651945",
      "https://en.wikipedia.org/wiki/Sven_Beckert",
      "https://www.svenbeckert.com/",
      "https://x.com/Sven_Beckert",
    ]);
  } finally {
    globalThis.fetch = originalFetch;
  }
});

test("rejects non-exact or non-human Wikidata search matches", async () => {
  const originalFetch = globalThis.fetch;
  try {
    globalThis.fetch = async (input) => {
      const url = new URL(typeof input === "string" ? input : input.url);
      if (url.searchParams.get("action") === "wbsearchentities") {
        return Response.json({ search: [{ id: "Q130020465" }] });
      }
      return Response.json({
        entities: {
          Q130020465: wikidataEntity({ id: "Q130020465", label: "Sven Beckert and Seth Rockman, editors", human: false }),
        },
      });
    };

    assert.equal(await lookupWikidataAuthorIdentity("Sven Beckert"), null);
  } finally {
    globalThis.fetch = originalFetch;
  }
});

test("fails closed as ambiguous when multiple exact human matches exist", async () => {
  const originalFetch = globalThis.fetch;
  try {
    globalThis.fetch = async (input) => {
      const url = new URL(typeof input === "string" ? input : input.url);
      if (url.searchParams.get("action") === "wbsearchentities") {
        return Response.json({ search: [{ id: "Q1" }, { id: "Q2" }] });
      }
      return Response.json({
        entities: {
          Q1: wikidataEntity({ id: "Q1", label: "Jane Smith" }),
          Q2: wikidataEntity({ id: "Q2", label: "Jane Smith" }),
        },
      });
    };

    const identity = await lookupWikidataAuthorIdentity("Jane Smith");
    assert.equal(identity.ambiguous, true);
    assert.deepEqual(identity.sameAs, []);
  } finally {
    globalThis.fetch = originalFetch;
  }
});


test("matches exact aliases and exposes verified Medium and Substack identities", async () => {
  const originalFetch = globalThis.fetch;
  try {
    globalThis.fetch = async (input) => {
      const url = new URL(typeof input === "string" ? input : input.url);
      if (url.searchParams.get("action") === "wbsearchentities") {
        return Response.json({ search: [{ id: "Q6791456" }] });
      }
      return Response.json({
        entities: {
          Q6791456: wikidataEntity({
            id: "Q6791456",
            label: "Matthew Yglesias",
            aliases: ["Matt Yglesias"],
            x: "mattyglesias",
            medium: "mattyglesias",
            substack: "mattyglesias",
            substackId: "12345",
          }),
        },
      });
    };

    const identity = await lookupWikidataAuthorIdentity("Matt Yglesias");
    assert.equal(identity.qid, "Q6791456");
    assert.deepEqual(identity.mediumUsernames, ["mattyglesias"]);
    assert.deepEqual(identity.substackHandles, ["mattyglesias"]);
    assert.deepEqual(identity.substackUserIds, ["12345"]);
    assert.ok(identity.sameAs.includes("https://medium.com/@mattyglesias"));
    assert.ok(identity.sameAs.includes("https://substack.com/@mattyglesias"));
    assert.ok(identity.sameAs.includes("https://substack.com/profile/12345"));
  } finally {
    globalThis.fetch = originalFetch;
  }
});
