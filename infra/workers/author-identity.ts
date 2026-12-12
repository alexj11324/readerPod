export interface WikidataAuthorIdentity {
  qid: string;
  label: string;
  description: string | null;
  wikidataUrl: string;
  wikipediaUrl: string | null;
  officialWebsites: string[];
  xUsernames: string[];
  mediumUsernames: string[];
  substackHandles: string[];
  substackUserIds: string[];
  sameAs: string[];
  ambiguous: boolean;
}

const WIKIDATA_API_URL = "https://www.wikidata.org/w/api.php";
const WIKIDATA_TIMEOUT_MS = 4_000;
const WIKIDATA_USER_AGENT = "ReaderPod/1.0 (+https://getreaderpod.app)";


interface WikidataLanguageValue {
  value?: unknown;
}

interface WikidataSnak {
  datavalue?: {
    value?: unknown;
  };
}

interface WikidataClaim {
  rank?: unknown;
  mainsnak?: WikidataSnak;
  qualifiers?: Record<string, WikidataSnak[] | undefined>;
}

interface WikidataEntity {
  id?: unknown;
  labels?: Record<string, WikidataLanguageValue | undefined>;
  aliases?: Record<string, WikidataLanguageValue[] | undefined>;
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

function activeClaims(entity: WikidataEntity, property: string): WikidataClaim[] {
  const claims = entity?.claims?.[property];
  if (!Array.isArray(claims)) return [];
  return claims.filter((claim) => claim?.rank !== "deprecated");
}

function stringSnakValues(snaks: WikidataSnak[] | undefined): string[] {
  if (!Array.isArray(snaks)) return [];
  return snaks
    .map((snak) => snak?.datavalue?.value)
    .filter((value): value is string => typeof value === "string" && Boolean(value.trim()))
    .map((value) => value.trim());
}

function stringClaimValues(entity: WikidataEntity, property: string): string[] {
  return Array.from(new Set(
    activeClaims(entity, property).flatMap((claim) => stringSnakValues(claim.mainsnak ? [claim.mainsnak] : []))
  ));
}

function stringQualifierValues(claim: WikidataClaim, property: string): string[] {
  return stringSnakValues(claim.qualifiers?.[property]);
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
  if (typeof label === "string" && normalizeIdentityName(label) === normalizedTarget) return true;
  const aliases = entity?.aliases?.en;
  return Array.isArray(aliases) && aliases.some((alias) =>
    typeof alias?.value === "string" && normalizeIdentityName(alias.value) === normalizedTarget
  );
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
    props: "labels|aliases|descriptions|claims|sitelinks",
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
        mediumUsernames: [],
        substackHandles: [],
        substackUserIds: [],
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
  const mediumUsernames = stringClaimValues(entity, "P3899")
    .map((username) => username.replace(/^@+/, ""))
    .filter((username) => /^[A-Za-z0-9_.-]{1,80}$/i.test(username));
  const substackHandles = stringClaimValues(entity, "P13568")
    .map((username) => username.replace(/^@+/, ""))
    .filter((username) => /^[A-Za-z0-9_.-]{1,80}$/i.test(username));
  const substackUserIds = Array.from(new Set([
    ...stringClaimValues(entity, "P12007"),
    ...activeClaims(entity, "P13568").flatMap((claim) => stringQualifierValues(claim, "P12007")),
  ])).filter((userId) => /^\d{1,20}$/.test(userId));
  const wikidataUrl = `https://www.wikidata.org/wiki/${qid}`;
  const sameAs = Array.from(new Set([
    wikidataUrl,
    ...(wikipediaUrl ? [wikipediaUrl] : []),
    ...officialWebsites,
    ...xUsernames.map((username) => `https://x.com/${username}`),
    ...mediumUsernames.map((username) => `https://medium.com/@${username}`),
    ...substackHandles.map((username) => `https://substack.com/@${username}`),
    ...substackUserIds.map((userId) => `https://substack.com/profile/${userId}`),
  ]));

  return {
    qid,
    label,
    description,
    wikidataUrl,
    wikipediaUrl,
    officialWebsites,
    xUsernames,
    mediumUsernames,
    substackHandles,
    substackUserIds,
    sameAs,
    ambiguous: false,
  };
}
