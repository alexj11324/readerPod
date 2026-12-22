import { getContainer } from "@cloudflare/containers";
import { isStagingEnvironment, type StagingIsolationEnv } from "./staging-r2-overlay";

export const DJANGO_PRIMARY_CONTAINER_INSTANCE = "primary" as const;
export const DJANGO_INTERACTIVE_POOL = ["primary", "replica-1", "replica-2"] as const;
export const DJANGO_AUTHOR_SYNC_CONTAINER_INSTANCE = "author-sync" as const;
export const DJANGO_AUTHOR_SYNC_FALLBACK_INSTANCE = "replica-1" as const;
export const DJANGO_ALL_CONTAINER_INSTANCES = [
  ...DJANGO_INTERACTIVE_POOL,
  DJANGO_AUTHOR_SYNC_CONTAINER_INSTANCE,
] as const;

const CAPACITY_ERROR_PATTERN =
  /max_instances|maximum number of running container instances|no container instance|capacity|too many instances|instance limit/i;

export function selectAuthorSyncContainerInstance(
  env?: Pick<StagingIsolationEnv, "READERPOD_ENVIRONMENT">
): string {
  // Staging configures `max_instances: 1` (`infra/wrangler.staging.jsonc`); keep all traffic pinned to "primary".
  if (env && isStagingEnvironment(env)) {
    return DJANGO_PRIMARY_CONTAINER_INSTANCE;
  }
  return DJANGO_AUTHOR_SYNC_CONTAINER_INSTANCE;
}

export function isContainerCapacityText(text: string): boolean {
  return CAPACITY_ERROR_PATTERN.test(text);
}

export function isContainerCapacityError(error: unknown): boolean {
  return error instanceof Error && isContainerCapacityText(error.message);
}

/**
 * `@cloudflare/containers` `Container.containerFetch()` catches container startup
 * failures (e.g. `max_instances` exceeded or `no container instance`) and returns
 * HTTP 500/503 instead of rejecting `fetch()`. Inspect only 500/503 responses.
 */
export async function isContainerCapacityResponse(response: Response): Promise<boolean> {
  if (response.status !== 500 && response.status !== 503) {
    return false;
  }
  const bodyText = await response.clone().text().catch(() => "");
  return isContainerCapacityText(bodyText);
}

export interface ContainerStubLike {
  fetch(request: Request): Promise<Response>;
}

export interface FetchDjangoWithCapacityFallbackOptions {
  primaryInstance: string;
  fallbackInstance: string | null;
  makeRequest: () => Request;
  getStub: (instanceName: string) => ContainerStubLike;
  allowNonCapacityGetFallback?: boolean;
  isTimeoutError?: (error: unknown) => boolean;
}

export async function fetchDjangoWithCapacityFallback({
  primaryInstance,
  fallbackInstance,
  makeRequest,
  getStub,
  allowNonCapacityGetFallback = false,
  isTimeoutError = () => false,
}: FetchDjangoWithCapacityFallbackOptions): Promise<Response> {
  const canFallback = Boolean(fallbackInstance && fallbackInstance !== primaryInstance);
  const firstRequest = makeRequest();
  const fallbackRequest = canFallback && !firstRequest.bodyUsed ? firstRequest.clone() : null;

  try {
    const response = await getStub(primaryInstance).fetch(firstRequest);
    if (canFallback && fallbackInstance && fallbackRequest && (await isContainerCapacityResponse(response))) {
      await response.body?.cancel().catch(() => {});
      return getStub(fallbackInstance).fetch(fallbackRequest);
    }
    return response;
  } catch (error) {
    if (!canFallback || !fallbackInstance || !fallbackRequest || isTimeoutError(error)) {
      throw error;
    }
    const method = fallbackRequest.method.toUpperCase();
    const isSafeMethod = method === "GET" || method === "HEAD";
    if ((allowNonCapacityGetFallback && isSafeMethod) || isContainerCapacityError(error)) {
      return getStub(fallbackInstance).fetch(fallbackRequest);
    }
    throw error;
  }
}

export function getDjangoContainerStub(
  binding: DurableObjectNamespace<unknown>,
  instanceName: string
): ContainerStubLike {
  return getContainer(binding as never, instanceName);
}
