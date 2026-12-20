import assert from "node:assert/strict";
import test from "node:test";
import { parseHTML } from "linkedom/worker";
import { extractFigureCaptionsFromDom, htmlToCanonicalMarkdown } from "../markdown-content.ts";

const base = "https://journal.example/edition/";
const figure = (src, alt, caption) =>
  `<figure><img src="${src}" alt="${alt}"><figcaption>${caption}</figcaption></figure>`;
const images = (source, urls) => {
  const { document } = parseHTML(source);
  const captions = extractFigureCaptionsFromDom(document, base);
  const clean = '<p>Diagrams from this edition.</p>' + urls.map(url => `<p><img src="${url}"></p>`).join("");
  const converted = htmlToCanonicalMarkdown(clean, base, { figureCaptions: captions });
  return converted.blocks.flatMap((block, index) => block.block_type === "image"
    ? [[block.media_ref, converted.sidecar.blocks[index].alt, converted.sidecar.blocks[index].caption]]
    : []);
};

test("public Markdown attaches each query-selected figure only to its own rendition", () => {
  const source = figure("/media?asset=alpha", "Alpha alternative", "First figure caption")
    + figure("/media?asset=beta", "Beta alternative", "Second figure caption");
  const actual = images(source, [
    "/media?asset=alpha&width=1200", "/media?asset=beta&width=1200", "/media?asset=alpha&size=large",
  ]);
  assert.equal(actual.length, 3);
  assert.deepEqual(actual.slice(0, 2), [
    ["https://journal.example/media?asset=alpha&width=1200", "Alpha alternative", "First figure caption"],
    ["https://journal.example/media?asset=beta&width=1200", "Beta alternative", "Second figure caption"],
  ]);
  assert.deepEqual(actual[2].slice(1), [undefined, undefined]);
});

test("a conflicting inferred figure rendition is ignored, but an exact image remains attributed", () => {
  const source = figure("/plate.jpg?w=320", "First crop", "Caption for first crop")
    + figure("/plate.jpg?w=640", "Second crop", "Caption for second crop");
  const actual = images(source, ["/plate.jpg?w=1280", "/plate.jpg?w=320"]);
  assert.equal(actual.length, 2);
  assert.deepEqual(actual[0].slice(1), [undefined, undefined]);
  assert.deepEqual(actual[1], [
    "https://journal.example/plate.jpg?w=320", "First crop", "Caption for first crop",
  ]);
});

test("optimizer rendition matching keeps the underlying source URL and ordinary exact images", () => {
  const source = figure("/_next/image?url=%2Fmap.png&w=320&q=60", "Map alternative", "Map caption")
    + figure("/ordinary.jpg", "Original alt", "Original caption");
  const actual = images(source, [
    "/_next/image?url=%2Fmap.png&w=640&q=80", "/_next/image?url=%2Fother.png&w=640&q=80", "/ordinary.jpg",
  ]);
  assert.equal(actual.length, 3);
  assert.deepEqual(actual[0], [
    "https://journal.example/_next/image?url=%2Fmap.png&w=640&q=80", "Map alternative", "Map caption",
  ]);
  assert.deepEqual(actual[1].slice(1), [undefined, undefined]);
  assert.deepEqual(actual[2], ["https://journal.example/ordinary.jpg", "Original alt", "Original caption"]);
});

test("rendition options alone do not identify an original figure", () => {
  const values = [
    ["/media?w=320&quality=80", "/media?w=640&quality=80"],
    ["/_next/image?w=320&q=60&format=webp", "/_next/image?w=640&q=80&format=webp"],
    ["/media?asset=&w=320", "/media?asset=&w=640"],
    ["/media?asset=first&asset=second&w=320", "/media?asset=first&asset=second&w=640"],
  ];
  for (const [origin, target] of values) {
    const actual = images(figure(origin, "Origin alt", "Origin caption"), [target, origin]);
    assert.equal(actual.length, 2);
    assert.deepEqual(actual[0].slice(1), [undefined, undefined], target);
    assert.deepEqual(actual[1].slice(1), ["Origin alt", "Origin caption"]);
  }
});

test("SVG fragments selecting distinct views are not figure aliases", () => {
  const source = figure("/plate.svg#view-a", "View A alternative", "View A caption");
  const actual = images(source, ["/plate.svg#view-b", "/plate.svg#view-a"]);
  assert.deepEqual(actual, [
    ["https://journal.example/plate.svg#view-b", undefined, undefined],
    ["https://journal.example/plate.svg#view-a", "View A alternative", "View A caption"],
  ]);
});

test("reordered optimizer renditions cannot swap two editorial images or their captions", () => {
  for (const size of [1, 2, 5, 13]) {
    const ids = Array.from({length: size}, (_, index) => index);
    const rendition = (id, width) => "/_next/image?url=" + encodeURIComponent("/chart/" + id + ".jpg") +
      "&w=" + width + "&q=70";
    const original = ids.map(id => figure(rendition(id, 320), "Alt " + id, "Note " + id)).join("");
    for (const width of [640, 960, 1280]) {
      const order = [...ids.slice(1), ids[0]].reverse();
      const urls = order.map(id => rendition(id, width));
      const results = images(original, urls);
      assert.equal(results.length, size);
      for (const [index, id] of order.entries()) {
        assert.deepEqual(results[index], [new URL(urls[index], base).href, "Alt " + id, "Note " + id]);
      }
    }
  }
});
