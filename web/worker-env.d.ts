/// <reference types="@cloudflare/workers-types" />

interface Env {
  ASSETS: Fetcher;
  API_GATEWAY: Fetcher;
  PUBLIC_APP_ORIGIN?: string;
}
