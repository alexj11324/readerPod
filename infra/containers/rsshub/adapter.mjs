import http from "node:http";
import zlib from "node:zlib";

const UPSTREAM_PORT = 1201;
const PUBLIC_PORT = 1200;
export const DEFAULT_UPSTREAM_WAIT_MS = 15_000;
const NYT_AUTHOR_ROUTE_RE = /^\/nytimes\/author\/([a-z0-9]+(?:-[a-z0-9]+)*)\/?(?:\?.*)?$/;

export const NYT_AUTHOR_RADAR_RULE = Object.freeze({
  title: "New York Times author",
  source: ["/by/:byline"],
  target: "/nytimes/author/:byline",
});

function proxyHeaders(headers, overrides = {}) {
  const forwarded = { ...headers, ...overrides };
  delete forwarded["x-rsshub-keep-warm"];
  forwarded.host = `127.0.0.1:${UPSTREAM_PORT}`;
  return forwarded;
}

function proxyToUpstream(req, res, onResponse, options = {}) {
  const bodyChunks = [];
  req.on("data", (chunk) => bodyChunks.push(chunk));
  req.on("error", () => {
    if (!res.headersSent) res.writeHead(400, { "content-type": "text/plain" });
    res.end("Bad request");
  });
  req.on("end", () => {
    const body = Buffer.concat(bodyChunks);
    const startedAt = Date.now();
    const maxWaitMs = options.upstreamWaitMs ?? DEFAULT_UPSTREAM_WAIT_MS;
    const retryDelayMs = options.upstreamRetryDelayMs ?? 250;

    const attempt = () => {
      const upstreamReq = http.request(
        {
          hostname: "127.0.0.1",
          port: UPSTREAM_PORT,
          method: req.method,
          path: req.url,
          headers: proxyHeaders(req.headers, options.headers || {}),
        },
        onResponse
      );
      upstreamReq.on("error", (error) => {
        const retryable =
          ["ECONNREFUSED", "ECONNRESET", "EPIPE"].includes(error?.code) &&
          Date.now() - startedAt + retryDelayMs <= maxWaitMs;
        if (retryable) {
          setTimeout(attempt, retryDelayMs).unref();
          return;
        }
        if (!res.headersSent) res.writeHead(502, { "content-type": "text/plain" });
        res.end("RSSHub upstream unavailable");
      });
      if (body.length > 0) upstreamReq.write(body);
      upstreamReq.end();
    };
    attempt();
  });
}

function appendRadarRule(list, rule) {
  const rules = Array.isArray(list) ? [...list] : [];
  const exists = rules.some(
    (item) =>
      Array.isArray(item?.source) &&
      item.target === rule.target &&
      item.source.join("|") === rule.source.join("|")
  );
  if (!exists) rules.push({ ...rule, source: [...rule.source] });
  return rules;
}

export function mergeExtensionRadarRules(payload) {
  if (!payload || typeof payload !== "object" || Array.isArray(payload)) return payload;
  const merged = { ...payload };
  const domainEntry =
    merged["nytimes.com"] && typeof merged["nytimes.com"] === "object" && !Array.isArray(merged["nytimes.com"])
      ? { ...merged["nytimes.com"] }
      : {};
  domainEntry.www = appendRadarRule(domainEntry.www, NYT_AUTHOR_RADAR_RULE);
  merged["nytimes.com"] = domainEntry;
  return merged;
}

function decodeUpstreamBody(body, contentEncoding) {
  const encoding = String(contentEncoding || "").toLowerCase();
  if (encoding.includes("gzip")) return zlib.gunzipSync(body);
  if (encoding.includes("br")) return zlib.brotliDecompressSync(body);
  if (encoding.includes("deflate")) return zlib.inflateSync(body);
  return body;
}

function handleRadarRules(req, res) {
  proxyToUpstream(
    req,
    res,
    (upstream) => {
      const chunks = [];
      upstream.on("data", (chunk) => chunks.push(chunk));
      upstream.on("end", () => {
        const body = Buffer.concat(chunks);
        const upstreamHeaders = { ...upstream.headers };
        const headers = { ...upstreamHeaders };
        delete headers["content-length"];
        delete headers["transfer-encoding"];
        delete headers["content-encoding"];
        const contentType = String(upstreamHeaders["content-type"] || "");
        if (upstream.statusCode === 200 && contentType.includes("application/json")) {
          try {
            const decoded = decodeUpstreamBody(body, upstreamHeaders["content-encoding"]);
            const merged = mergeExtensionRadarRules(JSON.parse(decoded.toString("utf8")));
            res.writeHead(200, { ...headers, "content-type": "application/json" });
            res.end(JSON.stringify(merged));
            return;
          } catch {
            // Fail open to exact upstream output if the extension merge cannot parse it.
          }
        }
        res.writeHead(upstream.statusCode || 502, upstreamHeaders);
        res.end(body);
      });
    },
    { headers: { "accept-encoding": "identity" } }
  );
}

async function handleNytAuthorFeed(req, res, slug) {
  const archiveUrl = `https://www.nytimes.com/by/${slug}`;
  const feedUrl = `https://www.nytimes.com/svc/collections/v1/publish/${archiveUrl}/rss.xml`;
  try {
    const upstream = await fetch(feedUrl, {
      redirect: "manual",
      headers: {
        "user-agent": "RSSHub/1.0 (+https://rsshub.app)",
        accept: "application/rss+xml, application/xml, text/xml;q=0.9, */*;q=0.1",
      },
    });
    const body = Buffer.from(await upstream.arrayBuffer());
    const headers = {
      "cache-control": upstream.headers.get("cache-control") || "no-cache",
      "content-type": upstream.headers.get("content-type") || "application/rss+xml; charset=utf-8",
    };
    res.writeHead(upstream.status, headers);
    res.end(body);
  } catch {
    res.writeHead(502, { "content-type": "text/plain" });
    res.end("NYT author feed unavailable");
  }
}

export function createRssHubAdapterServer() {
  return http.createServer((req, res) => {
    const pathname = (req.url || "/").split("?")[0];
    if (pathname === "/api/radar/rules") {
      handleRadarRules(req, res);
      return;
    }
    const nytMatch = NYT_AUTHOR_ROUTE_RE.exec(req.url || "");
    if (nytMatch) {
      void handleNytAuthorFeed(req, res, nytMatch[1]);
      return;
    }
    if (pathname.startsWith("/nytimes/author/")) {
      res.writeHead(404, { "content-type": "text/plain" });
      res.end("Invalid NYT author byline");
      return;
    }
    proxyToUpstream(req, res, (upstream) => {
      res.writeHead(upstream.statusCode || 502, upstream.headers);
      upstream.pipe(res);
    });
  });
}

export function startRssHubAdapter(port = PUBLIC_PORT) {
  const server = createRssHubAdapterServer();
  server.listen(port, "0.0.0.0");
  return server;
}
