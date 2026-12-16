import assert from "node:assert/strict";

export function existingOwnerReceipt(request, authorization) {
  if (new URL(request.url).pathname !== "/v1/internal/accounts/product-session") return null;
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
