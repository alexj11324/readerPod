import { isNonEssayDiscoverCandidate, isRecentAssessment, type DiscoverCatalogArticle } from "./discover";
import { JEV_ARTICLE_INTEL_VERSION, evaluateDiscoverArticleJevAnswers, matchesCatalogJevEvidence } from "./jev";
import { isAcceptedReading } from "./public-reading";

// A feed ranking (which may include personal affinity) is never a spending grant.
// Reproduce the decision using the same bounded evidence and deterministic rubric.
export async function qualifiesForPublication(item: DiscoverCatalogArticle): Promise<boolean> {
  if (!isAcceptedReading(item) || !isRecentAssessment(item) || !item.jev_answers ||
      item.jev_intel_version !== JEV_ARTICLE_INTEL_VERSION || isNonEssayDiscoverCandidate(item) ||
      !await matchesCatalogJevEvidence(item, item)) return false;
  const answers = item.jev_answers;
  for (const name of ["is_standalone_reading", "is_promotional_dominant", "is_seo_filler_or_repetitive",
    "has_substantive_information", "fits_canonical_topic"]) {
    const a = answers[name];
    if (a?.type !== "noul" || !Number.isFinite(a.noul) || a.noul < 0 || a.noul > 1) return false;
  }
  const depth = answers.substantive_depth_score;
  if (depth?.type !== "score" || !Number.isFinite(depth.score) || depth.score < 0 || depth.score > 3 ||
      answers.primary_topic?.type !== "choice" || answers.timeliness_type?.type !== "choice") return false;
  const value = evaluateDiscoverArticleJevAnswers(answers, { hasSummary: item.jev_evidence_level === "excerpt" });
  return value.triageAction === "pass" && value.contentFormat === item.jev_content_format &&
    value.standaloneProbability === item.jev_standalone_prob && value.compositeScore === item.jev_composite_score;
}

export async function qualifiesForRecovery(item: DiscoverCatalogArticle): Promise<boolean> {
  return (item.jev_standalone_prob ?? 0) >= 0.70 &&
    (item.jev_composite_score ?? 0) >= 0.75 && await qualifiesForPublication(item);
}
