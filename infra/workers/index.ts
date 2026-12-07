import { Container, getContainer } from "@cloudflare/containers";
import {
  handleIngestionQueue,
  RssIngestionWorkflow,
  type IngestionEnv,
  type IngestionQueueMessage,
} from "../workflows/rss-ingestion";

export interface Env extends IngestionEnv {
  DJANGO_BACKEND: DurableObjectNamespace<DjangoBackendContainer>;
  CLERK_ISSUER?: string;
  CLERK_JWKS_URL?: string;
  CLOUDFLARE_R2_BUCKET?: string;
  DATABASE_URL?: string;
  POSTHOG_PROJECT_TOKEN?: string;
  POSTHOG_HOST?: string;
  FISH_API_KEY?: string;
  MIMO_API_KEY?: string;
  CF_ACCOUNT_ID?: string;
  CF_AIG_GATEWAY_ID?: string;
  CF_AIG_TOKEN?: string;
}

export class DjangoBackendContainer extends Container<Env> {
  defaultPort = 8000;
  sleepAfter = "10m";

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    this.envVars = {
      CLERK_ISSUER: env.CLERK_ISSUER ?? "",
      CLERK_JWKS_URL: env.CLERK_JWKS_URL ?? "",
      CLOUDFLARE_R2_BUCKET: env.CLOUDFLARE_R2_BUCKET ?? "readerpod-content",
      ...(env.DATABASE_URL ? { DATABASE_URL: env.DATABASE_URL } : {}),
      ...(env.POSTHOG_PROJECT_TOKEN ? { POSTHOG_PROJECT_TOKEN: env.POSTHOG_PROJECT_TOKEN } : {}),
      ...(env.POSTHOG_HOST ? { POSTHOG_HOST: env.POSTHOG_HOST } : {}),
      ...(env.FISH_API_KEY ? { FISH_API_KEY: env.FISH_API_KEY } : {}),
      ...(env.MIMO_API_KEY ? { MIMO_API_KEY: env.MIMO_API_KEY } : {}),
      ...(env.CF_ACCOUNT_ID ? { CF_ACCOUNT_ID: env.CF_ACCOUNT_ID } : {}),
      ...(env.CF_AIG_GATEWAY_ID ? { CF_AIG_GATEWAY_ID: env.CF_AIG_GATEWAY_ID } : {}),
      ...(env.CF_AIG_TOKEN ? { CF_AIG_TOKEN: env.CF_AIG_TOKEN } : {}),
    };
  }
}

export { RssIngestionWorkflow };

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url);
    if (url.pathname === "/health") {
      return Response.json({
        status: "ok",
        gateway: "cloudflare-worker",
        container_backend: "enabled",
      });
    }
    // Route /v1/* and all backend paths to the Django Cloudflare Container
    const container = getContainer(env.DJANGO_BACKEND, "primary");
    return container.fetch(request);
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
