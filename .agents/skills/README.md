# ReaderPod project skills

Project-local Codex skills live in [Codex’s documented project directory](https://developers.openai.com/api/reference/cli#use-the-cli-from-a-coding-agent). Open a new Codex thread in ReaderPod to discover them. Existing Spec Kit and platform engineering skills remain intact.

## Core infrastructure & engineering skills

| Skill | Pinned source | License |
| --- | --- | --- |
| `workers-best-practices` | [cloudflare/skills](https://github.com/cloudflare/skills/tree/8ebf273daf72906e3f9b2cef5ec3c3e3e3fe7d96/skills/workers-best-practices) | Apache-2.0 |
| `wrangler` | [cloudflare/skills](https://github.com/cloudflare/skills/tree/8ebf273daf72906e3f9b2cef5ec3c3e3e3fe7d96/skills/wrangler) | Apache-2.0 |
| `systematic-debugging` | [obra/superpowers](https://github.com/obra/superpowers/tree/522986dabe61efd8bee711a6ffe30df679cf6195/skills/systematic-debugging) | MIT |
| `django-patterns` | [affaan-m/ecc](https://github.com/affaan-m/ecc/tree/bf100d562a6643406a67a0ec3c63a6b68058112f/skills/django-patterns) | MIT |

## Copywriting, ASO, SEO, release notes & adversarial review skills

All user-facing ReaderPod copy tasks read [`.agents/product-marketing.md`](../product-marketing.md) as the single source of truth for product positioning, Free/Plus/Pro tiering, supported locales, and banned engineering terms.

| Skill | Scope | Notes / License |
| --- | --- | --- |
| `readerpod-appstore-copy` | ReaderPod App Store copy orchestrator (`whatsNew`, metadata, screenshots) | Project-local; enforces `.agents/product-marketing.md`, `stop-slop`, `adversarial-review`, and `asc localizations list` diff gate |
| `app-store-changelog` | Collect git changes since the last tag and draft user-facing App Store release notes | Includes executable `scripts/collect_release_changes.sh` |
| `app-store-screenshots` | Design and export programmatic iOS App Store marketing screenshots | Includes reference `mockup.png` |
| `aso` | Audit and optimize App Store & Google Play listings, metadata, visuals, and ratings | Version 2.1.2; includes `references/` and `evals/` |
| `copywriting` | Write or rewrite landing, pricing, and feature page copy without AI tells | Version 2.4.1; includes `references/` and `evals/` |
| `copy-editing` | Multi-pass editing, tightening, and proofreading of marketing copy | Version 2.2.5; includes `references/` and `evals/` |
| `ogilvy` | David Ogilvy direct-response positioning, headlines, and persuasive copy principles | MIT |
| `paywalls` | In-app paywall and upgrade-moment CRO and subscription experiment design | Version 2.1.5; includes `references/` and `evals/` |
| `stop-slop` | Eliminate predictable AI writing patterns and score prose (`>= 35/50` gate) | MIT ([hardikpandya/stop-slop](https://github.com/hardikpandya/stop-slop), v2.0.0) |
| `adversarial-review` | Skeptical pre-ship diff/copy review with independent refutation pass | Includes `workflow.js` reference |
| `ai-seo` | AI search / AEO / GEO visibility and agent-readiness auditing | Version 2.14.2; includes `references/`, `evals/`, and `scripts/check-ai-crawlers.mjs` |
| `seo-audit` | Full-site technical and on-page SEO audit and prioritized action plan | MIT ([AgriciDaniel/claude-seo](https://github.com/AgriciDaniel/claude-seo), v3.0.0) |
| `seo-geo` | AI Overviews and generative engine optimization (GEO) audit | MIT ([AgriciDaniel/claude-seo](https://github.com/AgriciDaniel/claude-seo), v3.0.0) |
| `seo-schema` | Schema.org JSON-LD detection, validation, and generation | MIT ([AgriciDaniel/claude-seo](https://github.com/AgriciDaniel/claude-seo), v3.0.0) |
| `seo-technical` | Technical SEO audit (crawlability, indexability, security, CWV, rendering) | MIT ([AgriciDaniel/claude-seo](https://github.com/AgriciDaniel/claude-seo), v3.0.0) |

## Usage & governance

The debugging skill’s two code examples are inert Markdown references, not installed commands; references were updated to match. Skill manifests retain upstream instructions. Licenses are included where provided upstream. Do not run upstream install scripts, initiate external feedback without authorization, or use examples as permission to modify infrastructure. ReaderPod’s [engineering instructions](../../AGENTS.md), normal test scope, and protected release rules remain authoritative. No hooks, plugin installers, dependencies, or CI changes are included.
