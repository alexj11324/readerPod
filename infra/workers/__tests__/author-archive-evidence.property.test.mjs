import assert from "node:assert/strict";
import test from "node:test";
import { countEditorialBibliographyWorks, createArticleAppender } from "../authors.ts";
import { mergeRegistryArticlePair, normalizeRegistryArticle } from "../author-registry.ts";

const work = {
  title: "Twin Peaks episode 15 recap",
  url: "https://journal.example/culture/twin-peaks-episode-15-recap",
  published_at: "2026-02-01T09:00:00Z",
  content_kind: "article",
  kind_authoritative: true,
  evidence_url: "https://journal.example/by/taylor-reed",
  evidence_source_url: "https://journal.example/archive",
  byline_authors: ["Taylor Reed"],
};
const preview = {
  ...work, kind_authoritative: false, content_kind: "podcast",
  published_at: "1970-01-01T00:00:00Z",
  evidence_url: "https://journal.example/feed", evidence_source_url: "https://journal.example/",
  byline_authors: ["Sam Li", "Taylor Reed"],
};
for (const stage of ["append", "registry"]) {
  test(stage + " keeps the verified type, source and real date together in either order", () => {
    for (const kind of ["article", "podcast", "video", "newsletter", "discussion", "qanda"]) {
      const exact = { ...work, content_kind: kind };
      for (const rows of [[preview, exact], [exact, preview]]) {
        const appender = createArticleAppender(1);
        let current = null;
        for (const row of [...rows, ...rows]) {
          if (stage === "append") {
            appender.append(row);
            assert.equal(appender.articles.length, 1);
            current = appender.articles[0];
          } else {
            const saved = normalizeRegistryArticle(row);
            current = current ? mergeRegistryArticlePair(current, saved) : saved;
          }
        }
        assert.equal(current.content_kind, kind);
        assert.equal(current.kind_authoritative, true);
        assert.equal(current.published_at, work.published_at);
        assert.equal(current.evidence_url, work.evidence_url);
        assert.equal(current.evidence_source_url, work.evidence_source_url);
        assert.deepEqual(current.byline_authors.toSorted(), ["Sam Li", "Taylor Reed"]);
        assert.equal(countEditorialBibliographyWorks([current]), Number(["article", "newsletter"].includes(kind)));
      }
    }
  });
}

test("a real recording still wins over a text classification", () => {
  const audio = { ...preview, audio_url: "https://journal.example/audio/episode.mp3" };
  for (const rows of [[work, audio], [audio, work]]) {
    const out = createArticleAppender(1);
    rows.forEach(out.append);
    assert.equal(out.articles[0].content_kind, "podcast");
    assert.equal(out.articles[0].audio_url, audio.audio_url);
    assert.equal(out.articles[0].evidence_url, audio.evidence_url);
    assert.equal(countEditorialBibliographyWorks(out.articles), 0);
  }
});
