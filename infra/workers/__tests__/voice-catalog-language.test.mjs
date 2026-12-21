import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

import {
  CANTONESE_EDGE_VOICE_IDS,
  OFFICIAL_PARTNER_VOICES,
  RETIRED_VOICE_IDS,
  handleListDynamicVoices,
  handleVoicePreview,
} from "../voices.ts";
import { handleCachedTtsSynthesize } from "../index.ts";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "../../..");

function createInMemoryR2Bucket() {
  const store = new Map();
  return {
    store,
    async get(key) {
      const entry = store.get(key);
      if (!entry) return null;
      const bytes = entry.bytes;
      return {
        key,
        size: bytes.byteLength,
        body: new ReadableStream({
          start(controller) {
            controller.enqueue(bytes);
            controller.close();
          },
        }),
        httpMetadata: entry.httpMetadata,
        customMetadata: entry.customMetadata,
        async arrayBuffer() {
          return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
        },
      };
    },
    async put(key, value, options = {}) {
      const bytes =
        value instanceof Uint8Array
          ? value
          : value instanceof ArrayBuffer
            ? new Uint8Array(value)
            : new TextEncoder().encode(String(value));
      store.set(key, {
        bytes,
        httpMetadata: options.httpMetadata || {},
        customMetadata: options.customMetadata || {},
      });
    },
  };
}

const records = [
  ["zh-HK", "zh-HK-HiuMaanNeural", "Microsoft HiuMaan Online (Natural) - Chinese (Cantonese Traditional)"],
  ["zh-HK", "zh-HK-WanLungNeural", "Microsoft WanLung Online (Natural) - Chinese (Cantonese Traditional)"],
  ["zh-HK", "zh-HK-HiuGaaiNeural", "Microsoft HiuGaai Online (Natural) - Chinese (Cantonese Traditional)"],
  ["zh-HK", "zh-HK-Hiumaan:DragonHDOmniV2Neural", "Microsoft Hiumaan Online (Natural) - Chinese (Cantonese Traditional)"],
  ["zh-HK", "zh-HK-PerlaCourante:DragonLatestNeural", "Microsoft PerlaCourante Online (Natural) - Chinese (Cantonese Traditional)"],
  ["zh-HK", "zh-HK-Wanlung:DragonHDOmniV2Neural", "Microsoft Wanlung Online (Natural) - Chinese (Cantonese Traditional)"],
  ["zh-HK", "zh-HK-FutureCantoneseNeural", "Microsoft Future Online (Natural) - Chinese (Cantonese Traditional)"],
  ["yue-CN", "yue-CN-XiaoMinNeural", "Microsoft XiaoMin Online (Natural) - Chinese (Cantonese Simplified)"],
  ["zh-yue-HK", "zh-yue-HK-ExtlangNeural", "Microsoft Extlang Online (Natural)"],
  ["zh-TW", "zh-TW-HsiaoChenNeural", "Microsoft HsiaoChen Online (Natural) - Chinese (Taiwanese Mandarin)"],
  ["zh-CN", "zh-CN-XiaoxiaoNeural", "Microsoft Xiaoxiao Online (Natural) - Chinese (Mainland)"],
  ["zh-CN", "zh-CN-Yunxi:DragonHDLatestNeural", "Microsoft Yunxi Online (Natural) - Chinese (Mainland)"],
  ["zh-HK", "zh-HK-FixtureMandarinNeural", "Microsoft FixtureMandarin Online (Natural) - Chinese (Mandarin)"],
  ["en-HK", "en-HK-FixtureEnglishNeural", "Microsoft FixtureEnglish Online (Natural) - English (Hong Kong)"],
  ["en-US", "en-US-AvaNeural", "Microsoft Ava Online (Natural) - English (United States)"],
  ["ja-JP", "ja-JP-NanamiNeural", "Microsoft Nanami Online (Natural) - Japanese (Japan)"],
  ["ko-KR", "ko-KR-SunHiNeural", "Microsoft SunHi Online (Natural) - Korean (Korea)"],
  ["es-ES", "es-ES-ElviraNeural", "Microsoft Elvira Online (Natural) - Spanish (Spain)"],
  ["fr-FR", "fr-FR-DeniseNeural", "Microsoft Denise Online (Natural) - French (France)"],
].map(([Locale, ShortName, FriendlyName]) => ({ Locale, ShortName, FriendlyName, Gender: "Female" }));

const expectedCantoneseIDs = [
  "zh-HK-HiuMaanNeural",
  "zh-HK-WanLungNeural",
  "zh-HK-HiuGaaiNeural",
  "zh-HK-Hiumaan:DragonHDOmniV2Neural",
  "zh-HK-PerlaCourante:DragonLatestNeural",
  "zh-HK-Wanlung:DragonHDOmniV2Neural",
  "zh-HK-FutureCantoneseNeural",
  "yue-CN-XiaoMinNeural",
  "zh-yue-HK-ExtlangNeural",
];

test("the Edge catalog excludes confirmed and declared Cantonese without dropping Mandarin, Taiwan Mandarin, or en-HK", async (t) => {
  let requests = 0;
  t.mock.method(globalThis, "fetch", async (url) => {
    assert.match(String(url), /^https:\/\/speech\.platform\.bing\.com\//);
    requests++;
    return Response.json(records);
  });

  const read = async (lang = "") => {
    const q = lang ? `?lang=${encodeURIComponent(lang)}` : "";
    const r = await handleListDynamicVoices(new Request(`https://fixture.example/catalog${q}`));
    assert.equal(r.status, 200);
    return { response: r, body: await r.json() };
  };

  const edge = (arr) => arr.filter((v) => v.provider === "edge_tts");
  const ids = (arr) => edge(arr).map((v) => v.provider_voice_id);

  const zh = await read("zh-Hans");
  assert.equal(zh.body.edge_catalog, "complete");
  assert.equal(zh.body.default_voice_id, "edge_zh_cn_xiaoxiaoneural");
  assert(expectedCantoneseIDs.every((x) => !ids(zh.body.voices).includes(x)));
  assert(ids(zh.body.voices).includes("zh-TW-HsiaoChenNeural"));
  assert(ids(zh.body.voices).includes("zh-CN-XiaoxiaoNeural"));
  const twVoice = zh.body.voices.find((v) => v.provider_voice_id === "zh-TW-HsiaoChenNeural");
  assert(twVoice.language_codes.includes("zh-Hant"));
  assert.equal(
    zh.body.voices.find((v) => v.provider_voice_id === "zh-CN-Yunxi:DragonHDLatestNeural").display_name,
    "Yunxi",
    "Edge display_name must never leak internal :DragonHD* model suffixes"
  );
  assert(
    zh.body.voices
      .find((v) => v.provider_voice_id === "zh-HK-FixtureMandarinNeural")
      .language_tag.startsWith("HK")
  );
  assert(zh.body.voices.some((v) => v.provider === "fish_audio" && v.id === "fish_bohan"));
  assert(zh.body.voices.every((v) => v.preview_url === `/v1/reader-audio/audio/voices/${encodeURIComponent(v.id)}/preview`));
  assert.equal(zh.body.voices.filter((v) => v.is_default).length, 1);

  const all = await read();
  assert(expectedCantoneseIDs.every((x) => !ids(all.body.voices).includes(x)));
  assert(ids(all.body.voices).includes("en-HK-FixtureEnglishNeural"));

  // Explicit Cantonese requests (yue, yue-Hant, zh-yue, zh-yue-HK) are product opt-outs with zero upstream fetch.
  const requestsBeforeYue = requests;
  for (const yueTag of ["yue", "yue-Hant", "zh-yue", "zh-yue-HK"]) {
    const res = await read(yueTag);
    assert.equal(res.body.edge_catalog, "complete");
    assert.equal(res.body.total, 0);
    assert.equal(res.body.default_voice_id, null);
    assert.deepEqual(res.body.voices, []);
    assert.equal(res.response.headers.get("Cache-Control"), "public, max-age=3600");
  }
  assert.equal(requests, requestsBeforeYue, "Explicit Cantonese requests must not hit upstream");

  // Core language coverage: ko & es partner + Edge defaults
  for (const [lang, partnerId, expectedDefault] of [
    ["en", "fish_en_aria", "edge_en_us_avaneural"],
    ["ja", "fish_ja_yuki", "edge_ja_jp_nanamineural"],
    ["ko", "fish_ko_jihoon", "edge_ko_kr_sunhineural"],
    ["es", "fish_es_mateo", "edge_es_es_elviraneural"],
    ["fr", "fish_fr_claire", "edge_fr_fr_deniseneural"],
  ]) {
    const res = await read(lang);
    assert.equal(res.body.edge_catalog, "complete");
    assert.equal(res.body.default_voice_id, expectedDefault);
    assert(res.body.voices.some((v) => v.id === partnerId), `missing partner voice ${partnerId} for ${lang}`);
  }
});

test("malformed individual upstream rows are skipped gracefully without dropping healthy voices", async (t) => {
  const fullOffer = Array.from({ length: 24 }, (_, i) => ({
    Locale: "zh-CN",
    ShortName: `zh-CN-Fixture${String.fromCharCode(65 + i)}Neural`,
    Gender: "Female",
  }));

  let upstream;
  t.mock.method(globalThis, "fetch", async () => Response.json(upstream));
  const list = () => handleListDynamicVoices(new Request("https://fixture.example/catalog?lang=zh-Hans"));

  for (const [label, rows] of [
    ["null entry + missing Locale", [null, { ShortName: "MissingLocaleNeural" }, ...fullOffer]],
    ["non-string ShortName in requested locale", [{ Locale: "zh-CN", ShortName: 7 }, ...fullOffer]],
    ["missing ShortName in requested locale", [{ Locale: "zh-CN" }, ...fullOffer]],
    ["blank ShortName in requested locale", [{ Locale: "zh-CN", ShortName: "   " }, ...fullOffer]],
    ["malformed row past 24-voice cap", [...fullOffer, { Locale: "zh-CN", ShortName: null }]],
    ["malformed row in unrelated locale", [{ Locale: "es-ES", ShortName: 42 }, ...fullOffer]],
  ]) {
    upstream = rows;
    const response = await list();
    const offered = await response.json();
    await t.test(label, () => {
      assert.equal(response.status, 200);
      assert.equal(response.headers.get("Cache-Control"), "public, max-age=3600");
      assert.equal(offered.edge_catalog, "complete");
      assert.equal(offered.voices.filter((v) => v.provider === "edge_tts").length, 24);
      assert(offered.voices.some((v) => v.provider === "fish_audio"));
    });
  }
});

test("only real upstream failures or zero-valid-record rosters mark edge_catalog unavailable", async (t) => {
  const cantoneseOnly = { Locale: "zh-HK", ShortName: "zh-HK-HiuMaanNeural" };
  const taiwan = { Locale: "zh-TW", ShortName: "zh-TW-HsiaoChenNeural" };
  const english = { Locale: "en-US", ShortName: "en-US-AvaNeural" };

  const outages = [
    new Response(null, { status: 503 }),
    new Error("offline fixture"),
    new Response("not-json", { status: 200 }),
    Response.json({ error: "not an array" }),
    Response.json([]),
    Response.json([{ ShortName: "MissingLocaleFixture" }, { Locale: "zh-CN" }, null]),
  ];

  let nextResult;
  t.mock.method(globalThis, "fetch", async () => {
    if (nextResult instanceof Error) throw nextResult;
    return nextResult;
  });

  const list = (lang) =>
    handleListDynamicVoices(new Request(`https://fixture.example/catalog?lang=${encodeURIComponent(lang)}`));

  for (const outage of outages) {
    nextResult = outage;
    const response = await list("zh-Hans");
    const envelope = await response.json();
    assert.equal(response.status, 200);
    assert.equal(response.headers.get("Cache-Control"), "no-store");
    assert.equal(envelope.edge_catalog, "unavailable");
    assert(envelope.voices.length > 0, "Partner fallback must stay available on Edge outage");
    assert(envelope.voices.every((v) => v.provider !== "edge_tts"));
    assert.ok(envelope.default_voice_id, "Fallback default_voice_id should pick an available partner voice");
  }

  // Valid roster where all Mandarin voices were Cantonese -> honest complete empty Edge slice
  nextResult = Response.json([cantoneseOnly]);
  const filteredEmpty = await list("zh-Hans");
  const filteredBody = await filteredEmpty.json();
  assert.equal(filteredEmpty.headers.get("Cache-Control"), "public, max-age=3600");
  assert.equal(filteredBody.edge_catalog, "complete");
  assert(filteredBody.voices.every((v) => v.provider !== "edge_tts"));

  // Valid roster for an unsupported language (e.g. Esperanto) -> honest complete empty slice
  nextResult = Response.json([english, taiwan]);
  const unsupportedLang = await list("eo");
  const unsupportedBody = await unsupportedLang.json();
  assert.equal(unsupportedLang.headers.get("Cache-Control"), "public, max-age=3600");
  assert.equal(unsupportedBody.edge_catalog, "complete");
  assert.deepEqual(unsupportedBody.voices, []);
  assert.equal(unsupportedBody.default_voice_id, null);
});

test("cached voice preview endpoint reuses R2 bytes across repeated taps with zero repeat TTS calls", async () => {
  const bucket = createInMemoryR2Bucket();
  const bg = [];
  const ctx = { waitUntil: (p) => bg.push(p) };
  const fakeMp3 = new Uint8Array([0x49, 0x44, 0x33, 0x04, 0x11, 0x22, 0x33]);

  let synthCalls = 0;
  let lastSynthPayload = null;
  const fakeSynth = async (req) => {
    synthCalls += 1;
    lastSynthPayload = await req.json();
    return new Response(fakeMp3, {
      status: 200,
      headers: {
        "Content-Type": "audio/mpeg",
        "X-ReaderPod-TTS-Provider": "fish_audio_stream",
      },
    });
  };

  // HEAD before cache warm never triggers TTS synthesis
  const headMiss = await handleVoicePreview(
    new Request("https://api.readerpod.app/v1/reader-audio/audio/voices/fish_yutong/preview", { method: "HEAD" }),
    "fish_yutong",
    { CONTENT_BUCKET: bucket },
    ctx,
    fakeSynth
  );
  assert.equal(headMiss.status, 200);
  assert.equal(headMiss.headers.get("X-ReaderPod-Cache"), "MISS");
  assert.equal(synthCalls, 0);

  // 1st GET synthesizes once and populates R2
  const resp1 = await handleVoicePreview(
    new Request("https://api.readerpod.app/v1/reader-audio/audio/voices/fish_yutong/preview"),
    "fish_yutong",
    { CONTENT_BUCKET: bucket },
    ctx,
    fakeSynth
  );
  assert.equal(resp1.status, 200);
  assert.equal(resp1.headers.get("X-ReaderPod-Cache"), "MISS");
  assert.equal(resp1.headers.get("Cache-Control"), "public, max-age=86400");
  assert.equal(resp1.headers.get("X-ReaderPod-Voice-Id"), "fish_yutong");
  assert.equal(resp1.headers.get("X-ReaderPod-TTS-Provider"), "fish_audio_stream");
  assert.deepEqual(new Uint8Array(await resp1.arrayBuffer()), fakeMp3);
  assert.equal(synthCalls, 1);
  assert.equal(lastSynthPayload.provider, "fish_audio");
  assert.equal(lastSynthPayload.voice_id, "cf71d823861b4e0eadff1672d646da36");
  assert.equal(lastSynthPayload.language, "zh");
  assert.equal(lastSynthPayload.text, "你好，这是 ReaderPod 官方音色试听。");
  await Promise.all(bg);

  // 2nd GET by internal ID hits R2 -> 0 repeat TTS calls
  const resp2 = await handleVoicePreview(
    new Request("https://api.readerpod.app/v1/reader-audio/audio/voices/fish_yutong/preview"),
    "fish_yutong",
    { CONTENT_BUCKET: bucket },
    ctx,
    fakeSynth
  );
  assert.equal(resp2.status, 200);
  assert.equal(resp2.headers.get("X-ReaderPod-Cache"), "HIT");
  assert.deepEqual(new Uint8Array(await resp2.arrayBuffer()), fakeMp3);
  assert.equal(synthCalls, 1);

  // 3rd GET by provider_voice_id shares the exact same R2 preview object -> still HIT!
  const resp3 = await handleVoicePreview(
    new Request("https://api.readerpod.app/v1/reader-audio/audio/voices/cf71d823861b4e0eadff1672d646da36/preview"),
    "cf71d823861b4e0eadff1672d646da36",
    { CONTENT_BUCKET: bucket },
    ctx,
    fakeSynth
  );
  assert.equal(resp3.status, 200);
  assert.equal(resp3.headers.get("X-ReaderPod-Cache"), "HIT");
  assert.equal(synthCalls, 1);

  // HEAD on warm cache returns HIT with empty body
  const headHit = await handleVoicePreview(
    new Request("https://api.readerpod.app/v1/reader-audio/audio/voices/fish_yutong/preview", { method: "HEAD" }),
    "fish_yutong",
    { CONTENT_BUCKET: bucket },
    ctx,
    fakeSynth
  );
  assert.equal(headHit.status, 200);
  assert.equal(headHit.headers.get("X-ReaderPod-Cache"), "HIT");
  assert.equal((await headHit.arrayBuffer()).byteLength, 0);
  assert.equal(synthCalls, 1);
});

test("preview and synthesis reject Cantonese, retired aliases, and unauthorized voice IDs without calling TTS", async () => {
  const bucket = createInMemoryR2Bucket();
  let synthCalls = 0;
  const fakeSynth = async () => {
    synthCalls += 1;
    return new Response(new Uint8Array([1, 2, 3]), { status: 200 });
  };

  // Preview rejections
  for (const [voiceId, query, expectedStatus, expectedCode] of [
    ["zh-HK-HiuMaanNeural", "", 404, "VOICE_UNSUPPORTED"],
    ["yue-CN-XiaoMinNeural", "", 404, "VOICE_UNSUPPORTED"],
    ["fish_yutong", "?lang=yue", 404, "VOICE_UNSUPPORTED"],
    ["fish_yutong", "?lang=zh-yue-HK", 404, "VOICE_UNSUPPORTED"],
    ["mimo_v26_aria", "", 404, "RETIRED_VOICE"],
    ["mimo_default", "", 404, "RETIRED_VOICE"],
    ["0000000000000000000000000000dead", "", 404, "VOICE_NOT_FOUND"],
    ["..%2Fsecret", "", 400, "INVALID_VOICE_ID"],
  ]) {
    const resp = await handleVoicePreview(
      new Request(`https://api.readerpod.app/v1/reader-audio/audio/voices/${voiceId}/preview${query}`),
      voiceId,
      { CONTENT_BUCKET: bucket },
      undefined,
      fakeSynth
    );
    assert.equal(resp.status, expectedStatus, `preview ${voiceId}${query}`);
    assert.equal(resp.headers.get("Cache-Control"), "no-store");
    const body = await resp.json();
    assert.equal(body.code, expectedCode);
  }
  assert.equal(synthCalls, 0);

  // Synthesis rejections
  let upstreamCalls = 0;
  const fakeUpstream = async () => {
    upstreamCalls += 1;
    return new Response(new Uint8Array([1, 2, 3]), { status: 200 });
  };

  for (const [payload, expectedCode] of [
    [{ text: "你好", provider: "edge_tts", voice_id: "zh-HK-HiuMaanNeural", language: "zh-HK" }, "UNSUPPORTED_VOICE_LANGUAGE"],
    [{ text: "你好", provider: "edge_tts", voice_id: "zh-CN-XiaoxiaoNeural", language: "yue" }, "UNSUPPORTED_VOICE_LANGUAGE"],
    [{ text: "你好", provider: "edge_tts", voice_id: "zh-CN-XiaoxiaoNeural", language: "zh-yue" }, "UNSUPPORTED_VOICE_LANGUAGE"],
    [{ text: "Hello", provider: "xiaomi_mimo", voice_id: "mimo_v26_aria" }, "RETIRED_VOICE"],
    [{ text: "Hello", provider: "xiaomi_mimo", voice_id: "mimo_default" }, "RETIRED_VOICE"],
    [{ text: "Hello", provider: "fish_audio", voice_id: "0000000000000000000000000000dead" }, "UNKNOWN_VOICE"],
    [{ text: "Hello", provider: "edge_tts", voice_id: "not_a_real_edge_voice" }, "UNKNOWN_VOICE"],
    [{ text: "   ", provider: "edge_tts", voice_id: "en-US-AvaNeural" }, "INVALID_TTS_REQUEST"],
  ]) {
    const req = new Request("https://api.readerpod.app/v1/reader-audio/audio/synthesize", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(payload),
    });
    const resp = await handleCachedTtsSynthesize(req, { CONTENT_BUCKET: bucket }, undefined, fakeUpstream);
    assert.equal(resp.status, 400, `synthesize expected 400 for ${JSON.stringify(payload)}`);
    assert.equal(resp.headers.get("Cache-Control"), "no-store");
    const body = await resp.json();
    assert.equal(body.code, expectedCode);
  }
  assert.equal(upstreamCalls, 0);
  assert.equal(bucket.store.size, 0);

  // Synthesis resolves internal Edge catalog ID and shares R2 cache with provider_voice_id
  const bg = [];
  const ctx = { waitUntil: (p) => bg.push(p) };
  let capturedBody = null;
  const edgeUpstream = async (req) => {
    upstreamCalls += 1;
    capturedBody = await req.json();
    return new Response(new Uint8Array([0x49, 0x44, 0x33]), {
      status: 200,
      headers: { "Content-Type": "audio/mpeg" },
    });
  };
  const r1 = await handleCachedTtsSynthesize(
    new Request("https://api.readerpod.app/v1/reader-audio/audio/synthesize", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        text: "你好，这是 ReaderPod 官方音色试听。",
        provider: "edge_tts",
        voice_id: "edge_zh_xiaoxiao",
        language: "zh-Hans",
      }),
    }),
    { CONTENT_BUCKET: bucket },
    ctx,
    edgeUpstream
  );
  assert.equal(r1.status, 200);
  assert.equal(r1.headers.get("X-ReaderPod-Cache"), "MISS");
  assert.equal(capturedBody.voice_id, "zh-CN-XiaoxiaoNeural");
  await r1.arrayBuffer();
  await Promise.all(bg);

  const r2 = await handleCachedTtsSynthesize(
    new Request("https://api.readerpod.app/v1/reader-audio/audio/synthesize", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        text: "你好，这是 ReaderPod 官方音色试听。",
        provider: "edge_tts",
        voice_id: "zh-CN-XiaoxiaoNeural",
        language: "zh-Hans",
      }),
    }),
    { CONTENT_BUCKET: bucket },
    ctx,
    edgeUpstream
  );
  assert.equal(r2.status, 200);
  assert.equal(r2.headers.get("X-ReaderPod-Cache"), "HIT");
  assert.equal(upstreamCalls, 1);
});

test("Worker and Django official partner voice catalogs, Cantonese exclusions, and retired IDs stay in 100% parity", () => {
  const pySrc = fs.readFileSync(path.join(REPO_ROOT, "backend/apps/audio/tts_providers.py"), "utf8");
  const pySpecs = [];
  const specRe = /OfficialVoiceSpec\(\s*"([^"]+)",\s*"[^"]*",\s*"(fish_audio|xiaomi_mimo|edge_tts)",\s*"([^"]+)"/g;
  let match;
  while ((match = specRe.exec(pySrc)) !== null) {
    pySpecs.push({ id: match[1], provider: match[2], provider_voice_id: match[3] });
  }

  const pyPartnerVoices = pySpecs
    .filter((v) => v.provider === "fish_audio" || v.provider === "xiaomi_mimo")
    .sort((a, b) => a.id.localeCompare(b.id));
  const workerPartnerVoices = OFFICIAL_PARTNER_VOICES.map((v) => ({
    id: v.id,
    provider: v.provider,
    provider_voice_id: v.provider_voice_id,
  })).sort((a, b) => a.id.localeCompare(b.id));

  assert.deepEqual(
    workerPartnerVoices,
    pyPartnerVoices,
    "Partner voices drifted between infra/workers/voices.ts and backend/apps/audio/tts_providers.py"
  );

  for (const cantoneseId of CANTONESE_EDGE_VOICE_IDS) {
    assert(pySrc.includes(`"${cantoneseId}"`), `Django missing Cantonese exclusion ${cantoneseId}`);
  }
  for (const retiredId of RETIRED_VOICE_IDS) {
    assert(pySrc.includes(`"${retiredId}"`), `Django missing retired voice guard ${retiredId}`);
  }
});

test("partner voices survive Edge outages and each advertised preview plays the selected narrator", async t => {
  let roster;
  t.mock.method(globalThis, "fetch", async () => Response.json(roster));
  const env = { CONTENT_BUCKET: createInMemoryR2Bucket() };
  const synthesized = [];
  const synthesize = async request => {
    const { provider, voice_id, language } = await request.json();
    synthesized.push(voice_id);
    return new Response([provider, voice_id, language].join("/"), { headers: { "Content-Type": "audio/mpeg" } });
  };
  for (const lang of ["en-US", "zh-Hans", "ja-JP", "ko-KR", "es-ES", "fr-FR"]) {
    const base = lang.split("-")[0];
    const expected = OFFICIAL_PARTNER_VOICES.filter(voice => voice.language_codes.includes(base));
    assert.ok(expected.length, lang);
    for (const [rows, status] of [[records, "complete"], [[null, {}], "unavailable"], [records.toReversed(), "complete"]]) {
      roster = rows;
      const response = await handleListDynamicVoices(new Request("https://fixture.example/catalog?lang=" + lang));
      const catalog = await response.json();
      assert.equal(catalog.edge_catalog, status, lang);
      const partners = catalog.voices.filter(voice => voice.provider !== "edge_tts");
      assert.deepEqual(partners.map(v => v.id).sort(), expected.map(v => v.id).sort(), lang);
      assert.deepEqual(catalog.voices.filter(v => v.is_default).map(v => v.id), [catalog.default_voice_id]);
      for (const voice of partners) {
        const path = voice.preview_url;
        assert.equal(path, "/v1/reader-audio/audio/voices/" + encodeURIComponent(voice.id) + "/preview");
        const preview = await handleVoicePreview(new Request("https://fixture.example" + path),
          path.split("/").at(-2), env, undefined, synthesize);
        assert.equal(preview.status, 200, voice.id);
        assert.equal(preview.headers.get("X-ReaderPod-Voice-Id"), voice.id);
        assert.equal(await preview.text(), [voice.provider, voice.provider_voice_id, base].join("/"), voice.id);
      }
    }
  }
  assert.deepEqual(synthesized.sort(), OFFICIAL_PARTNER_VOICES.map(v => v.provider_voice_id).sort());
});

test("reordering or damaging neighboring voice entries cannot change the available Mandarin voices", async t => {
  let input;
  t.mock.method(globalThis, "fetch", async () => Response.json(input));
  const read = async rows => {
    input = rows;
    const response = await handleListDynamicVoices(new Request("https://fixture.example/catalog?lang=zh-Hans"));
    assert.equal(response.status, 200);
    const body = await response.json();
    const voices = body.voices.filter(v => v.provider === "edge_tts");
    assert.equal(body.edge_catalog, "complete");
    assert.equal(body.voices.filter(v => v.is_default).length, 1);
    assert.equal(body.default_voice_id, "edge_zh_cn_xiaoxiaoneural");
    return voices.map(v => v.provider_voice_id).sort();
  };
  const expected = await read(records);
  assert.ok(expected.includes("zh-CN-XiaoxiaoNeural"));
  assert.ok(expected.includes("zh-TW-HsiaoChenNeural"));
  assert.ok(expectedCantoneseIDs.every(id => !expected.includes(id)));
  for (let start = 0; start < records.length; start++) {
    const rotated = [...records.slice(start), ...records.slice(0, start)];
    for (const bad of [null, { Locale: "en-US" }, { Locale: "zh-CN", ShortName: " " },
      { Locale: "zh-CN", ShortName: 7 }]) {
      rotated.splice(start, 0, bad);
      assert.deepEqual(await read(rotated), expected);
    }
  }
});
