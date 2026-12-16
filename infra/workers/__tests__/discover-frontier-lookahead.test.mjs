import {test} from "node:test";
import assert from "node:assert/strict";
import {
  advanceHomeFrontier, bindHomeFrontier, HOME_FRONTIER_START, homeFrontierOffered,
  offerHomeFrontierPosition, readHomeFrontier,
} from "../discover-home-frontier.ts";

test("a sparse primary cannot consume a looked-ahead placement or report end",()=>{
  const partial = [0,3,94,96,182,191].reduce(offerHomeFrontierPosition,0n);
  assert.deepEqual(advanceHomeFrontier(partial,192,96),{shift:0,offered:partial});
  const primary=(1n << 96n)-1n;
  const advanced=advanceHomeFrontier(partial|primary,192,96);
  assert.equal(advanced.shift,96);
  for(const index of [0,86,95]) assert(homeFrontierOffered(advanced.offered,index));
  assert(!homeFrontierOffered(advanced.offered,1));
  const fullTail=(1n << 145n)-1n;
  assert.deepEqual(advanceHomeFrontier(fullTail,145,96),{shift:145,offered:0n});
  assert.deepEqual(advanceHomeFrontier(fullTail&~(1n << 97n),145,96),
    {shift:96,offered:(fullTail&~(1n << 97n))>>96n});
});

test("same authenticated cursor protects the high offered bits, tail and exact owner scope",async()=>{
  const secret="signed-lookahead-owned-fixture";
  const start=readHomeFrontier(HOME_FRONTIER_START);
  const first=await bindHomeFrontier(start,secret,"authorized-owner-A");
  const marked=(1n << 191n) | (1n << 96n) | 1n;
  const tail=["c".repeat(32)];
  const issued=await first.next("a".repeat(64),marked,false,tail);
  const parsed=readHomeFrontier(issued);
  assert.equal(issued.split(".")[3].length,48);
  assert.equal(parsed.offered,marked);
  assert.deepEqual(parsed.precedingPublishers,tail);
  assert((await bindHomeFrontier(parsed,secret,"authorized-owner-A")));
  assert.equal(await bindHomeFrontier(parsed,secret,"authorized-owner-B"),null);
  assert.equal(await bindHomeFrontier({...parsed,offered:marked^(1n << 191n)},secret,"authorized-owner-A"),null);
  assert.equal(await bindHomeFrontier({...parsed,precedingPublishers:[]},secret,"authorized-owner-A"),null);
});

test("manual work in the same Home cursor has an owner-bound, bounded reclaim descriptor",async()=>{
  const secret="held-work-boundary-test";
  const scope="owner-scope-exact";
  const first=await bindHomeFrontier(readHomeFrontier(HOME_FRONTIER_START),secret,scope);
  const work={
    lease:"1234aaaa-f234-4321-8111-333312341234",revision:3,start:0,examinedThrough:5001,
    carry:[2,17],reclaim:{start:96,end:120,settled:"0".repeat(24)},
  };
  const next=await first.next("b".repeat(64),1n,false,["0".repeat(32)],work);
  assert(next.length<1100);
  const parsed=readHomeFrontier(next);
  assert.deepEqual(parsed.work,work);
  assert(await bindHomeFrontier(parsed,secret,scope));
  assert.equal(await bindHomeFrontier({...parsed,work:{...work,carry:[5,17]}},secret,scope),null);
  assert.equal(await bindHomeFrontier(parsed,secret,"another-owner-or-utc-day"),null);
  const ordinary=readHomeFrontier(await first.next("b".repeat(64),1n,false,["0".repeat(32)]));
  assert.equal(ordinary.work,null);
});
