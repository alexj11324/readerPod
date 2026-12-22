import rawCatalog from "../../backend/apps/discovery/independent_blogs_catalog.json" with { type: "json" };
import type { DiscoverSourceDef } from "./discover";

export const INDEPENDENT_BLOGS_PROVENANCE = "live_rss_validated_2026-12-22" as const;

export interface IndependentBlogEntry {
  readonly slug: string;
  readonly name: string;
  readonly domain: string;
  readonly feed_url: string;
  readonly site_url: string;
  readonly language: string;
  readonly topics: readonly string[];
  readonly subtitle: string;
  readonly last_published_at: string | null;
  readonly discover_eligible: boolean;
}

export interface IndependentBlogsCatalog {
  readonly schema_version: number;
  readonly validation_provenance: string;
  readonly validated_at: string;
  readonly blogs: readonly IndependentBlogEntry[];
}

export const INDEPENDENT_BLOGS_CATALOG: IndependentBlogsCatalog = rawCatalog as IndependentBlogsCatalog;

const DISCOVER_TOPIC_TO_DIRECTORY_CATEGORY: Readonly<Record<string, string>> = {
  ai: "ai-tech",
  tech: "ai-tech",
  "software-engineering": "engineering",
  science: "science",
  business: "finance",
  startups: "finance",
  economics: "finance",
  design: "design",
  culture: "culture",
  philosophy: "culture",
  psychology: "science",
};

export function mapIndependentBlogTopicsToDirectoryCategories(topics: readonly string[]): string[] {
  const out: string[] = [];
  const seen = new Set<string>();
  for (const topic of topics) {
    const mapped = DISCOVER_TOPIC_TO_DIRECTORY_CATEGORY[topic] ?? topic;
    if (mapped && !seen.has(mapped)) {
      seen.add(mapped);
      out.push(mapped);
    }
  }
  return out;
}

export const INDEPENDENT_DISCOVER_SOURCES: readonly DiscoverSourceDef[] =
  INDEPENDENT_BLOGS_CATALOG.blogs
    .filter((blog) => blog.discover_eligible)
    .map((blog) => ({
      slug: blog.slug,
      name: blog.name,
      domain: blog.domain,
      feedUrl: blog.feed_url,
      topics: [...blog.topics],
      language: blog.language,
      kind: "publisher" as const,
      qualityWeight: 0.86,
      typicalReadMinutes: 7,
      adapter: "rss" as const,
      sourceCategory: "independent_blog" as const,
      isActive: true,
      dailyCandidateBudget: 2,
      validationProvenance: INDEPENDENT_BLOGS_PROVENANCE,
    }));
