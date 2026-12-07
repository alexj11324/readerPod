# Local & CI Third-Party API Testing with Vercel `emulate`

ReaderPod uses [Vercel `emulate`](https://github.com/vercel-labs/emulate) (`emulate.dev`) as the standard local and CI API emulator for third-party OAuth, identity, and AI services.

Instead of brittle HTTP mocks or requiring live third-party credentials in tests, `emulate` runs real, stateful, protocol-compliant HTTP/OIDC/JWKS/AI servers on `127.0.0.1` so Django tests, iOS simulator runs, and offline CI jobs all exercise real network and JWT verification paths.

> **Governance note**: Per the [ReaderPod Constitution](../../.specify/memory/constitution.md), ReaderPod uses zero AWS services. Our repository config enables only `clerk`, `google`, `apple`, and `ai`. All credentials in `tools/emulate/emulate.config.yaml` are synthetic local-only fixtures.

---

## Layout

All `emulate` tooling is isolated under `tools/emulate/` so `backend/` and `ios/` remain clean:

- [`tools/emulate/package.json`](../../tools/emulate/package.json) — pins `emulate` (`^0.15.0`) and npm scripts
- [`tools/emulate/emulate.config.yaml`](../../tools/emulate/emulate.config.yaml) — ReaderPod seed fixtures (Clerk users/org/OAuth app, Google OAuth client, Apple OAuth client, deterministic AI rules)
- [`tools/emulate/emulate.sh`](../../tools/emulate/emulate.sh) — non-interactive `start`, `stop`, `status`, `env`, and `smoke` helper script

---

## Prerequisites

- Node.js 20+ (Node 24 recommended) and `npm`
- `curl` (for readiness checks and `smoke`)

Install once:

```bash
cd tools/emulate && npm ci --no-audit --no-fund
```

*(Running `tools/emulate/emulate.sh` will also auto-install dependencies if `tools/emulate/node_modules/` is missing.)*

---

## Quick Start

### 1. Run the non-interactive smoke test

Verifies that `clerk`, `google`, `apple`, and `ai` start cleanly on an isolated port (`4100`–`4103`), respond with valid OIDC/JWKS/models payloads, and shut down cleanly:

```bash
tools/emulate/emulate.sh smoke
```

### 2. Start in the foreground (local dev)

```bash
tools/emulate/emulate.sh start
```

### 3. Start/stop in the background (automated tests & CI)

```bash
tools/emulate/emulate.sh start --background
tools/emulate/emulate.sh status
# ... run pytest / integration tests ...
tools/emulate/emulate.sh stop
```

---

## Default Services & Verified Endpoints

When started with the default base port `4000` (`--service clerk,google,apple,ai`), `emulate` assigns sequential ports:

| Service | Default Base URL | Key Verified Endpoints | ReaderPod Usage |
| :--- | :--- | :--- | :--- |
| **Clerk** | `http://127.0.0.1:4000` | `/.well-known/openid-configuration`, `/v1/jwks`, `/oauth/authorize`, `/oauth/token`, `/oauth/userinfo` | Django `ClerkJWTAuth` JWKS verification (ADR 0003), user/session/org tests |
| **Google** | `http://127.0.0.1:4001` | `/.well-known/openid-configuration`, `/oauth2/v3/certs`, `/o/oauth2/v2/auth`, `/oauth2/token`, `/oauth2/v2/userinfo` | Google OAuth / OIDC login & token exchange tests |
| **Apple** | `http://127.0.0.1:4002` | `/auth/keys`, OAuth authorize & token exchange | Sign in with Apple OAuth & JWKS tests |
| **AI** | `http://127.0.0.1:4003` | `/v1/models`, `/v1/chat/completions`, `/v1/responses` | Deterministic local LLM / translation / Co-Reader tests via OpenAI-compatible SDK |

> **Important**: In `emulate@0.15.0`, Clerk's JWKS endpoint is `/v1/jwks` (advertised by `/.well-known/openid-configuration`), and its OIDC `issuer` claim defaults to `http://localhost:<port>` unless `--base-url` is explicitly overridden.

---

## Environment Variables for ReaderPod

Export all local emulator endpoints into your current shell in one command:

```bash
eval "$(tools/emulate/emulate.sh env)"
```

This sets:

```bash
export CLERK_ISSUER="http://localhost:4000"
export CLERK_JWKS_URL="http://127.0.0.1:4000/v1/jwks"
export CLERK_API_BASE_URL="http://127.0.0.1:4000"
export GOOGLE_OAUTH_BASE_URL="http://127.0.0.1:4001"
export GOOGLE_JWKS_URL="http://127.0.0.1:4001/oauth2/v3/certs"
export APPLE_OAUTH_BASE_URL="http://127.0.0.1:4002"
export APPLE_JWKS_URL="http://127.0.0.1:4002/auth/keys"
export CLOUDFLARE_AI_GATEWAY_COMPAT_URL="http://127.0.0.1:4003/v1"
export CLOUDFLARE_AI_GATEWAY_TOKEN="emulate-local-token"
```

### Running Django `pytest` against local `emulate`

```bash
tools/emulate/emulate.sh start --background
eval "$(tools/emulate/emulate.sh env)"
(cd backend && pytest)
tools/emulate/emulate.sh stop
```

---

## Seeded Test Fixtures

Defined in [`tools/emulate/emulate.config.yaml`](../../tools/emulate/emulate.config.yaml):

- **Clerk users**:
  - `reader@readerpod.test` (password: `readerpod_test_password`, `basic_member` of `readerpod-local`)
  - `admin@readerpod.test` (password: `readerpod_admin_password`, `admin` of `readerpod-local`)
- **Clerk OAuth app**: `clerk_readerpod_test_client` / `clerk_readerpod_test_secret`
- **Google OAuth user & client**: `reader@readerpod.test`, client `readerpod-local-client.apps.googleusercontent.com`
- **Apple OAuth user & client**: `reader@icloud.test`, client `com.readerpod.app` (`team_id: TESTTEAM01`)
- **AI models & rules**: `gpt-4o-mini`, `gemini-2.5-flash` with zero-latency deterministic rules for `translate`, `summarize`, and `hello` prompts.

To inspect requests or reset state during debugging, visit `/_emulate` on any running service port (for example, `http://127.0.0.1:4000/_emulate`).

---

## CI Integration Example

```yaml
- name: Install emulate
  working-directory: tools/emulate
  run: npm ci --no-audit --no-fund

- name: Verify emulate smoke check
  run: tools/emulate/emulate.sh smoke

- name: Run integration tests against local emulate
  run: |
    tools/emulate/emulate.sh start --background
    trap 'tools/emulate/emulate.sh stop' EXIT
    eval "$(tools/emulate/emulate.sh env)"
    cd backend && pytest
```
