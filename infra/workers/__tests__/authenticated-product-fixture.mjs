import assert from "node:assert/strict";

// Algorithm tests may attest their one synthetic existing owner explicitly.
// Return null for other paths so the test still checks the expected work.
export function existingOwnerReceipt(request, expectedAuthorization) {
  if (new URL(request.url).pathname !== "/v1/internal/accounts/product-session") return null;
  assert.equal(request.method, "GET");
  assert.equal(request.headers.get("Authorization"), expectedAuthorization);
  assert.equal(request.headers.get("X-ReaderPod-Api-User-Id"), null);
  assert.equal(request.headers.get("X-Worker-Secret"), null);
  return new Response(null, { status: 204, headers: { "Cache-Control": "private, no-store" } });
}
