# Verification plan: curated reading lists (#1092)

## Scope and evidence

Release target: the existing public marketing Worker, not ReaderPod's native app or authenticated library. Review the nine original public article URLs in [research](research.md), the canonical [contract](contracts/public-directory.md), and the [cross-artifact analysis](analysis-report.md). No new dependency, database, publisher import, paid service, App Store submission, analytics event or external posting. Public rendering has worst-case external I/O budget SQL 0, R2 0, Django 0, HTTP 0. A visitor clicking an original source is a normal navigation, not an automatic Worker fetch. The finite registry route family was reviewed as one unit; no time-boxed mitigation or temporary bypass is introduced.

## Reproducible local verification

| Requirement | Procedure | Observed evidence and status |
| --- | --- | --- |
| Whitelisted directory and source safety | `cd infra && node --import ./workers/__tests__/ts-loader.mjs --test workers/__tests__/seo-{meta,pages-en,pages-zh,reading-lists}.test.mjs workers/__tests__/ploy-proxy.test.mjs` | PASS on code revision `cb425c51b1bf56f14721e78c10bb07e74bc58c93`: 47/47, zero failures/skips. Includes actual GET/HEAD and 404 with no upstream, canonical/sitemap/llms/links, escaping, restricted HTTPS sources, trial/paid entitlement copy, and unchanged public paths. |
| Capacity | Same directory test; generate 30 synthetic records in memory only, never register them as public pages | PASS on `cb425c51`: tenfold registry check, unique paths, every list links to hub and save guide, fixture paths absent from real registry. No time threshold inferred from local runtime. |
| TypeScript | `cd infra && npm ci --no-audit --no-fund && npm run typecheck` | PASS on `cb425c51` using frozen installed dependencies. |
| Contract and telemetry | `bash scripts/contract-check.sh` (backend dependencies installed with `uv sync --locked`) | PASS on `cb425c51`: Django Ninja OpenAPI 3.1, 110 paths, Edge JSON contracts, four telemetry governance rules. |
| Governance | `bash scripts/adr-governance-check.sh`; `bash scripts/supply-chain-and-release-guard.sh`; `node scripts/test-gate-c-guards.mjs` | PASS on `cb425c51`; no new dependencies or Apple code. |
| Local visual rendering | Serve real `handlePloySiteProxy()` output on loopback only. Inspect four pages at 390px and 1440px in an isolated headless Chromium browser, blocking external requests. Check visible native App Store action, title, source links, non-clipped copy, trial eligibility and card counts. | PASS on `cb425c51`: eight actual renders, all HTTP 200, visible corrected copy/App Store link, zero page errors/horizontal overflow, hub four related cards and each list two. No native device change. Exact screenshots and raw browser receipt are retained for the independent reviewer. |
| Whole Worker suite | `cd infra && npm test` in suitable Linux environment with pinned dependencies; do not skip platform tests | **BLOCKED, not PASS.** Earlier code revision `a037f04` on Darwin: 2,194/2,195 passed, zero skips. The existing `cloudflare-sandbox-smoke.test.mjs` Linux-only real `/usr/bin/uname -s` fixture failed; it was not changed. Latest code revision `cb425c51` has no complete Linux receipt. Authorized cloud Linux workspace was at 100% capacity, and existing Mac Docker daemon was not running. Obtain a suitable authorized Linux runner and run the intact suite. |
| Independent review | Fresh reviewer checks `git status`, complete diff against official main, exact test evidence and screenshots, content/rights and capacity | **PENDING.** Earlier review caught inaccurate trial wording; it was corrected in `cb425c51`. Do not use that prior review as a final PASS. |
| Protected repository release | Coordinator-only push/PR after independent PASS and applicable preflight; required Spec Kit, SwiftLint, Backend and iOS Core/Build gates, then Mergify and automatic Backend CI | **NOT RUN.** No branch pushed, no PR or deployment. Confirm official merged exact version and actual public behavior separately after normal release. |

## Release acceptance and rollback

Before publication, require valid source-backed editorial records, non-overlapping pages, native workflow without overpromising plan rights, complete Linux Worker suite, independent PASS and all repository protected gates. After normal merge/deploy, verify actual hub and three list GET/HEAD responses, canonical, sitemap, llms, homepage links, legitimate unknown-directory 404 and parent public site flow. Missing production evidence is unverified, not success. On confirmed regression use the repository's authorized last-known-good deployment/rollback workflow; no direct production override, and no changes to user data. Do not issue extra Search Console submissions or off-site posts for this task.

## Evidence reuse boundary

A documentation-only amendment may reuse the above recorded source/test and rendering evidence only after verifying every `infra/workers/` production and test blob is byte-identical to `cb425c51`. Record the exact amended commit/tree and the governance recheck separately. New source changes require new applicable evidence. Do not mark the full Worker suite, fresh blind review, formal protected CI or live deployment complete before they actually occur.
