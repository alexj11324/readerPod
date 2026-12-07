import {
  handleIngestionQueue,
  RssIngestionWorkflow,
  type IngestionEnv,
  type IngestionQueueMessage,
} from "../workflows/rss-ingestion";

export type Env = IngestionEnv;
export { RssIngestionWorkflow };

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

  async scheduled(controller: ScheduledController, env: Env): Promise<void> {
    const scheduledIso = new Date(controller.scheduledTime || Date.now()).toISOString();
    const bucket = scheduledIso.slice(0, 16);
    await env.RSS_QUEUE.send({
      kind: "poll_due_feeds",
      triggeredAt: scheduledIso,
      idempotencyKey: `cron-rss-due-${bucket}`,
    });
  },

  async queue(
    batch: MessageBatch<IngestionQueueMessage>,
    env: Env,
    ctx: ExecutionContext
  ): Promise<void> {
    await handleIngestionQueue(batch, env, ctx);
  },
};
