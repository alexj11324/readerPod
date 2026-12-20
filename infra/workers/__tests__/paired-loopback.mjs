// For the paired Django test runner only. All publisher traffic is mocked.
import { Socket } from "node:net";

const localOrigins = [
  process.env.READERPOD_TEST_LOCAL_MANUAL_D,
  process.env.READERPOD_TEST_LOCAL_INDEXED_D,
].filter(Boolean);
if (localOrigins.length !== 1 || !/^http:\/\/127\.0\.0\.1:[0-9]+$/.test(localOrigins[0])) {
  throw new Error("The paired test needs exactly one loopback fixture");
}
const origin = new URL(localOrigins[0]);
const connect = Socket.prototype.connect;
Socket.prototype.connect = function (...args) {
  const options = Array.isArray(args[0]) ? args[0][0] : args[0];
  if (options?.host !== origin.hostname || String(options.port) !== origin.port) {
    throw new Error("Only the paired test server can receive a connection");
  }
  return connect.apply(this, args);
};
const request = globalThis.fetch;
globalThis.fetch = (input, init) => {
  const url = new URL(input instanceof Request ? input.url : input);
  if (url.origin !== origin.origin || url.pathname !== "/v1/discover/catalog/upsert-batch") {
    throw new Error("Only the paired API fixture can receive an HTTP request");
  }
  return request(input, { ...init, redirect: "error" });
};
