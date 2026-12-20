import assert from "node:assert/strict";
import test from "node:test";
import { applySignalToProfile, recordServedImpressionsToProfile } from "../discover.ts";

const target = "https://journal.example/essays/polar-currents";
const at = seconds => new Date(Date.UTC(2026, 2, 1) + seconds * 1000).toISOString();
const send = (profile, signal, time, url = target) => applySignalToProfile(profile, "reader", {
  item_url: url, recorded_at: at(time), signal,
  topics: [url === target ? "ocean" : "elsewhere"], source_domain: new URL(url).hostname,
});
function replayAfterBrowsing(profile, count) {
  let state = profile;
  for (let i = 0; i < count; i++) {
    state = send(state, i % 2 ? "save" : "open", i + 11, "https://other.example/articles/" + (i % 17));
  }
  state = recordServedImpressionsToProfile(state, "reader", [target], at(1000));
  return JSON.parse(JSON.stringify(state));
}

for (const action of ["dismiss", "thumbs_down"]) {
  test(action + " cannot undo a later correction after unrelated reading fills recent activity", () => {
    for (const count of [0, 99, 100, 101, 299]) {
      const profile = replayAfterBrowsing(send(send(null, action, 4), "undo_not_interested", 7), count);
      for (const time of [1, 4, 7]) {
        const replay = send(profile, action, time);
        assert.deepEqual(replay.dismissed_urls, [], "count=" + count + ", replay=" + time);
        assert.deepEqual(replay.topic_weights, profile.topic_weights);
        assert.deepEqual(replay.source_weights, profile.source_weights);
      }
      assert.deepEqual(send(profile, action, 1001).dismissed_urls, [target]);
    }
  });

  test("an old undo cannot clear a later " + action + " after its scoring receipt expires", () => {
    for (const count of [99, 100, 101, 299]) {
      const profile = replayAfterBrowsing(send(null, action, 7), count);
      assert.deepEqual(send(profile, "undo_not_interested", 1).dismissed_urls, [target]);
      for (const time of [7, 1001]) {
        const corrected = send(profile, "undo_not_interested", time);
        assert.deepEqual(corrected.dismissed_urls, []);
        assert.equal(corrected.topic_weights.ocean, count < 100 ? 0 : profile.topic_weights.ocean);
        assert.ok(corrected.recent_signals.length <= 100);
      }
    }
  });
}

test("expired feedback keeps bounded ordering information without keeping any penalty", () => {
  let state = null;
  for (let i = 0; i < 351; i++) state = send(state, i % 2 ? "dismiss" : "undo_not_interested", i, target + "-" + i);
  assert.equal(state.recent_signals.length, 100);
  assert.equal(state.previous_feedback.length, 200);
  assert.deepEqual(state.previous_feedback[0], [target + "-250", at(250)]);
  assert.deepEqual(state.previous_feedback.at(-1), [target + "-51", at(51)]);
  const before = structuredClone(state);
  const next = send(state, "dismiss", 400, target + "-250");
  assert.deepEqual(state, before);
  assert.ok(!next.previous_feedback.some(([url]) => url === target + "-250"));
  assert.equal(next.dismissed_urls[0], target + "-250");
});
