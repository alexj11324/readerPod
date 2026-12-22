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

interface R2HTTPMetadata {
  contentType?: string;
  contentLanguage?: string;
  contentDisposition?: string;
  contentEncoding?: string;
  cacheControl?: string;
  cacheExpiry?: Date;
}

interface R2Conditional {
  etagMatches?: string;
  etagDoesNotMatch?: string;
  uploadedBefore?: Date;
  uploadedAfter?: Date;
  secondsGranularity?: boolean;
}

interface R2PutOptions {
  onlyIf?: R2Conditional | Headers;
  httpMetadata?: R2HTTPMetadata;
  customMetadata?: Record<string, string>;
}

interface R2ObjectBody extends R2Object {
  readonly uploaded: Date;
  readonly key: string;
  readonly size: number;
  readonly etag?: string;
  readonly httpEtag?: string;
  readonly body: ReadableStream | null;
  readonly httpMetadata?: R2HTTPMetadata;
  readonly customMetadata?: Record<string, string>;
  json<T = unknown>(): Promise<T>;
  text(): Promise<string>;
  arrayBuffer(): Promise<ArrayBuffer>;
}

interface R2Object {
  // Metadata also returned on an unmet conditional get. Keep optional
  // metadata optional for projections that don't return full object facts.
  readonly version?: string;
  readonly etag?: string;
  readonly httpEtag?: string;
  readonly size?: number;
  readonly range?: { offset?: number; length?: number; suffix?: number };
  customMetadata?: Record<string, string>;
  uploaded: Date;
  key: string;
}

interface R2Objects {
  objects: R2Object[];
  truncated: boolean;
  cursor?: string;
}

interface R2ListOptions {
  include?: ("customMetadata" | "httpMetadata")[];
  prefix?: string;
  limit?: number;
  cursor?: string;
}

interface R2Bucket {
  head(key: string): Promise<R2Object | null>;
  get(key: string): Promise<R2ObjectBody | null>;
  get(key: string, options: { onlyIf: R2Conditional | Headers }): Promise<R2ObjectBody | R2Object | null>;
  put(key: string, value: unknown, options?: R2PutOptions): Promise<unknown>;
  delete(keys: string | string[]): Promise<void>;
  list(options?: R2ListOptions): Promise<R2Objects>;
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

interface SqlStorageCursor<T = Record<string, unknown>> {
  toArray(): T[];
  one(): T;
  readonly rowsWritten?: number;
}

interface SqlStorage {
  exec<T = Record<string, unknown>>(query: string, ...bindings: unknown[]): SqlStorageCursor<T>;
}

interface DurableObjectStorage {
  readonly sql: SqlStorage;
  transactionSync?<T>(closure: () => T): T;
  get<T = unknown>(key: string): Promise<T | undefined>;
  put(key: string, value: unknown): Promise<void>;
  delete(key: string): Promise<boolean>;
}

interface DurableObjectState {
  readonly id: DurableObjectId;
  readonly storage: DurableObjectStorage;
  blockConcurrencyWhile<T>(callback: () => Promise<T>): Promise<T>;
  waitUntil(promise: Promise<unknown>): void;
}

interface EmailAttachment {
  filename: string;
  content: string | ArrayBuffer | ArrayBufferView;
  type: string;
  disposition?: "attachment" | "inline";
  contentId?: string;
}

interface EmailSendMessage {
  to: string | string[];
  from: string | { email: string; name?: string };
  subject: string;
  html?: string;
  text?: string;
  replyTo?: string | { email: string; name?: string };
  headers?: Record<string, string>;
  attachments?: EmailAttachment[];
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

  export class DurableObject<Env = unknown> {
    protected readonly ctx: DurableObjectState;
    protected readonly env: Env;
    constructor(ctx: DurableObjectState, env: Env);
  }
}
