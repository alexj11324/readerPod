import { INDEX_AUDIT } from "./publication-index";
import { PUBLISHER_FEED_AUDIT } from "./publisher-feeds";
import { INDEPENDENT_BLOGS_PROVENANCE } from "./independent-blogs";
import type { DiscoverSourceDef } from "./discover";

export type DiscoverSourceEntranceType =
  | "article_hot_ranking"
  | "human_curation"
  | "publisher_feed"
  | "publication_discovery"
  | "plain_rss"
  | "podcast_chart";

export type DiscoverSourceAccessStatus =
  | "active_validated_free_public"
  | "active_legacy_unrevalidated"
  | "candidate_unverified"
  | "excluded_paid_or_membership"
  | "excluded_no_verified_public_entry";

export interface DiscoverSourceAccessAudit {
  slug: string;
  entrance_url: string;
  entrance_type: DiscoverSourceEntranceType;
  original_publisher_model: "direct_publisher" | "aggregator_links_to_originals" | "mixed";
  date_window: "current_feed" | "rolling_hot" | "historical_hot" | "evergreen_archive" | "weekly_or_periodic";
  public_fields: string[];
  observed_request_cost_usd: number;
  reuse_condition: string;
  status: DiscoverSourceAccessStatus;
  last_verified_at: string | null;
  failure_reason: string | null;
}

const VALIDATED_2026_12_10 = new Set([
  "aeon",
  "psyche",
  "quanta-magazine",
  "works-in-progress",
  "guardian-long-read",
  "nytimes-homepage",
  "bbc-news-top",
  "npr-top-news",
  "new-yorker-everything",
  "the-atlantic-all",
  "medium-topic-technology",
  "medium-topic-science",
  "medium-topic-culture",
  "simon-willison",
  "stratechery",
  "farnam-street",
  "noema",
  "mit-tech-review",
  "paul-graham",
  "asimov-press",
  "astral-codex-ten",
  "wired",
  "rootsofprogress",
  "lesswrong",
  "the-substack-post",
  "after-babel",
  "wait-but-why",
  "slate-star-codex",
  "marginal-revolution",
  "benedict-evans",
  "pragmatic-engineer",
  "interconnected",
  "lilian-weng",
  "julia-evans",
  "martin-fowler",
  "construction-physics",
  "nautilus",
  "asterisk",
  "kagi-small-web",
  "longreads",
  "arts-and-letters-daily",
  "techmeme",
  "mediagazer",
  "sunday-long-read",
  "lobsters",
  "hacker-news-top",
  "hacker-news-algolia-evergreen",
  "apple-podcasts-top-episodes",
  "xworkmind-overseas",
]);

function entranceTypeFor(source: DiscoverSourceDef): DiscoverSourceEntranceType {
  if (source.adapter === "publication_index") return "publication_discovery";
  if (source.adapter === "apple_podcasts_episodes") return "podcast_chart";
  if (source.adapter === "hn_api" || source.adapter === "hn_algolia" || source.adapter === "xworkmind_ranking") {
    return "article_hot_ranking";
  }
  if (source.kind === "publisher") return "publisher_feed";
  if (source.isLinkAggregator || source.kind === "curator") return "human_curation";
  return "plain_rss";
}

function publisherModelFor(source: DiscoverSourceDef): DiscoverSourceAccessAudit["original_publisher_model"] {
  if (source.isLinkAggregator) return "aggregator_links_to_originals";
  if (source.kind === "curator") return "mixed";
  return "direct_publisher";
}

function dateWindowFor(source: DiscoverSourceDef): DiscoverSourceAccessAudit["date_window"] {
  if (source.slug === "hacker-news-algolia-evergreen") return "historical_hot";
  if (source.slug.includes("sunday")) return "weekly_or_periodic";
  if (source.adapter === "hn_api" || source.adapter === "xworkmind_ranking") return "rolling_hot";
  return "current_feed";
}

export function buildDiscoverSourceAccessRegistry(
  sources: readonly DiscoverSourceDef[]
): DiscoverSourceAccessAudit[] {
  return sources.map((source) => {
    const publisherAudit = source.validationProvenance === PUBLISHER_FEED_AUDIT;
    const indexed = source.validationProvenance === INDEX_AUDIT;
    // Unlike runtime enrollment, audit history never upgrades an unvalidated
    // endpoint just because it shares a roster or publisher with a proven one.
    const checks = new Set([
      // Live-200 validated PUBLISHER_FEEDS (excluding HTTP 429 venturebeat and owner-held domains):
      "fortune", "forbes-innovation", "business-insider", "fast-company", "inc-magazine",
      "marketwatch", "techcrunch", "scientific-american", "new-scientist",
      "project-syndicate", "axios", "time-magazine", "al-jazeera", "nikkei-asia",
      "scmp-news", "the-hindu-world", "nymag-intelligencer", "vanity-fair",
      "new-republic", "new-statesman", "bloomberg-tech", "bloomberg-economics",
      "guardian-technology", "the-economist", "the-information", "bloomberg-markets",
      "nature", "ars-technica", "the-verge", "stat-news", "smithsonian",
      // Live-200 validated PUBLICATION_INDEXES:
      "index-reuters", "index-ap", "index-cnbc", "index-barrons", "index-cnn",
      "index-foreign-policy", "index-politico", "index-national-geographic",
      "index-caixin-global", "index-la-times", "index-globe-mail",
    ]);
    const independentValidated = source.validationProvenance === INDEPENDENT_BLOGS_PROVENANCE;
    const validated = ((indexed || publisherAudit) && checks.has(source.slug)) ||
      VALIDATED_2026_12_10.has(source.slug) ||
      source.validationProvenance === "feedsbar_signal500_ccby40_live_validated_2026-12-10" ||
      independentValidated;
    return {
      slug: source.slug,
      entrance_url: source.feedUrl,
      entrance_type: entranceTypeFor(source),
      original_publisher_model: publisherModelFor(source),
      date_window: dateWindowFor(source),
      public_fields: indexed ? ["canonical_url", "title", "curation_at", "discovery_source"] : [
        "canonical_url",
        "title",
        "author_or_curator_evidence",
        "published_at_when_present",
        "summary_or_excerpt",
        "cover_metadata_when_present",
        "discovery_source",
      ],
      observed_request_cost_usd: 0,
      reuse_condition:
        "Free public RSS/API/curation entrance; store links and necessary metadata only, respect robots/terms/access boundaries, no paywall bypass or paid auto-fallback.",
      status:
        source.isActive === false
          ? "candidate_unverified"
          : validated
            ? "active_validated_free_public"
            : "active_legacy_unrevalidated",
      last_verified_at: validated && source.isActive !== false ? independentValidated ? "2026-12-22" : (indexed ? "2026-12-13" : (publisherAudit ? "2026-12-12" : "2026-12-10")) : null,
      failure_reason:
        source.isActive === false
          ? "live entrance failed machine-readable sustainability validation; inactive pending replacement"
          : validated
            ? null
            : "pre-existing active source; requires scheduled revalidation evidence",
    };
  });
}

export const EXCLUDED_OR_UNVERIFIED_DISCOVER_ENTRANCES: readonly DiscoverSourceAccessAudit[] = [
  {
    slug: "the-electric-typewriter",
    entrance_url: "https://tetw.org/",
    entrance_type: "human_curation",
    original_publisher_model: "aggregator_links_to_originals",
    date_window: "evergreen_archive",
    public_fields: [],
    observed_request_cost_usd: 0,
    reuse_condition: "Candidate only; must prove sustainable machine-readable free entrance before activation.",
    status: "candidate_unverified",
    last_verified_at: "2026-12-10",
    failure_reason: "Observed entrance returns a browser challenge rather than a reliable public feed/API.",
  },
  {
    slug: "read-something-great",
    entrance_url: "https://www.readsomethinggreat.com/",
    entrance_type: "human_curation",
    original_publisher_model: "aggregator_links_to_originals",
    date_window: "evergreen_archive",
    public_fields: [],
    observed_request_cost_usd: 0,
    reuse_condition: "Candidate only; requires article-level link/date/dedup verification before activation.",
    status: "candidate_unverified",
    last_verified_at: null,
    failure_reason: "No reusable public feed/API verified yet.",
  },
  {
    slug: "scour-public-curation",
    entrance_url: "https://scour.ing/",
    entrance_type: "human_curation",
    original_publisher_model: "mixed",
    date_window: "current_feed",
    public_fields: [],
    observed_request_cost_usd: 0,
    reuse_condition: "Candidate only; private personalized feeds and paid services are excluded.",
    status: "candidate_unverified",
    last_verified_at: null,
    failure_reason: "No free reusable public article-level entrance verified yet.",
  },
  {
    slug: "substack-top-posts",
    entrance_url: "https://substack.com/globe",
    entrance_type: "article_hot_ranking",
    original_publisher_model: "mixed",
    date_window: "rolling_hot",
    public_fields: [],
    observed_request_cost_usd: 0,
    reuse_condition: "Only a verified free public article-level Top Posts entrance may be activated; publication revenue rankings are not article rankings.",
    status: "candidate_unverified",
    last_verified_at: null,
    failure_reason: "No stable free article-level public API/feed verified yet.",
  },
  {
    slug: "mediumapi",
    entrance_url: "https://mediumapi.com/",
    entrance_type: "article_hot_ranking",
    original_publisher_model: "mixed",
    date_window: "rolling_hot",
    public_fields: [],
    observed_request_cost_usd: 0,
    reuse_condition: "Excluded paid data service; no key acquisition or overage-prone free tier as a production dependency.",
    status: "excluded_paid_or_membership",
    last_verified_at: "2026-12-10",
    failure_reason: "Paid/overage-prone API prohibited by Issue #11.",
  },
  {
    slug: "letterstats",
    entrance_url: "https://letterstats.com/",
    entrance_type: "article_hot_ranking",
    original_publisher_model: "mixed",
    date_window: "rolling_hot",
    public_fields: [],
    observed_request_cost_usd: 0,
    reuse_condition: "Excluded paid Substack data service.",
    status: "excluded_paid_or_membership",
    last_verified_at: "2026-12-10",
    failure_reason: "Paid data service prohibited by Issue #11.",
  },
  {
    slug: "longreads-weekly-top-5",
    entrance_url: "https://longreads.com/",
    entrance_type: "human_curation",
    original_publisher_model: "aggregator_links_to_originals",
    date_window: "weekly_or_periodic",
    public_fields: [],
    observed_request_cost_usd: 0,
    reuse_condition: "Membership-only Weekly Top 5 is excluded; only public Picks/Editors' Picks remain active.",
    status: "excluded_paid_or_membership",
    last_verified_at: "2026-12-10",
    failure_reason: "Membership-only entrance prohibited by Issue #11.",
  },
  {
    slug: "xworkmind-paid-api",
    entrance_url: "https://xworkmind.com/",
    entrance_type: "article_hot_ranking",
    original_publisher_model: "aggregator_links_to_originals",
    date_window: "rolling_hot",
    public_fields: [],
    observed_request_cost_usd: 0,
    reuse_condition: "Only the existing free public web ranking may be used; paid REST/MCP/CLI interfaces are excluded.",
    status: "excluded_paid_or_membership",
    last_verified_at: "2026-12-10",
    failure_reason: "Paid API prohibited by Issue #11.",
  },
  {
    slug: "firecrawl-cloud-discovery",
    entrance_url: "https://api.firecrawl.dev/v2/search",
    entrance_type: "article_hot_ranking",
    original_publisher_model: "mixed",
    date_window: "rolling_hot",
    public_fields: [],
    observed_request_cost_usd: 0,
    reuse_condition: "Firecrawl Cloud is not a default Discover supply path; existing extraction fallback rules are governed separately and fail closed by cost gates.",
    status: "excluded_paid_or_membership",
    last_verified_at: "2026-12-10",
    failure_reason: "Default paid content discovery prohibited by Issue #11.",
  },
  {
    slug: "paid-search-apify-exa-alexandria",
    entrance_url: "https://exa.ai/",
    entrance_type: "article_hot_ranking",
    original_publisher_model: "mixed",
    date_window: "rolling_hot",
    public_fields: [],
    observed_request_cost_usd: 0,
    reuse_condition: "Excluded as default content discovery; no automatic purchase or free-tier overage path.",
    status: "excluded_paid_or_membership",
    last_verified_at: "2026-12-10",
    failure_reason: "Paid discovery/search services prohibited by Issue #11.",
  },
] as const;

export function buildCompleteDiscoverSourceAccessRegistry(
  sources: readonly DiscoverSourceDef[]
): DiscoverSourceAccessAudit[] {
  return [...buildDiscoverSourceAccessRegistry(sources), ...EXCLUDED_OR_UNVERIFIED_DISCOVER_ENTRANCES];
}
