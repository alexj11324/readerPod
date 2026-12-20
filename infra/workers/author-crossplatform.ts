/**
 * Cross-platform author identity discovery (Issue #12 v1 scope).
 *
 * Closed-loop evidence chain, per the acceptance contract:
 *   author-owned About/bio employer claim -> publisher candidate normalization
 *   -> that publisher's archive adapter exact-byline corroboration -> evidence edge.
 *
 * Aggregation/social pages (Muck Rack, Threads) are candidate-only hints and NEVER
 * authoritative; the loop closes only through author-owned claims corroborated by
 * the publisher's own archive, or vice versa.
 */

export interface EmployerClaim {
  /** Normalized publication display name as claimed, e.g. "The Atlantic". */
  publication: string;
  /** The exact sentence fragment the claim was extracted from. */
  claimText: string;
  /** Whether the claim is current ("contributing writer at") or historical ("for 17 years"). */
  tense: "current" | "historical" | "unknown";
}

export interface PublisherCandidate {
  publication: string;
  domain: string;
  claim: EmployerClaim;
}

/**
 * Well-known publication name -> canonical domain. Deliberately small and explicit:
 * unknown publications resolve through deterministic domain-guess corroboration only
 * when the publisher archive confirms the byline — a wrong guess simply fails closed.
 */
const PUBLICATION_DOMAIN_MAP: Array<[RegExp, string]> = [
  [/\bthe atlantic\b|\batlantic\b/i, "theatlantic.com"],
  [/\bnew york times\b|\bnytimes\b|\bnyt\b/i, "nytimes.com"],
  [/\bthe new yorker\b|\bnew yorker\b/i, "newyorker.com"],
  [/\bvox\b/i, "vox.com"],
  [/\bthe verge\b/i, "theverge.com"],
  [/\bwired\b/i, "wired.com"],
  [/\bvanity fair\b/i, "vanityfair.com"],
  [/\bthe guardian\b|\bguardian\b/i, "theguardian.com"],
  [/\bbloomberg\b/i, "bloomberg.com"],
  [/\bwall street journal\b|\bwsj\b/i, "wsj.com"],
  [/\bwashington post\b|\bwapo\b/i, "washingtonpost.com"],
  [/\bfinancial times\b|\bft\b/i, "ft.com"],
  [/\bthe athletic\b|\bathletic\b/i, "theathletic.com"],
  [/\bslate\b/i, "slate.com"],
  [/\bthe ringer\b|\bringer\b/i, "theringer.com"],
  [/\brolling stone\b/i, "rollingstone.com"],
  [/\bgq\b/i, "gq.com"],
  [/\besquire\b/i, "esquire.com"],
  [/\bthe intercept\b/i, "theintercept.com"],
  [/\bpropublica\b/i, "propublica.org"],
  [/\bthe nation\b/i, "thenation.com"],
  [/\bnational review\b/i, "nationalreview.com"],
  [/\breason\b/i, "reason.com"],
  [/\bnoema\b/i, "noemamag.com"],
  [/\bforeign affairs\b/i, "foreignaffairs.com"],
  [/\bforeign policy\b/i, "foreignpolicy.com"],
  [/\bmit technology review\b|\btechnology review\b/i, "technologyreview.com"],
  [/\bars technica\b/i, "arstechnica.com"],
  [/\bpioneer press\b|\bst\. paul pioneer press\b/i, "twincities.com"],
];

const EMPLOYER_PATTERNS: Array<{ regex: RegExp; tense: EmployerClaim["tense"] }> = [
  { regex: /(?:senior\s+|staff\s+|chief\s+|contributing\s+)*(?:writer|writers|columnist|correspondent|editor|reporter|journalist|critic|contributor)\s+(?:at|for|with)\s+(?:the\s+)?([A-Z][A-Za-z0-9.'&\- ]{2,50})/g, tense: "unknown" },
  { regex: /(?:joined|joining)\s+(?:the\s+)?([A-Z][A-Za-z0-9.'&\- ]{2,50})\s+in\s+\d{4}/g, tense: "historical" },
  { regex: /(?:\d+\s+years?\s+(?:as\s+)?(?:a\s+)?(?:staff writer|writer|columnist|correspondent|editor)\s+at)\s+(?:the\s+)?([A-Z][A-Za-z0-9.'&\- ]{2,50})/gi, tense: "historical" },
  { regex: /(?:formerly|previously|was)\s+(?:a\s+)?(?:staff writer|writer|columnist|correspondent|editor)?\s*(?:at|for|with)\s+(?:the\s+)?([A-Z][A-Za-z0-9.'&\- ]{2,50})/gi, tense: "historical" },
  { regex: /(?:still\s+)?(?:a\s+)?contributing\s+(?:writer|editor)\s+(?:at|for|with)\s+(?:the\s+)?([A-Z][A-Za-z0-9.'&\- ]{2,50})/gi, tense: "current" },
  // Tenure phrases: "Over three years at Vox" / "five years at the Times" — word
  // numbers included, no role token required (tenure-at is itself employment evidence).
  { regex: /(?:over\s+|spent\s+|for\s+)?(?:\d+|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|several)\s+years?\s+at\s+(?:the\s+)?([A-Z][A-Za-z0-9.'&\- ]{2,50})/gi, tense: "unknown" },
  // Inverse order: "as a New York Times opinion writer" — publication precedes the role.
  { regex: /\bas\s+(?:a|an|the)\s+([A-Z][A-Za-z0-9.'&\- ]{2,50}?)\s+(?:opinion\s+|senior\s+|staff\s+|chief\s+|contributing\s+)*(?:writer|writers|columnist|correspondent|editor|reporter|journalist|critic)/g, tense: "unknown" },
];

/** Extract publication-employer claims from author-owned bio/about text. */
const MENTION_ONLY_CONTEXTS = /(?:bestseller|best seller|award|prize|pulitzer|bestselling|listed in|featured in|as seen in|reviewed by|praised by|blurbs?|according to|writes for the|opinions? expressed)/i;

export function extractEmployerClaims(bioText: string): EmployerClaim[] {
  const clean = (bioText || "").replace(/\s+/g, " ").trim();
  if (!clean) return [];
  const claims: EmployerClaim[] = [];
  const seen = new Set<string>();
  for (const { regex, tense } of EMPLOYER_PATTERNS) {
    regex.lastIndex = 0;
    let match: RegExpExecArray | null;
    while ((match = regex.exec(clean)) !== null) {
      const rawCapture = (match[1] || "")
        .trim()
        .replace(/\s+(?:from|since|in|between)\s+\d{4}.*$/i, "")
        .replace(/[.,;:'")\]]+$/, "")
        .trim();
      // Greedy capture bleeds into lowercase prose ("Vox covering politics"); publication
      // names are Title-Case token sequences, so cut at the first lowercase non-connector
      // word. "The New York Times" survives; "Vox covering politics" trims to "Vox".
      const titleTokens = rawCapture.split(/\s+/);
      const kept: string[] = [];
      const connectors = new Set(["the", "of", "and", "de", "van", "von", "la", "le"]);
      for (let ti = 0; ti < titleTokens.length; ti += 1) {
        const token = titleTokens[ti];
        if (/^[A-Z0-9]/.test(token)) {
          kept.push(token);
          continue;
        }
        if (connectors.has(token.toLowerCase()) && ti > 0 && ti + 1 < titleTokens.length && /^[A-Z]/.test(titleTokens[ti + 1])) {
          kept.push(token);
          continue;
        }
        break;
      }
      const rawPublication = kept.join(" ").replace(/[.,;:'")\]]+$/, "").trim();
      if (rawPublication.length < 2 || rawPublication.length > 50) continue;
      // Reject trailing clause bleed-through ("The Atlantic and then I").
      const publication = rawPublication.split(/\s+(?:and|where|which|since|but)\s+/i)[0].trim();
      if (publication.length < 2) continue;
      // mention ≠ employment: a publication surfacing only inside award/book/citation
      // context ("#1 New York Times bestseller") is not an employer claim. The role-token
      // patterns already require an explicit employment relation, but bestseller-style
      // phrases can drag role-shaped words into scope; guard the local context window.
      const contextWindow = clean.slice(Math.max(0, match.index - 80), match.index + match[0].length + 30);
      if (MENTION_ONLY_CONTEXTS.test(contextWindow) && !/(?:staff writer|columnist|correspondent|contributing writer|contributing editor|editor|reporter)\s+(?:at|for|with)/i.test(contextWindow)) {
        continue;
      }
      const key = publication.toLowerCase().replace(/^the\s+/, "");
      if (seen.has(key)) continue;
      // Generic role/filler words are never publications.
      if (/^(magazine|journal|press|times|post|herald|news|media|staff|team)$/.test(key)) continue;
      // Collapse prefix duplicates: "The Atlantic" and "Atlantic" are one publication.
      if ([...seen].some((existingKey) => existingKey === key || existingKey.endsWith(key) || key.endsWith(existingKey))) continue;
      seen.add(key);
      const start = Math.max(0, match.index - 40);
      const end = Math.min(clean.length, match.index + match[0].length + 40);
      // Tense refinement: the generic role pattern fires before/instead of the specific
      // ones, so re-derive tense from the local claim context. Former employment still
      // recalls the historical archive; current contributing roles recall the active one.
      let resolvedTense = tense;
      const localContext = clean.slice(Math.max(0, match.index - 60), match.index + match[0].length + 10);
      if (/\b(?:was|formerly|previously|spent|left)\b/i.test(localContext) || /\d+\s+years?\s+(?:as\s+)?(?:a\s+)?(?:staff writer|writer|columnist|correspondent)/i.test(localContext)) {
        resolvedTense = "historical";
      } else if (/\bstill\b/i.test(localContext) || /^contributing/i.test(match[0])) {
        resolvedTense = "current";
      }
      claims.push({
        publication,
        claimText: clean.slice(start, end).trim(),
        tense: resolvedTense,
      });
    }
  }
  return claims;
}

/** Normalize employer claims into publisher domain candidates. */
export function resolvePublisherCandidates(claims: EmployerClaim[]): PublisherCandidate[] {
  const candidates: PublisherCandidate[] = [];
  const seenDomains = new Set<string>();
  for (const claim of claims) {
    let matched = false;
    for (const [pattern, domain] of PUBLICATION_DOMAIN_MAP) {
      if (pattern.test(claim.publication)) {
        if (!seenDomains.has(domain)) {
          seenDomains.add(domain);
          candidates.push({ publication: claim.publication, domain, claim });
        }
        matched = true;
        break;
      }
    }
    if (matched) continue;
    // Unmapped publications must never silently disappear: an employer claim is positive
    // identity evidence, so emit a deterministic domain-guess candidate. The corroboration
    // probe either verifies the archive (recall opens) or produces an explicit incomplete
    // edge — both close the accounting, unlike a dropped claim.
    const slug = claim.publication
      .toLowerCase()
      .replace(/^the\s+/, "")
      .replace(/[^a-z0-9]+/g, "")
      .trim();
    if (slug.length < 3) continue;
    const guessedDomain = `${slug}.com`;
    if (!seenDomains.has(guessedDomain)) {
      seenDomains.add(guessedDomain);
      candidates.push({ publication: claim.publication, domain: guessedDomain, claim });
    }
  }
  return candidates;
}

export interface CrossPlatformEvidenceEdge {
  kind: "cross_platform_employer" | "social_bio" | "social_post_link";
  publication: string;
  publisher_domain: string;
  claim_text: string;
  claim_source: string;
  corroboration_url: string | null;
  corroborated: boolean;
  tense: EmployerClaim["tense"];
  verified_at: string;
  recall_work_count?: number;
  recall_exhausted?: boolean;
  recall_cursor?: string | null;
  recall_failure?: "none" | "transient" | "definitive" | string;
  /** Official total from the platform (e.g. X user_seed_tweet_count) when known. */
  recall_official_total?: number | null;
  x_user_id?: string | null;
  /** Retryable continuation state when the walk truncated instead of exhausting. */
  recall_incomplete_continuation?: string;
  /** Why corroboration/recall did not close: bot_blocked | archive_absent_or_adapter_unimplemented |
   *  transient_retry_pending. Persisted for honest incomplete accounting. */
  incomplete_cause?: string;
  disposition?: string;
  corroboration_failure_status?: number;
}

/**
 * Probe a publisher's author-archive surface for exact-byline corroboration.
 * Returns the corroborating archive URL when the publisher exposes an author
 * archive for this writer, else null. Fails closed — ambiguity means no edge.
 */
export async function corroboratePublisherArchive(
  candidate: PublisherCandidate,
  authorName: string,
  fetchImpl: typeof fetch = fetch,
  classification?: { failureStatus: number | null }
): Promise<string | null> {
  const normalizedTarget = authorName.normalize("NFC").trim().toLowerCase().replace(/\s+/g, " ");
  // A non-Latin name still has a usable archive path. Only the URL is
  // transliterated where possible. Match the complete name on the page.
  const slug = encodeURIComponent(normalizedTarget
    .normalize("NFKD")
    .replace(/[\u0300-\u036f]/g, "")
    .replace(/[.’']/g, "")
    .replace(/[^\p{L}\p{N}\p{M}]+/gu, "-")
    .replace(/^-+|-+$/g, ""));
  if (!slug) return null;
  // Candidate author-archive URL shapes by platform family. These are probe targets:
  // corroboration requires a 200 page that actually names the author as a writer there.
  const probes = [
    `https://www.${candidate.domain}/authors/${slug}`,
    `https://www.${candidate.domain}/author/${slug}`,
    `https://www.${candidate.domain}/by/${slug}`,
    `https://${candidate.domain}/authors/${slug}`,
    `https://${candidate.domain}/author/${slug}`,
    `https://${candidate.domain}/by/${slug}`,
    `https://www.${candidate.domain}/contributors/${slug}`,
  ];
  const nameChar = "[\\p{L}\\p{M}\\p{N}]";
  const exactName = `(?<!${nameChar})${normalizedTarget.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}(?!${nameChar})`;
  const roleEvidence = new RegExp(
    `(?:${exactName}[^.]{0,120}(?:staff writer|columnist|correspondent|contributing writer|contributing editor|author|writer))|(?:(?:staff writer|columnist|correspondent|contributing writer|contributing editor|articles? by|more from|written by)[^.]{0,120}${exactName})`,
    "iu"
  );
  for (const url of probes) {
    try {
      const resp = await fetchImpl(url, {
        headers: { "user-agent": "ReaderPod/1.0 (+https://readerpod.app)", accept: "text/html" },
        redirect: "follow",
      });
      if (!resp.ok) {
        if (classification) {
          // 403/401 outranks 404: bot-blocking means the archive may exist but is
          // unreachable; 404/410 is evidence of absence.
          if (resp.status === 403 || resp.status === 401 || classification.failureStatus === null) {
            classification.failureStatus = resp.status;
          }
        }
        continue;
      }
      const html = await resp.text();
      if (html.length > 2_000_000) continue;
      const text = html.normalize("NFC")
        .replace(/<script[\s\S]*?<\/script>/gi, " ")
        .replace(/<style[\s\S]*?<\/style>/gi, " ")
        .replace(/<[^>]+>/g, " ")
        .toLowerCase()
        .replace(/\s+/g, " ");
      // Positive corroboration: the author's full name appears near a writer-role marker,
      // and the page is an author archive (not a generic article mentioning them).
      const nameIdx = text.indexOf(normalizedTarget);
      if (nameIdx === -1) continue;
      const window = text.slice(Math.max(0, nameIdx - 300), nameIdx + 500);
      const isArchive = /author|archive|contributor|staff writer|columnist|correspondent|articles? by|more from/.test(window)
        || /\/(authors?|contributors?)\//.test(url);
      if (!isArchive) continue;
      // slug hit ≠ identity proof: the page must carry exact-name evidence in a writer-role
      // context (byline/archive listing), not merely share the slug. A namesake collision
      // page typically names the person only in non-role contexts or names someone else
      // in the role slot — fail closed in that case.
      if (!roleEvidence.test(text)) continue;
      // Negative guard: "no results", error pages, or search pages are not corroboration.
      if (/no results|page not found|404|nothing found/.test(text.slice(0, 2000))) continue;
      return url;
    } catch {
      continue;
    }
  }
  return null;
}
