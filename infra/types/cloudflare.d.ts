// Minimal Cloudflare Workers, Queues, R2, and Workflows ambient type definitions
// so `tsc --noEmit -p infra/tsconfig.json` validates strictly without requiring node_modules.

interface RequestInitCfProperties {
  cacheTtl?: number;
  cacheEverything?: boolean;
  cacheKey?: string;
  [key: string]: unknown;
}

interface RequestInit {
  cf?: RequestInitCfProperties;
}

interface R2Bucket {
  get(key: string): Promise<unknown>;
  put(key: string, value: unknown): Promise<unknown>;
  delete(keys: string | string[]): Promise<void>;
}

interface QueueSendOptions {
  contentType?: "json" | "text" | "bytes" | "v8";
  delaySeconds?: number;
}

interface Queue<Body = unknown> {
  send(message: Body, options?: QueueSendOptions): Promise<void>;
  sendBatch(
    messages: Iterable<{ body: Body; contentType?: QueueSendOptions["contentType"]; delaySeconds?: number }>,
    options?: { delaySeconds?: number }
  ): Promise<void>;
}

interface MessageRetryOptions {
  delaySeconds?: number;
}

interface Message<Body = unknown> {
  readonly id: string;
  readonly timestamp: Date;
  readonly body: Body;
  readonly attempts: number;
  ack(): void;
  retry(options?: MessageRetryOptions): void;
}

interface MessageBatch<Body = unknown> {
  readonly queue: string;
  readonly messages: ReadonlyArray<Message<Body>>;
  ackAll(): void;
  retryAll(options?: MessageRetryOptions): void;
}

interface ScheduledController {
  readonly cron: string;
  readonly scheduledTime: number;
  noRetry(): void;
}

interface ExecutionContext {
  waitUntil(promise: Promise<unknown>): void;
  passThroughOnException(): void;
}

interface DurableObjectId {
  toString(): string;
}

interface DurableObjectStub {
  fetch(input: RequestInfo | URL, init?: RequestInit): Promise<Response>;
}

interface DurableObjectNamespace<_T = unknown> {
  idFromName(name: string): DurableObjectId;
  get(id: DurableObjectId): DurableObjectStub;
}

interface DurableObjectState {
  readonly id: DurableObjectId;
  waitUntil(promise: Promise<unknown>): void;
}

interface EmailSendMessage {
  to: string | string[];
  from: string | { email: string; name?: string };
  subject: string;
  html?: string;
  text?: string;
  replyTo?: string | { email: string; name?: string };
  headers?: Record<string, string>;
}

interface SendEmail {
  send(message: EmailSendMessage): Promise<{ messageId?: string } | void>;
}

interface WorkflowInstanceStatus {
  status: "queued" | "running" | "paused" | "errored" | "terminated" | "complete" | "waiting" | "waitingForPause" | "unknown";
  error?: string;
  output?: unknown;
}

interface WorkflowInstance {
  readonly id: string;
  status(): Promise<WorkflowInstanceStatus>;
  pause(): Promise<void>;
  resume(): Promise<void>;
  terminate(): Promise<void>;
  restart(): Promise<void>;
}

interface WorkflowInstanceCreateOptions<Params = unknown> {
  id?: string;
  params?: Params;
}

interface Workflow<Params = unknown> {
  create(options?: WorkflowInstanceCreateOptions<Params>): Promise<WorkflowInstance>;
  get(id: string): Promise<WorkflowInstance>;
}

type WorkflowDuration = `${number} second${"" | "s"}` | `${number} minute${"" | "s"}` | `${number} hour${"" | "s"}` | number;

interface WorkflowStepConfig {
  retries?: {
    limit: number;
    delay: WorkflowDuration;
    backoff?: "constant" | "linear" | "exponential";
  };
  timeout?: WorkflowDuration;
}

interface WorkflowStep {
  do<T>(name: string, callback: () => Promise<T>): Promise<T>;
  do<T>(name: string, config: WorkflowStepConfig, callback: () => Promise<T>): Promise<T>;
  sleep(name: string, duration: WorkflowDuration): Promise<void>;
  sleepUntil(name: string, timestamp: Date | number): Promise<void>;
}

interface WorkflowEvent<Payload = unknown> {
  readonly payload: Readonly<Payload>;
  readonly timestamp: Date;
  readonly instanceId: string;
}

declare module "cloudflare:workers" {
  export type {
    WorkflowDuration,
    WorkflowEvent,
    WorkflowStep,
    WorkflowStepConfig,
  };

  export class WorkflowEntrypoint<Env = unknown, Params = unknown> {
    protected readonly ctx: ExecutionContext;
    protected readonly env: Env;
    constructor(ctx: ExecutionContext, env: Env);
    run(event: WorkflowEvent<Params>, step: WorkflowStep): Promise<unknown>;
  }
}
