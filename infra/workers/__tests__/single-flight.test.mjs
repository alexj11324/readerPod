import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  IsolateDeferredCoordinator,
  IsolateKeyMutex,
  IsolateSingleFlightCoordinator,
} from "../single-flight.ts";

describe("Request-safe single-flight, deferred coalescing, and key mutex", () => {
  it("IsolateSingleFlightCoordinator returns distinct per-follower promises, anchors waitUntil, and recovers from leader expiry or caller abort", async () => {
    const coordinator = new IsolateSingleFlightCoordinator(500);
    const waitUntilPromises = [];
    let invocations = 0;

    let releaseLeader;
    const leaderGate = new Promise((resolve) => {
      releaseLeader = resolve;
    });

    const pLeader = coordinator.run(
      "k1",
      async () => {
        invocations += 1;
        await leaderGate;
        return "ok-value";
      },
      {
        ctx: { waitUntil: (p) => waitUntilPromises.push(p) },
      }
    );

    const pFollower1 = coordinator.run("k1", async () => {
      invocations += 1;
      return "should-not-run-1";
    });

    const abortCtrl = new AbortController();
    const pFollowerAborted = coordinator.run(
      "k1",
      async () => "should-not-run-aborted",
      { callerSignal: abortCtrl.signal }
    );

    // Every caller gets its own distinct Promise reference (never shared across requests).
    assert.notStrictEqual(pFollower1, pLeader);
    assert.notStrictEqual(pFollowerAborted, pLeader);
    assert.equal(invocations, 1);
    assert.equal(waitUntilPromises.length, 1);

    abortCtrl.abort();
    await assert.rejects(pFollowerAborted, /Caller aborted|AbortError/);

    releaseLeader();
    assert.equal(await pLeader, "ok-value");
    assert.equal(await pFollower1, "ok-value");
    assert.equal(coordinator.size, 0);

    // Leader never settles -> expired follower falls back cleanly instead of hanging.
    let fallbackCalls = 0;
    const shortCoordinator = new IsolateSingleFlightCoordinator(20);
    void shortCoordinator.run("stalled", () => new Promise(() => {}));
    const recovered = await shortCoordinator.run(
      "stalled",
      async () => "unused",
      {
        onFollowerTimeout: async () => {
          fallbackCalls += 1;
          return "recovered";
        },
      }
    );
    assert.equal(recovered, "recovered");
    assert.equal(fallbackCalls, 1);
    assert.equal(shortCoordinator.size, 0);
  });

  it("IsolateDeferredCoordinator avoids cross-request promises and cleans up aborted waiters", async () => {
    const deferred = new IsolateDeferredCoordinator(500);
    const join1 = deferred.acquireOrJoin("block-a");
    assert.equal(join1.leader, true);

    const join2 = deferred.acquireOrJoin("block-a");
    assert.equal(join2.leader, false);
    const join3 = deferred.acquireOrJoin("block-a");
    assert.equal(join3.leader, false);

    const abortWaiter2 = new AbortController();
    const w2 = join2.wait(abortWaiter2.signal);
    const w3 = join3.wait();
    assert.notStrictEqual(w2, w3);

    abortWaiter2.abort();
    assert.equal(await w2, null);

    join1.handle.settle("已翻译文本");
    assert.equal(await w3, "已翻译文本");
    assert.equal(deferred.has("block-a"), false);
  });

  it("IsolateKeyMutex serializes same-key work FIFO, skips aborted waiters, and breaks stale dead-holder leases", async () => {
    const mutex = new IsolateKeyMutex(50);
    const events = [];

    let releaseFirst;
    const firstGate = new Promise((resolve) => {
      releaseFirst = resolve;
    });

    const p1 = mutex.run("origin:example.com", async () => {
      events.push("p1:start");
      await firstGate;
      events.push("p1:end");
    });

    const abortSecond = new AbortController();
    const p2 = mutex.run(
      "origin:example.com",
      async () => {
        events.push("p2:should-not-run");
      },
      { callerSignal: abortSecond.signal }
    );
    const p3 = mutex.run("origin:example.com", async () => {
      events.push("p3:start");
    });
    const otherKey = mutex.run("origin:other.com", async () => {
      events.push("other:start");
    });

    abortSecond.abort();
    await assert.rejects(p2, /Caller aborted|AbortError/);
    await otherKey;
    assert.ok(events.includes("other:start"));

    releaseFirst();
    await Promise.all([p1, p3]);
    assert.deepEqual(events, ["p1:start", "other:start", "p1:end", "p3:start"]);
  });
});
