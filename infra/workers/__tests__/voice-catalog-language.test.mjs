import assert from "node:assert/strict";
import test from "node:test";
import { handleListDynamicVoices } from "../voices.ts";
const records=[
  ["zh-HK","zh-HK-HiuMaanNeural"], ["zh-HK","zh-HK-WanLungNeural"],
  ["zh-HK","zh-HK-HiuGaaiNeural"], ["zh-HK","zh-HK-Hiumaan:DragonHDOmniV2Neural"],
  ["zh-HK","zh-HK-PerlaCourante:DragonLatestNeural"], ["zh-HK","zh-HK-Wanlung:DragonHDOmniV2Neural"],
  ["yue-CN","yue-CN-XiaoMinNeural"], ["zh-TW","zh-TW-HsiaoChenNeural"], ["zh-CN","zh-CN-XiaoxiaoNeural"],
  ["zh-HK","zh-HK-FixtureMandarinNeural"], ["en-HK","en-HK-FixtureEnglishNeural"],
].map(([Locale,ShortName])=>({Locale,ShortName,Gender:"Female"}));
// Independent expected exclusions: reordering the upstream fixture cannot change these.
const expectedCantoneseIDs = [
  "zh-HK-HiuMaanNeural", "zh-HK-WanLungNeural", "zh-HK-HiuGaaiNeural",
  "zh-HK-Hiumaan:DragonHDOmniV2Neural", "zh-HK-PerlaCourante:DragonLatestNeural",
  "zh-HK-Wanlung:DragonHDOmniV2Neural",
];
test("the Edge catalog excludes confirmed Cantonese without dropping ordinary Mandarin", async (t) => {
  let requests=0;
  let payload=records;
  t.mock.method(globalThis, "fetch", async (url)=>{
    assert.match(String(url),/^https:\/\/speech\.platform\.bing\.com\//);
    requests++;
    return Response.json(payload);
  });
  const read=async(lang="")=>{
   const q=lang?"?lang="+encodeURIComponent(lang):"";
   const r=await handleListDynamicVoices(new Request("https://fixture.example/catalog"+q));
   assert.equal(r.status,200);
   return (await r.json()).voices;
  };
  const edge=arr=>arr.filter(v=>v.provider==="edge_tts");
  const ids=arr=>edge(arr).map(v=>v.provider_voice_id);
  const newzh=await read("zh-Hans");
  assert(expectedCantoneseIDs.every(x=>!ids(newzh).includes(x)));
  assert(ids(newzh).includes("zh-TW-HsiaoChenNeural") && ids(newzh).includes("zh-CN-XiaoxiaoNeural"));
  assert(newzh.find(v=>v.provider_voice_id==="zh-HK-FixtureMandarinNeural").language_tag.startsWith("HK"));
  const all=await read();
  assert([...expectedCantoneseIDs,"yue-CN-XiaoMinNeural"].every(x=>!ids(all).includes(x)));
  assert(ids(all).includes("en-HK-FixtureEnglishNeural"));
  assert.equal(ids(await read("yue-Hant")).length,0);
  assert(newzh.some(v=>v.provider==="fish_audio"));
  payload=[{Locale:"es-ES"},...records];
  assert(ids(await read("zh-Hans")).includes("zh-TW-HsiaoChenNeural"));
  assert.equal(requests,4);
});

test("only a successfully parsed Edge roster attests replacement for the offered language", async (t) => {
  const old = { Locale: "zh-HK", ShortName: "zh-HK-HiuMaanNeural" };
  const taiwan = { Locale: "zh-TW", ShortName: "zh-TW-HsiaoChenNeural" };
  const queue = [
    new Response(null, { status: 503 }),
    new Error("offline fixture"),
    Response.json([]),
    Response.json([{ ShortName: "MissingLocaleFixture" }]),
    Response.json([taiwan, { Locale: "zh-CN" }]),
    Response.json([{Locale: "en-US", ShortName: "en-US-AriaNeural"}]),
    Response.json([old]),
    Response.json([old, taiwan]),
    Response.json([taiwan]),
  ];
  let calls = 0;
  t.mock.method(globalThis, "fetch", async (url) => {
    assert.equal(new URL(url).hostname, "speech.platform.bing.com");
    calls++;
    const result = queue.shift();
    if (result instanceof Error) throw result;
    return result;
  });
  const list = (lang) => handleListDynamicVoices(new Request("https://fixture.example/catalog?lang=" + lang));
  for (let i = 0; i < 6; i++) {
    const response = await list("zh-Hans");
    const envelope = await response.json();
    assert.equal(response.status, 200);
    assert.equal(response.headers.get("Cache-Control"), "no-store");
    assert.equal(envelope.language, "zh-Hans");
    assert.equal(envelope.total, envelope.voices.length);
    assert.equal(envelope.edge_catalog, "unavailable");
    assert(envelope.voices.length > 0);
    assert(envelope.voices.every((v) => v.provider !== "edge_tts"));
  }
  const intentionalZero = await (await list("zh-Hans")).json();
  assert.equal(intentionalZero.edge_catalog, "complete");
  assert(intentionalZero.voices.every((v) => v.provider !== "edge_tts"));
  const recovery = await (await list("zh-Hans")).json();
  assert.equal(recovery.edge_catalog, "complete");
  assert.deepEqual(recovery.voices.filter((v) => v.provider === "edge_tts").map((v) => v.provider_voice_id),
    [taiwan.ShortName]);
  const intentionallyUnsupported = await (await list("yue")).json();
  assert.equal(intentionallyUnsupported.edge_catalog, "complete");
  assert.deepEqual(intentionallyUnsupported.voices, []);
  assert.equal(calls, 9);
});

test("a malformed requested-locale ID withholds authority without losing partner fallback", async (t) => {
  const voice = { Locale: "zh-TW", ShortName: "zh-TW-HsiaoChenNeural" };
  // Alphabetic suffixes are distinct display names under the existing Edge deduper.
  const fullOffer = Array.from({ length: 24 }, (_, i) => ({
    Locale: "zh-CN",
    ShortName: "zh-CN-Fixture" + String.fromCharCode(65 + i) + "Neural",
  }));
  let upstream;
  t.mock.method(globalThis, "fetch", async () => Response.json(upstream));
  const list = () => handleListDynamicVoices(new Request("https://fixture.example/catalog?lang=zh-Hans"));
  for (const [name, rows] of [
    ["missing", [voice, { Locale: "zh-CN" }]],
    ["non-string", [voice, { Locale: "zh-CN", ShortName: 7 }]],
    ["blank", [voice, { Locale: "zh-CN", ShortName: "   " }]],
    ["after display cap", [...fullOffer, { Locale: "zh-CN" }]],
  ]) {
    upstream = rows;
    const response = await list();
    const offered = await response.json();
    await t.test(name, () => {
      assert.equal(response.status, 200);
      assert.equal(response.headers.get("Cache-Control"), "no-store");
      assert.equal(offered.edge_catalog, "unavailable");
      assert(offered.voices.some((v) => v.provider === "fish_audio"));
      assert(offered.voices.every((v) => v.provider !== "edge_tts"));
    });
  }
  upstream = [{ Locale: "es-ES" }, ...fullOffer, { Locale: "en-US", ShortName: " " }];
  const recovered = await (await list()).json();
  assert.equal(recovered.edge_catalog, "complete");
  assert.equal(recovered.voices.filter((v) => v.provider === "edge_tts").length, 24);
});
