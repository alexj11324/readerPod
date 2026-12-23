import { hostMatchesPublisher } from "./article-address";
import { isIndexedDomain } from "./publication-index";
import type { DiscoverSourceDef } from "./discover";

export const PUBLISHER_FEED_AUDIT = "publisher_rss_2026-12-12";

function publisher(
  slug: string,
  name: string,
  domain: string,
  feedUrl: string,
  topics: string[],
  options?: { isActive?: boolean },
): DiscoverSourceDef {
  return {
    slug, name, domain, feedUrl, topics,
    kind: "publisher",
    isActive: options?.isActive ?? true,
    adapter: "rss",
    sourceCategory: "traditional_media",
    qualityWeight: 0.90,
    typicalReadMinutes: 5,
    dailyCandidateBudget: 10,
    validationProvenance: PUBLISHER_FEED_AUDIT,
  };
}

// These feeds include syndicated RSS hosts. Validate the destination independently.
export const PUBLISHER_FEEDS: readonly DiscoverSourceDef[] = [
  publisher("fortune", "Fortune", "fortune.com", "https://fortune.com/feed/", ["business"]),
  publisher("forbes-innovation", "Forbes Innovation", "forbes.com", "https://www.forbes.com/innovation/feed/", ["business", "tech"]),
  publisher("business-insider", "Business Insider", "businessinsider.com", "https://www.businessinsider.com/rss", ["business"]),
  publisher("fast-company", "Fast Company", "fastcompany.com", "https://www.fastcompany.com/latest/rss", ["business", "tech"]),
  publisher("inc-magazine", "Inc.", "inc.com", "https://www.inc.com/rss/", ["business", "startups"]),
  publisher("marketwatch", "MarketWatch", "marketwatch.com", "https://feeds.content.dowjones.io/public/rss/mw_topstories", ["business", "economics"]),
  publisher("techcrunch", "TechCrunch", "techcrunch.com", "https://techcrunch.com/feed/", ["tech", "startups"]),
  publisher("venturebeat", "VentureBeat", "venturebeat.com", "https://venturebeat.com/feed/", ["tech"], { isActive: false }),
  publisher("scientific-american", "Scientific American", "scientificamerican.com", "https://www.scientificamerican.com/platform/syndication/rss/", ["science"]),
  publisher("new-scientist", "New Scientist", "newscientist.com", "https://www.newscientist.com/feed/home/", ["science"]),
  publisher("washington-post-business", "The Washington Post Business", "washingtonpost.com", "https://feeds.washingtonpost.com/rss/business", ["business"]),
  publisher("project-syndicate", "Project Syndicate", "project-syndicate.org", "https://www.project-syndicate.org/rss", ["world", "economics"]),
  publisher("axios", "Axios", "axios.com", "https://api.axios.com/feed/", ["news"]),
  publisher("time-magazine", "TIME", "time.com", "https://time.com/feed/", ["news"]),
  publisher("al-jazeera", "Al Jazeera", "aljazeera.com", "https://www.aljazeera.com/xml/rss/all.xml", ["world"]),
  publisher("nikkei-asia", "Nikkei Asia", "asia.nikkei.com", "https://asia.nikkei.com/rss/feed/nar", ["world", "business"]),
  publisher("scmp-news", "South China Morning Post", "scmp.com", "https://www.scmp.com/rss/91/feed", ["world"]),
  publisher("the-hindu-world", "The Hindu World", "thehindu.com", "https://www.thehindu.com/news/international/feeder/default.rss", ["world"]),
  publisher("nymag-intelligencer", "New York Magazine – Intelligencer", "nymag.com", "https://feeds.feedburner.com/nymag/intelligencer", ["politics"]),
  publisher("vanity-fair", "Vanity Fair", "vanityfair.com", "https://www.vanityfair.com/feed/rss", ["culture"]),
  publisher("new-republic", "The New Republic", "newrepublic.com", "https://newrepublic.com/rss.xml", ["politics"]),
  publisher("new-statesman", "New Statesman", "newstatesman.com", "https://www.newstatesman.com/feed", ["politics"]),
  publisher("bloomberg-tech", "Bloomberg Technology", "bloomberg.com", "https://feeds.bloomberg.com/technology/news.rss", ["tech", "business"]),
  publisher("bloomberg-economics", "Bloomberg Economics", "bloomberg.com", "https://feeds.bloomberg.com/economics/news.rss", ["economics"]),
  publisher("guardian-technology", "The Guardian Technology", "theguardian.com", "https://www.theguardian.com/technology/rss", ["tech"]),
  publisher("ft-technology", "Financial Times Technology", "ft.com", "https://www.ft.com/technology?format=rss", ["tech", "business"]),
  publisher("wsj-technology", "The Wall Street Journal Technology", "wsj.com", "https://feeds.content.dowjones.io/public/rss/RSSWSJD", ["tech"]),
  publisher("wsj-world", "The Wall Street Journal World", "wsj.com", "https://feeds.content.dowjones.io/public/rss/RSSWorldNews", ["world"]),
  publisher("wsj-markets", "The Wall Street Journal Markets", "wsj.com", "https://feeds.content.dowjones.io/public/rss/RSSMarketsMain", ["economics", "business"]),
  // Live-200 verified major outlets promoted from catalog_seed.py
  publisher("the-economist", "The Economist", "economist.com", "https://www.economist.com/finance-and-economics/rss.xml", ["economics", "business"]),
  publisher("the-information", "The Information", "theinformation.com", "https://www.theinformation.com/feed", ["business", "tech", "startups"]),
  publisher("bloomberg-markets", "Bloomberg Markets", "bloomberg.com", "https://feeds.bloomberg.com/markets/news.rss", ["business", "economics"]),
  publisher("nature", "Nature", "nature.com", "https://www.nature.com/nature.rss", ["science"]),
  publisher("ars-technica", "Ars Technica", "arstechnica.com", "https://feeds.arstechnica.com/arstechnica/index", ["tech", "science"]),
  publisher("the-verge", "The Verge", "theverge.com", "https://www.theverge.com/rss/index.xml", ["tech", "culture"]),
  publisher("stat-news", "STAT News", "statnews.com", "https://www.statnews.com/feed/", ["science", "business"]),
  publisher("smithsonian", "Smithsonian Magazine", "smithsonianmag.com", "https://www.smithsonianmag.com/rss/latest_articles/", ["science", "culture"]),
];

export function acceptPublisherEntry(
  url: string, domain: string, published: string | null, now: string, retainHistory = false,
): boolean {
  const host = new URL(url).hostname;
  if (!hostMatchesPublisher(host, domain)) return false;
  // Nikkei's RDF carries links and titles without dates. Keep those dates unknown.
  if (!published) return domain === "asia.nikkei.com";
  const age = Date.parse(now) - Date.parse(published);
  return age >= -3600_000 && (retainHistory || age <= 30 * 86400_000);
}

// Discovery can reuse cached bylines and branding. Never start optional paid
// enrichment for this cohort, including when a card is served after refresh.
const feedDomains = new Set(PUBLISHER_FEEDS.map(source => source.domain));
export function isFeedOnlyPublisher(domain: string): boolean {
  return isIndexedDomain(domain) || feedDomains.has(domain.replace(/^www\./, "").toLowerCase());
}
