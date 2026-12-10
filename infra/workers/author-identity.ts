export interface WikidataAuthorIdentity {
  qid: string;
  label: string;
  description: string | null;
  wikidataUrl: string;
  wikipediaUrl: string | null;
  officialWebsites: string[];
  xUsernames: string[];
  sameAs: string[];
  ambiguous: boolean;
}

const WIKIDATA_API_URL = "https://www.wikidata.org/w/api.php";
const WIKIDATA_TIMEOUT_MS = 4_000;
const WIKIDATA_USER_AGENT = "ReaderPod/1.0 (+https://getreaderpod.app)";


interface WikidataLanguageValue {
  value?: unknown;
}

interface WikidataClaim {
  mainsnak?: {
    datavalue?: {
      value?: unknown;
    };
  };
}

interface WikidataEntity {
  id?: unknown;
  labels?: Record<string, WikidataLanguageValue | undefined>;
  descriptions?: Record<string, WikidataLanguageValue | undefined>;
  sitelinks?: Record<string, { title?: unknown } | undefined>;
  claims?: Record<string, WikidataClaim[] | undefined>;
}

function objectRecord(value: unknown): Record<string, unknown> | null {
  return value && typeof value === "object" && !Array.isArray(value)
    ? value as Record<string, unknown>
    : null;
}

function normalizeIdentityName(value: string): string {
  return value
    .normalize("NFKD")
    .replace(/[\u0300-\u036f]/g, "")
    .toLowerCase()
    .replace(/[^\p{L}\p{N}]+/gu, " ")
    .trim();
}

function stringClaimValues(entity: WikidataEntity, property: string): string[] {
  const claims = entity?.claims?.[property];
  if (!Array.isArray(claims)) return [];
  const values: string[] = [];
  for (const claim of claims) {
    const value = claim?.mainsnak?.datavalue?.value;
    if (typeof value === "string" && value.trim()) values.push(value.trim());
  }
  return Array.from(new Set(values));
}

function isHumanEntity(entity: WikidataEntity): boolean {
  const claims = entity?.claims?.P31;
  if (!Array.isArray(claims)) return false;
  return claims.some((claim) => {
    const value = objectRecord(claim?.mainsnak?.datavalue?.value);
    return value?.id === "Q5";
  });
}

async function fetchWikidataJson(params: Record<string, string>): Promise<unknown> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), WIKIDATA_TIMEOUT_MS);
  try {
    const url = `${WIKIDATA_API_URL}?${new URLSearchParams({ format: "json", ...params }).toString()}`;
    const response = await fetch(url, {
      headers: {
        accept: "application/json",
        "user-agent": WIKIDATA_USER_AGENT,
      },
      signal: controller.signal,
    });
    if (!response.ok) return null;
    return await response.json();
  } catch {
    return null;
  } finally {
    clearTimeout(timer);
  }
}

function entityExactNameMatches(entity: WikidataEntity, normalizedTarget: string): boolean {
  const label = entity?.labels?.en?.value;
  return typeof label === "string" && normalizeIdentityName(label) === normalizedTarget;
}

export async function lookupWikidataAuthorIdentity(authorName: string): Promise<WikidataAuthorIdentity | null> {
  const cleanAuthor = authorName.trim();
  const normalizedTarget = normalizeIdentityName(cleanAuthor);
  if (!cleanAuthor || normalizedTarget.split(/\s+/).length < 2) return null;

  const search = await fetchWikidataJson({
    action: "wbsearchentities",
    search: cleanAuthor,
    language: "en",
    type: "item",
    limit: "5",
  });
  const searchRecord = objectRecord(search);
  const searchItems = Array.isArray(searchRecord?.search) ? searchRecord.search : [];
  const candidateIds = searchItems
    .map((item: unknown) => objectRecord(item)?.id)
    .filter((id: unknown): id is string => typeof id === "string" && /^Q\d+$/.test(id));
  if (candidateIds.length === 0) return null;

  const entitiesResponse = await fetchWikidataJson({
    action: "wbgetentities",
    ids: candidateIds.join("|"),
    props: "labels|descriptions|claims|sitelinks",
    languages: "en",
    sitefilter: "enwiki",
  });
  const entitiesRecord = objectRecord(entitiesResponse);
  const entities = objectRecord(entitiesRecord?.entities) as Record<string, WikidataEntity | undefined> | null;
  if (!entities) return null;

  const exactHumanEntities = candidateIds
    .map((id: string) => entities[id])
    .filter((entity: WikidataEntity | undefined): entity is WikidataEntity =>
      Boolean(entity && isHumanEntity(entity) && entityExactNameMatches(entity, normalizedTarget))
    );
  if (exactHumanEntities.length !== 1) {
    if (exactHumanEntities.length > 1) {
      return {
        qid: "",
        label: cleanAuthor,
        description: null,
        wikidataUrl: "",
        wikipediaUrl: null,
        officialWebsites: [],
        xUsernames: [],
        sameAs: [],
        ambiguous: true,
      };
    }
    return null;
  }

  const entity = exactHumanEntities[0];
  const qid = typeof entity.id === "string" ? entity.id : candidateIds[0];
  const labelValue = entity.labels?.en?.value;
  const descriptionValue = entity.descriptions?.en?.value;
  const label = typeof labelValue === "string" && labelValue.trim() ? labelValue : cleanAuthor;
  const description = typeof descriptionValue === "string" && descriptionValue.trim() ? descriptionValue : null;
  const wikipediaTitle = entity.sitelinks?.enwiki?.title;
  const wikipediaUrl = typeof wikipediaTitle === "string" && wikipediaTitle
    ? `https://en.wikipedia.org/wiki/${encodeURIComponent(wikipediaTitle.replace(/ /g, "_"))}`
    : null;
  const officialWebsites = stringClaimValues(entity, "P856").filter((url) => /^https?:\/\//i.test(url));
  const xUsernames = stringClaimValues(entity, "P2002")
    .map((username) => username.replace(/^@+/, ""))
    .filter((username) => /^[A-Za-z0-9_]{1,15}$/.test(username));
  const wikidataUrl = `https://www.wikidata.org/wiki/${qid}`;
  const sameAs = Array.from(new Set([
    wikidataUrl,
    ...(wikipediaUrl ? [wikipediaUrl] : []),
    ...officialWebsites,
    ...xUsernames.map((username) => `https://x.com/${username}`),
  ]));

  return {
    qid,
    label,
    description,
    wikidataUrl,
    wikipediaUrl,
    officialWebsites,
    xUsernames,
    sameAs,
    ambiguous: false,
  };
}
