import assert from "node:assert/strict";
import { setClerkJwtVerifierForTests, setContainerFetchForTests } from "../index.ts";

export function existingOwnerReceipt(request, authorization) {
  const path = new URL(request.url).pathname;
  if (path === "/v1/library/imports/origin-attempt") {
    assert.equal(request.method, "POST");
    assert.equal(request.headers.get("Authorization"), authorization);
    return Response.json({ attempt_id: "30de2230-6312-4702-ade7-eacf3f95561d" }, { status: 201 });
  }
  if (path !== "/v1/internal/accounts/product-session") return null;
  assert.equal(request.method, "GET");
  assert.equal(request.headers.get("Authorization"), authorization);
  assert.equal(request.headers.get("Cookie"), null);
  assert.equal(request.headers.get("X-ReaderPod-Product-Admission"), null);
  const artifact = request.headers.get("X-ReaderPod-Expected-Django-Artifact");
  return new Response(null, {status:204, headers:{
    "Cache-Control": "private, no-store",
    "X-ReaderPod-Product-Admission": "readerpod-existing-owner-v1",
    ...(artifact ? {"X-ReaderPod-Django-Artifact":artifact} : {}),
  }});
}

// Opt in from legacy handler tests which are not themselves auth tests. A
// signed stub admits only this fixture and only the actual private owner path.
export function useProductFixture(t, {
  token = "fixture.existing.reader",
  subject = "fixture-reader",
  backend = async request => assert.fail("Unexpected product-origin request: " + new URL(request.url).pathname),
} = {}) {
  const authorization = "Bearer " + token;
  setClerkJwtVerifierForTests(async candidate => ({ok:candidate === token,sub:subject}));
  setContainerFetchForTests(async request => existingOwnerReceipt(request,authorization) ?? backend(request));
  t.after(() => {setClerkJwtVerifierForTests(null);setContainerFetchForTests(null);});
  return {Authorization:authorization};
}

export function productFixtureRequest(request) {
  const headers = new Headers(request.headers);
  headers.set("Authorization","Bearer fixture.existing.reader");
  return new Request(request,{headers});
}
