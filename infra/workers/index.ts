export interface Env {
  CONTENT_BUCKET: R2Bucket;
  IMPORT_QUEUE: Queue;
  RSS_QUEUE: Queue;
  BACKEND_ORIGIN?: string;
}

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url);
    if (url.pathname === "/health") {
      return Response.json({ status: "ok", gateway: "cloudflare-worker" });
    }
    if (!env.BACKEND_ORIGIN) {
      return Response.json(
        { code: "backend_unconfigured", message: "BACKEND_ORIGIN binding not set" },
        { status: 503 }
      );
    }
    const target = new URL(url.pathname + url.search, env.BACKEND_ORIGIN);
    return fetch(new Request(target.toString(), request));
  },

  async scheduled(_controller: ScheduledController, env: Env): Promise<void> {
    await env.RSS_QUEUE.send({ kind: "poll_due_feeds", triggeredAt: new Date().toISOString() });
  },
};
