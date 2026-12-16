// Dormant default: no scheduled smoke runs until an operator explicitly sets
// enabled=true with a single approved UTC slot (epoch ms) and cron expression.
// "cloudflare/debian-trixie" is Cloudflare's built-in managed system image for
// the durable_object scheduling policy; operators may override it if needed.
export const JOB = Object.freeze({
  enabled: false,
  slot: 0,
  cron: "",
  image: "cloudflare/debian-trixie",
});
