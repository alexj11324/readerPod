import assert from "node:assert/strict";
import test from "node:test";
import { countEditorialBibliographyWorks } from "../authors.ts";
import { parseFeedDocument } from "../author-rsshub.ts";

const origin = "https://journal.example";
const source = origin + "/weekly/by/writer/feed";
const media = "audio/recording";
const url = i => origin + (i === "essay" ? "/2026/03/02/report-from-the-field" : "/events/book-talk-" + i);
const title = i => i === "essay" ? "Reflections from the field" : "Book Talk: Field Notes " + i;
const rss = rows => '<rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:media="http://search.yahoo.com/mrss/">' +
  '<channel><title>Journal</title><managingEditor>News Desk</managingEditor>' +
  rows.map(([i, names]) => '<item><link>' + url(i) + '</link><title>' + title(i) + '</title>' +
    names.map(name => '<dc:creator>' + name + '</dc:creator>').join("") +
    (i === "audio" ? '<media:content medium="audio" url="' + media + '" />' : "") + "</item>").join("") + "</channel></rss>";
const atom = rows => '<feed xmlns="http://www.w3.org/2005/Atom"><title>Journal</title><author><name>News Desk</name></author>' +
  rows.map(([i, names]) => '<entry><id>' + url(i) + '</id><link href="' + url(i) + '" /><title>' + title(i) + '</title>' +
    names.map(name => '<author><name>' + name + '</name></author>').join("") +
    (i === "audio" ? '<link rel="enclosure" type="audio/mpeg" href="' + media + '"/>' : "") + "</entry>").join("") + "</feed>";
const json = rows => JSON.stringify({
  version: "https://jsonfeed.org/version/1.1", title: "Journal", authors: [{ name: "News Desk" }],
  items: rows.map(([i, names]) => ({
    id: url(i), url: url(i), title: title(i), authors: names.map(name => ({ name })),
    attachments: i === "audio" ? [{ url: media, mime_type: "audio/mpeg" }] : [],
  })),
});

for (const [format, render] of [["rss+xml", rss], ["atom+xml", atom], ["feed+json", json]]) {
  test("joint credits, recording links and factual text counts survive noise in " + format, () => {
    for (const [writer, foreign] of [["Jo Lane", "Jo Lanes"], ["金明", "金明宇"], ["Zoë García", "Zoe Garcia"]]) {
      for (const count of [0, 1, 31]) {
        const notices = Array.from({ length: count }, (_, i) => [i, [writer]]);
        for (const reversed of [false, true]) {
          const credits = reversed ? ["Sam Lee", writer] : [writer, "Sam Lee"];
          const items = [...notices, ["guest", [foreign]], ["audio", credits], ["essay", credits]];
          const parsed = parseFeedDocument(render(reversed ? items.toReversed() : items), source, "application/" + format, 2,
            { authorName: writer, isPersonalSite: false }, "https://initial.example/weekly");
          const rows = parsed.articles;
          assert.deepEqual(rows.map(row => row.url).sort(), [url("essay"), url("audio")], writer);
          const audio = rows.find(row => row.url === url("audio"));
          assert.equal(audio.content_kind, "podcast");
          assert.equal(audio.audio_url, new URL(media, source).href);
          for (const row of rows) assert.deepEqual(row.byline_authors, credits);
          assert.equal(countEditorialBibliographyWorks(rows), 1);
        }
      }
    }
  });
}
