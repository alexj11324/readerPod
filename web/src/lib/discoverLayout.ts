import type { DiscoverCard } from '../types/api';

export interface PlannedDiscoverSection {
  leadHero: DiscoverCard | null;
  visualGrid: DiscoverCard[];
  editorialText: DiscoverCard[];
}

export function getDiscoverCardKey(card: DiscoverCard): string {
  return card.catalog_item_id || card.id || card.canonical_url;
}

export function isValidHttpImageUrl(raw?: string | null): raw is string {
  if (!raw) return false;
  const trimmed = raw.trim();
  if (!trimmed) return false;
  try {
    const parsed = new URL(trimmed);
    return parsed.protocol === 'https:' || parsed.protocol === 'http:';
  } catch {
    return false;
  }
}

export function hasValidCoverImage(
  card: DiscoverCard,
  failedCoverKeys?: ReadonlySet<string>,
): boolean {
  if (!isValidHttpImageUrl(card.cover_image_url)) return false;
  if (failedCoverKeys && failedCoverKeys.has(getDiscoverCardKey(card))) return false;
  return true;
}

export function getArtworkAspectRatio(card: DiscoverCard): number | null {
  if (
    typeof card.cover_image_aspect_ratio === 'number' &&
    Number.isFinite(card.cover_image_aspect_ratio) &&
    card.cover_image_aspect_ratio > 0.2 &&
    card.cover_image_aspect_ratio < 5
  ) {
    return card.cover_image_aspect_ratio;
  }
  if (
    typeof card.cover_image_width === 'number' &&
    typeof card.cover_image_height === 'number' &&
    card.cover_image_width > 0 &&
    card.cover_image_height > 0
  ) {
    const ratio = card.cover_image_width / card.cover_image_height;
    if (ratio > 0.2 && ratio < 5) return ratio;
  }
  return null;
}

export function isWideBannerArtwork(card: DiscoverCard): boolean {
  const ratio = getArtworkAspectRatio(card);
  return ratio !== null && ratio >= 1.75;
}

export function compactSourceLabel(card: DiscoverCard): string {
  const pub = (card.publisher_site_name || '').trim();
  if (pub) return pub;
  const source = (card.source_name || '').trim();
  if (source) return source;
  return (card.source_domain || '').replace(/^www\./, '').trim();
}

export function primaryAuthorLabel(card: DiscoverCard): string {
  const first = card.authors?.[0]?.name?.trim() || (card.author_name || '').trim();
  return first;
}

/**
 * Suppresses summaries that merely echo the opening words of the headline
 * (mirrors `DiscoverView.nonDuplicatedSummary` in ReaderPod iOS).
 */
export function nonDuplicatedSummary(summary: string | null | undefined, title: string): string {
  const cleanSummary = (summary || '').trim();
  if (!cleanSummary) return '';
  const normSummary = cleanSummary.toLowerCase().replace(/[^a-z0-9\u4e00-\u9fff]+/g, ' ').trim();
  const normTitle = (title || '').toLowerCase().replace(/[^a-z0-9\u4e00-\u9fff]+/g, ' ').trim();
  if (!normSummary || !normTitle) return cleanSummary;
  if (normSummary === normTitle) return '';
  if (normSummary.startsWith(normTitle) && normSummary.length - normTitle.length < 24) return '';
  return cleanSummary;
}

/**
 * Ports ReaderPod iOS `DiscoverAdaptiveLayoutPlanner` (`DiscoverCardViews.swift`)
 * to desktop magazine ergonomics:
 * - Promotes a Lead Wide Hero Feature at the top of `top_picks` from visual cards
 *   (preferring wide artwork among the top 3 visual candidates).
 * - Places remaining visual cards into a responsive 3-column magazine grid (no clipped
 *   horizontal carousel strip).
 * - Routes coverless cards (and any runtime `onError` failed covers) cleanly to full-width
 *   editorial text rows separated by 1px hairlines (ZERO empty placeholder boxes, NEVER dropped).
 */
export function planDiscoverSection(
  cards: DiscoverCard[],
  sectionKey: string,
  failedCoverKeys?: ReadonlySet<string>,
): PlannedDiscoverSection {
  if (!cards.length) {
    return { leadHero: null, visualGrid: [], editorialText: [] };
  }

  const visualRemaining: DiscoverCard[] = [];
  const editorialText: DiscoverCard[] = [];

  for (const card of cards) {
    if (hasValidCoverImage(card, failedCoverKeys)) {
      visualRemaining.push(card);
    } else {
      editorialText.push(card);
    }
  }

  let leadHero: DiscoverCard | null = null;
  if (sectionKey === 'top_picks' && visualRemaining.length > 0) {
    const candidateLimit = Math.min(3, visualRemaining.length);
    let leadIndex = 0;
    for (let i = 0; i < candidateLimit; i += 1) {
      if (isWideBannerArtwork(visualRemaining[i])) {
        leadIndex = i;
        break;
      }
    }
    [leadHero] = visualRemaining.splice(leadIndex, 1);
  }

  return {
    leadHero,
    visualGrid: visualRemaining,
    editorialText,
  };
}
