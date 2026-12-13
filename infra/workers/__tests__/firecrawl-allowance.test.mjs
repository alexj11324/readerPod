import assert from "node:assert/strict";
import { test } from "node:test";
import { dailyLimit, readAllowance, reserveRecovery } from "../firecrawl-allowance.ts";

const env = {
  FIRECRAWL_RECOVERY_DAILY_CAP: "100",
  FIRECRAWL_RECOVERY_HISTORY_CAP: "20",
  FIRECRAWL_RECOVERY_30D_CAP: "1500",
};
const day = "2026-01-01";
const DAY = 86_400_000;
const midnight = Date.parse(day + "T00:00:00Z");
const ago = n => new Date(midnight - n * DAY).toISOString().slice(0, 10);
const digest = n => n.toString(16).padStart(64, "0");
const digests = n => Array.from({ length: n }, (_, i) => digest(i + 1));
const prefix = "ops/firecrawl-recovery/v1/";
const key = date => prefix + date + "/reservations.json";
const recent = n => prefix + "recent/" + digest(n);

function fixture(t) {
  let now = midnight + 100;
  t.mock.method(Date, "now", () => now);
  const store = new Map(), reads = [], writes = [];
  const bucket = {
    async get(k) { reads.push(k); return store.get(k) ?? null; },
    async put(k, value, { onlyIf } = {}) {
      const existing = store.get(k);
      if (onlyIf?.etagDoesNotMatch === "*" && existing) return null;
      if (onlyIf?.etagMatches && existing?.etag !== onlyIf.etagMatches) return null;
      writes.push(k);
      const obj = { etag: String(writes.length), uploaded: new Date(now), json: async () => JSON.parse(value) };
      store.set(k, obj);
      return obj;
    },
  };
  return { bucket, store, reads, writes, time: ms => { now = ms; },
    seed: (days, entries) => bucket.put(key(ago(days)), JSON.stringify(entries)),
    reserve: (n, history = false, prior) => reserveRecovery(bucket, day, digest(n), env, history, prior),
  };
}

test("invalid or partial production limits fail closed; the original operator format still works", async t => {
  const { bucket, store } = fixture(t);
  for (const config of [{}, { FIRECRAWL_RECOVERY_DAILY_CAP: "11" },
    { ...env, FIRECRAWL_RECOVERY_DAILY_CAP: "101" }, { ...env, FIRECRAWL_RECOVERY_HISTORY_CAP: "21" },
    { ...env, FIRECRAWL_RECOVERY_30D_CAP: "1501" }, { ...env, FIRECRAWL_RECOVERY_30D_CAP: "0" },
    { ...env, FIRECRAWL_RECOVERY_HISTORY_CAP: undefined }, { ...env, FIRECRAWL_RECOVERY_DAILY_CAP: "1e2" }]) {
    assert.equal(dailyLimit(config), 0);
    assert.equal(await reserveRecovery(bucket, day, digest(1), config, false), false);
  }
  assert.equal(store.size, 0);
  const legacy = { FIRECRAWL_RECOVERY_DAILY_CAP: "2" };
  await bucket.put(key(day), JSON.stringify(["prior"]));
  assert.equal(await reserveRecovery(bucket, day, digest(1), legacy, true), false);
  assert.equal(await reserveRecovery(bucket, day, digest(1), legacy, false), true);
  assert.deepEqual(await store.get(key(day)).json(), ["prior", digest(1)]);
  assert.equal(await reserveRecovery(bucket, day, digest(2), legacy, false), false);
});

test("history draws from the shared 100 slots, leaves the rest for fresh items, and normalizes digests", async t => {
  const { reserve, bucket, writes } = fixture(t);
  for (let n = 1; n <= 20; n++) assert.equal(await reserve(n, true), true);
  assert.equal(await reserve(21, true), false);
  assert.equal(await reserve(1, false), false);
  assert.deepEqual(await readAllowance(bucket, day, env), {
    reserved: digests(20), remaining: 80, historyRemaining: 0, used30d: 20, historyUsed: 20,
  });
  for (let n = 21; n <= 100; n++) assert.equal(await reserve(n), true);
  assert.equal(await reserve(101), false);
  assert.equal(writes.filter(k => k === key(day)).length, 100);
});

test("concurrent callers share the last rolling slot across lanes and never charge the same digest twice", async t => {
  const { bucket, reserve, seed, store } = fixture(t);
  for (let n = 2; n <= 15; n++) await seed(n, digests(100));
  await seed(29, digests(99));
  await seed(30, digests(100));
  const attempts = await Promise.all([reserve(500), reserve(501, true), reserve(500)]);
  assert.equal(attempts.filter(Boolean).length, 1);
  assert.equal((await store.get(key(day)).json()).length, 1);
  const report = await readAllowance(bucket, day, env);
  assert.equal(report.used30d, 1500);
  assert.equal(report.remaining, 0);
  assert.equal(report.historyRemaining, 0);
  assert.equal(await reserve(502), false);
});

test("read-only preview includes day 29, excludes day 30; reservations reuse closed days but re-read yesterday", async t => {
  const { bucket, reserve, seed, reads, writes } = fixture(t);
  await seed(29, digests(3));
  await seed(30, ["corrupt"]);
  assert.equal((await readAllowance(bucket, day, env)).used30d, 3);
  assert.equal(reads.includes(key(ago(30))), false);
  assert.equal(writes.length, 2);
  assert.equal(await reserve(100), true);
  await seed(1, digests(12));
  reads.length = 0;
  assert.deepEqual(await readAllowance(bucket, day, env), {
    reserved: [digest(100)], remaining: 99, historyRemaining: 20, used30d: 16, historyUsed: 0,
  });
  assert.equal(reads.length, 3);
});

test("crossing midnight during either write cannot authorize a stale-day attempt", async t => {
  for (const transition of [key(day), recent(1)]) await t.test(transition, async sub => {
    const { bucket, reserve, time } = fixture(sub);
    const put = bucket.put;
    bucket.put = async (...args) => {
      const result = await put(...args);
      if (args[0] === transition) time(midnight + DAY);
      return result;
    };
    assert.equal(await reserve(1), false);
    assert.equal(await reserve(2), false);
    assert.equal((await readAllowance(bucket, ago(-1), env)).used30d, 1);
  });
});

test("seven full days and a matching prior ETag are both required, even after daily rollover", async t => {
  const { bucket, reserve, time, store } = fixture(t);
  assert.equal(await reserve(1), true);
  const prior = store.get(recent(1)).etag;
  time(midnight + 7 * DAY + 99);
  const retry = tag => reserveRecovery(bucket, ago(-7), digest(1), env, false, tag);
  assert.equal(await retry(prior), false);
  time(Date.now() + 1);
  assert.equal(await retry("stale"), false);
  assert.equal(await retry(prior), true);
  assert.equal(await retry(prior), false);
});

test("bad ledgers, missing ETags and storage faults cannot release an allowance", async t => {
  const { bucket, store, reserve, seed } = fixture(t);
  for (const malformed of [null, {}, [123], ["not-a-digest"], [digest(1), "history:" + digest(1)],
    digests(101), digests(21).map(id => "history:" + id)]) {
    await seed(29, malformed);
    await assert.rejects(reserve(1), /invalid_recovery_ledger/);
  }
  await seed(29, []);
  await seed(0, []);
  store.get(key(day)).etag = undefined;
  await assert.rejects(reserve(1), /invalid_recovery_ledger/);
  await bucket.put(prefix + day + "/closed-days.json", "{}");
  await assert.rejects(reserve(1), /invalid_recovery_summary/);
  bucket.get = async () => { throw new Error("unavailable"); };
  await assert.rejects(reserve(1), /unavailable/);
  assert.equal(store.has(recent(1)), false);
});

test("losing the cooldown CAS or an acknowledgement consumes at most one non-refundable slot", async t => {
  const { bucket, reserve, store } = fixture(t);
  const put = bucket.put;
  bucket.put = async (...args) => {
    if (args[0] === recent(1)) return null;
    const saved = await put(...args);
    if (args[0] === recent(2)) throw new Error("ack_lost");
    return saved;
  };
  assert.equal(await reserve(1), false);
  await assert.rejects(reserve(2), /ack_lost/);
  assert.equal(await reserve(1), false);
  assert.equal(await reserve(2), false);
  assert.deepEqual(await store.get(key(day)).json(), digests(2));
});

test("concurrent history cannot exceed its own quota even when the daily pool has space", async t => {
  const { bucket, seed, reserve } = fixture(t);
  await seed(0, digests(19).map(id => "history:" + id));
  const attempts = await Promise.all([reserve(20, true), reserve(21, true)]);
  assert.equal(attempts.filter(Boolean).length, 1);
  assert.equal(await reserve(22, true), false);
  assert.equal(await reserve(23), true);
  const report = await readAllowance(bucket, day, env);
  assert.equal(report.historyUsed, 20);
  assert.equal(report.remaining, 79);
});
