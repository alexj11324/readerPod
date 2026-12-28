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

  it("IsolateKeyMutex enforces exclusive dead-holder lease recovery, prevents double-wakeup & stale-finally unlock, and respects longer active leases", async () => {
    const mutex = new IsolateKeyMutex(40);
    const events = [];

    let releaseDeadHolder;
    const deadHolderGate = new Promise((resolve) => {
      releaseDeadHolder = resolve;
    });
    let releaseSecond;
    const secondGate = new Promise((resolve) => {
      releaseSecond = resolve;
    });

    // Holder 1 stalls beyond its 40ms lease without releasing.
    const deadHolder = mutex.run(
      "host:stalled",
      async () => {
        events.push("holder1:start");
        await deadHolderGate;
        events.push("holder1:late-finally");
      },
      { maxHoldMs: 40 }
    );

    // Both Waiter 2 and Waiter 3 queue behind Holder 1 -> only ONE wakes when Holder 1's lease expires.
    const waiter2 = mutex.run(
      "host:stalled",
      async () => {
        events.push("holder2:start");
        // Even if Holder 1's late finally runs while Holder 2 is in-flight, Holder 3 MUST stay blocked.
        releaseDeadHolder();
        await new Promise((r) => setTimeout(r, 25));
        events.push("holder2:after-late-finally");
        await secondGate;
        events.push("holder2:end");
      },
      { maxHoldMs: 1_000 }
    );

    const waiter3 = mutex.run(
      "host:stalled",
      async () => {
        events.push("holder3:start");
      },
      { maxHoldMs: 1_000 }
    );

    // Wait until Waiter 2 takes over after Holder 1 expires (and waitPastDelay so deadHolder's finally also runs while holder2 still holds secondGate).
    await new Promise((r) => setTimeout(r, 95));
    assert.ok(events.includes("holder2:start"));
    assert.ok(events.includes("holder1:late-finally"));
    assert.ok(events.includes("holder2:after-late-finally"));
    assert.equal(events.includes("holder3:start"), false, "Stale Holder 1 finally MUST NOT unlock Holder 2 before secondGate");

    releaseSecond();
    await Promise.all([deadHolder, waiter2, waiter3]);
    assert.ok(events.indexOf("holder3:start") > events.indexOf("holder2:end"));

    // Shorter waiter maxHoldMs MUST NOT prematurely enter fn() while an active holder is still within its longer lease.
    let longHolderActive = false;
    let shortEnteredConcurrently = false;
    let releaseLong;
    const longGate = new Promise((resolve) => {
      releaseLong = resolve;
    });
    const longHolder = mutex.run(
      "host:long",
      async () => {
        longHolderActive = true;
        await longGate;
        longHolderActive = false;
      },
      { maxHoldMs: 500 }
    );
    const shortWaiter = mutex.run(
      "host:long",
      async () => {
        if (longHolderActive) shortEnteredConcurrently = true;
      },
      { maxHoldMs: 30 }
    );

    await assert.rejects(shortWaiter, /Timed out waiting for isolate mutex|TimeoutError/);
    assert.equal(shortEnteredConcurrently, false);
    releaseLong();
    await longHolder;
  });

  it("IsolateSingleFlightCoordinator wakes all sibling followers on leader expiry", async () => {
    const coordinator = new IsolateSingleFlightCoordinator(30);
    void coordinator.run("hang", () => new Promise(() => {}));
    const f1 = coordinator.run("hang", async () => "never");
    const f2 = coordinator.run("hang", async () => "never");
    await Promise.all([
      assert.rejects(f1, /TimeoutError|timed out/),
      assert.rejects(f2, /TimeoutError|timed out/),
    ]);
    assert.equal(coordinator.size, 0);
  });

  it("stores zero functions or Promises inside shared coordinator maps across single-flight, deferred, and mutex", async () => {
    const assertPlainDataOnly = (value, seen = new Set()) => {
      if (value === null || typeof value !== "object") {
        assert.notEqual(typeof value, "function", "Coordinator state must not hold foreign resolve/reject/wake/subscriber callbacks");
        return;
      }
      assert.equal(value instanceof Promise, false, "Coordinator state must not hold Promise instances");
      if (seen.has(value)) return;
      seen.add(value);
      if (Array.isArray(value) || value instanceof Set) {
        for (const item of value) assertPlainDataOnly(item, seen);
        return;
      }
      if (value instanceof Map) {
        for (const entry of value.values()) assertPlainDataOnly(entry, seen);
        return;
      }
      for (const prop of Object.values(value)) assertPlainDataOnly(prop, seen);
    };

    const coordinator = new IsolateSingleFlightCoordinator(200);
    let releaseLeader;
    const leaderGate = new Promise((resolve) => {
      releaseLeader = resolve;
    });
    const p1 = coordinator.run("k", () => leaderGate);
    const p2 = coordinator.run("k", async () => "unused");
    assertPlainDataOnly(coordinator.entries);
    releaseLeader("done");
    assert.deepEqual(await Promise.all([p1, p2]), ["done", "done"]);

    const deferred = new IsolateDeferredCoordinator(200);
    const dLeader = deferred.acquireOrJoin("d");
    const dFollower = deferred.acquireOrJoin("d");
    assert.equal(dLeader.leader, true);
    assert.equal(dFollower.leader, false);
    const dWait = dFollower.wait();
    assertPlainDataOnly(deferred.entries);
    dLeader.handle.settle("ok");
    assert.equal(await dWait, "ok");

    const mutex = new IsolateKeyMutex(200);
    let releaseMutex;
    const mutexGate = new Promise((resolve) => {
      releaseMutex = resolve;
    });
    const m1 = mutex.run("m", () => mutexGate);
    const m2 = mutex.run("m", async () => "second");
    assertPlainDataOnly(mutex.locks);
    releaseMutex("first");
    assert.deepEqual(await Promise.all([m1, m2]), ["first", "second"]);
  });

  it("IsolateKeyMutex evicts canceled/dropped head waiters within deadHeadGraceMs without stranding the lock for maxHoldMs", async () => {
    const mutex = new IsolateKeyMutex(2_000, { deadHeadGraceMs: 25, pollIntervalMs: 3 });
    const events = [];

    let releaseHolder;
    const holderGate = new Promise((resolve) => {
      releaseHolder = resolve;
    });

    const holder = mutex.run("origin:import-queue.example", async () => {
      events.push("holder:start");
      await holderGate;
      events.push("holder:end");
    });

    // Simulate a queued Cloudflare request canceled externally without AbortSignal:
    // its waiter record sits at head of queue when released, never claiming ownership.
    const internalLocks = mutex.locks;
    const state = internalLocks.get("origin:import-queue.example");
    assert.ok(state, "Expected active mutex state while holder is running");
    state.waiters.push({
      maxHoldMs: 2_000,
      deadlineAtMs: Date.now() + 10_000,
      aborted: false,
      evicted: false,
    });

    const liveFollower = mutex.run("origin:import-queue.example", async () => {
      events.push("liveFollower:start");
      return "recovered-fast";
    });

    const startedAt = Date.now();
    releaseHolder();
    assert.equal(await liveFollower, "recovered-fast");
    await holder;
    const elapsedMs = Date.now() - startedAt;

    assert.deepEqual(events, ["holder:start", "holder:end", "liveFollower:start"]);
    assert.ok(
      elapsedMs < 500,
      `Expected recovery in ~25ms deadHeadGraceMs instead of 2000ms maxHoldMs lease stall (took ${elapsedMs}ms)`
    );
    assert.equal(internalLocks.size, 0);

    // Also verify a fresh caller arriving after deadHeadGraceMs evicts an idle dead head immediately.
    let releaseHolder2;
    const holder2Gate = new Promise((resolve) => {
      releaseHolder2 = resolve;
    });
    const holder2 = mutex.run("origin:orphan.example", () => holder2Gate);
    internalLocks.get("origin:orphan.example").waiters.push({
      maxHoldMs: 2_000,
      deadlineAtMs: Date.now() + 10_000,
      aborted: false,
      evicted: false,
    });
    releaseHolder2();
    await holder2;
    await new Promise((r) => setTimeout(r, 35));
    const startedAfter = Date.now();
    const freshCallerResult = await mutex.run("origin:orphan.example", async () => "immediate");
    assert.equal(freshCallerResult, "immediate");
    assert.ok(Date.now() - startedAfter < 250);
    assert.equal(internalLocks.size, 0);
  });
});
