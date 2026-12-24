import type { PlanQuote, StripePlan } from '../../checkout-contract';

export type PaidPlanTier = 'plus' | 'pro';
export type BillingInterval = 'monthly' | 'yearly';

export const PAID_TIERS: readonly PaidPlanTier[] = ['plus', 'pro'] as const;
export const BILLING_INTERVALS: readonly BillingInterval[] = ['monthly', 'yearly'] as const;

export const TIER_NAMES: Record<'free' | PaidPlanTier, string> = {
  free: 'Free',
  plus: 'Plus',
  pro: 'Pro',
};

export interface TierDefinition {
  tier: 'free' | PaidPlanTier;
  name: string;
  tagline: string;
  badge?: string;
  listLead?: string;
  highlights: readonly string[];
}

/**
 * Canonical ReaderPod tier definitions grounded in `.agents/product-marketing.md`,
 * `ios/Apps/ReaderPodApp/SharedUI/ProPaywallView.swift`, and `infra/workers/legal-pages.ts`.
 * Prices are NEVER stored here; they come exclusively from Stripe via `/billing/checkout`.
 */
export const TIER_DEFINITIONS: Record<'free' | PaidPlanTier, TierDefinition> = {
  free: {
    tier: 'free',
    name: 'Free',
    tagline: 'Collect articles, read offline, and highlight across devices.',
    highlights: [
      'Queue, offline reader & native DRM-free PDFs',
      'Highlights, notes & browser extension',
      'Up to 50 RSS feeds & Following (6h/12h sync)',
      '15 bilingual translations / month',
      '30 Folio AI queries / month',
      '5 MCP requests / day (OAuth)',
    ],
  },
  plus: {
    tier: 'plus',
    name: 'Plus',
    tagline: 'Daily reading with Discover, newsletters, and AI voices.',
    badge: 'Popular',
    listLead: 'Everything in Free, plus:',
    highlights: [
      'Unlimited Standard AI voices',
      'Discover editorial picks',
      'Newsletter forwarding & Gmail sync',
      'Up to 500 RSS feeds & Following (1h/2h sync)',
      '150 bilingual translations / month',
      '200 Folio AI queries / month',
      'Unlimited MCP access & podcast transcripts',
    ],
  },
  pro: {
    tier: 'pro',
    name: 'Pro',
    tagline: 'Highest limits and lifelike Frontier AI narration.',
    listLead: 'Everything in Plus, plus:',
    highlights: [
      '5 hours / month Frontier AI voices',
      'Automatic fallback to unlimited Standard voices',
      'Up to 2,000 RSS feeds & Following (1h/2h sync)',
      '500 bilingual translations / month',
      '600 Folio AI queries / month',
    ],
  },
};

export type ComparisonCell =
  | { kind: 'included' }
  | { kind: 'excluded' }
  | { kind: 'text'; value: string };

export interface ComparisonGroup {
  title: string;
  rows: ReadonlyArray<{
    feature: string;
    free: ComparisonCell;
    plus: ComparisonCell;
    pro: ComparisonCell;
  }>;
}

export const COMPARISON_GROUPS: readonly ComparisonGroup[] = [
  {
    title: 'Reading & Library',
    rows: [
      {
        feature: 'Queue, offline reader & DRM-free PDFs',
        free: { kind: 'included' },
        plus: { kind: 'included' },
        pro: { kind: 'included' },
      },
      {
        feature: 'Highlights, notes & browser extension',
        free: { kind: 'included' },
        plus: { kind: 'included' },
        pro: { kind: 'included' },
      },
      {
        feature: 'iPhone, iPad & Web library sync',
        free: { kind: 'included' },
        plus: { kind: 'included' },
        pro: { kind: 'included' },
      },
      {
        feature: 'Discover editorial picks',
        free: { kind: 'excluded' },
        plus: { kind: 'included' },
        pro: { kind: 'included' },
      },
    ],
  },
  {
    title: 'Feeds & Newsletters',
    rows: [
      {
        feature: 'RSS feeds & Following',
        free: { kind: 'text', value: 'Up to 50' },
        plus: { kind: 'text', value: 'Up to 500' },
        pro: { kind: 'text', value: 'Up to 2,000' },
      },
      {
        feature: 'Cloud feed sync interval',
        free: { kind: 'text', value: '6h / 12h' },
        plus: { kind: 'text', value: '1h / 2h' },
        pro: { kind: 'text', value: '1h / 2h' },
      },
      {
        feature: 'Newsletter forwarding & Gmail sync',
        free: { kind: 'excluded' },
        plus: { kind: 'included' },
        pro: { kind: 'included' },
      },
      {
        feature: 'Podcast & YouTube transcripts',
        free: { kind: 'excluded' },
        plus: { kind: 'included' },
        pro: { kind: 'included' },
      },
    ],
  },
  {
    title: 'Translation, Folio AI & Voices',
    rows: [
      {
        feature: 'Bilingual translations (unique articles)',
        free: { kind: 'text', value: '15 / mo' },
        plus: { kind: 'text', value: '150 / mo' },
        pro: { kind: 'text', value: '500 / mo' },
      },
      {
        feature: 'Folio AI reading assistant',
        free: { kind: 'text', value: '30 / mo' },
        plus: { kind: 'text', value: '200 / mo' },
        pro: { kind: 'text', value: '600 / mo' },
      },
      {
        feature: 'Standard AI voices',
        free: { kind: 'excluded' },
        plus: { kind: 'text', value: 'Unlimited' },
        pro: { kind: 'text', value: 'Unlimited' },
      },
      {
        feature: 'Frontier AI voices',
        free: { kind: 'excluded' },
        plus: { kind: 'excluded' },
        pro: { kind: 'text', value: '5h / mo + Standard' },
      },
    ],
  },
  {
    title: 'Integrations',
    rows: [
      {
        feature: 'MCP access (OAuth)',
        free: { kind: 'text', value: '5 / day' },
        plus: { kind: 'text', value: 'Unlimited' },
        pro: { kind: 'text', value: 'Unlimited' },
      },
    ],
  },
];

export const BILLING_FAQ: ReadonlyArray<{ question: string; answer: string }> = [
  {
    question: 'How does the 7-day complimentary trial work?',
    answer:
      'Eligible new ReaderPod accounts receive a silent 7-day trial automatically on sign-in. No payment card is required, and it stops automatically with no charge. Website checkout starts paid billing immediately through Stripe and Link.',
  },
  {
    question: 'How are tax, receipts, and refunds handled?',
    answer:
      'Stripe sells website subscriptions through Link as merchant of record, calculates applicable sales tax, VAT, or GST before you pay, and emails receipts and invoices. Refund and payment requests are handled by Link support.',
  },
  {
    question: 'How do I cancel or change my payment method?',
    answer:
      'Manage or cancel website subscriptions anytime in Link order management. App Store subscriptions are managed separately in Apple Account Subscriptions. Deleting your ReaderPod account does not cancel an active subscription.',
  },
  {
    question: 'Does one membership cover iPhone, iPad, and Web?',
    answer:
      'Yes. Sign in with the same ReaderPod account across iPhone, iPad, the web app, and the browser extension to keep your membership, library, and highlights in sync.',
  },
];

const usd = new Intl.NumberFormat('en-US', { style: 'currency', currency: 'USD' });

export function formatUsdCents(cents: number): string {
  return usd.format(cents / 100);
}

export function findQuote(plans: readonly PlanQuote[], plan: StripePlan): PlanQuote | undefined {
  return plans.find((item) => item.plan === plan);
}

/**
 * Compute whole-percent annual savings strictly from the authoritative server quotes.
 * Returns null if yearly does not discount relative to 12 monthly payments.
 */
export function computeAnnualSavingsPercent(
  plans: readonly PlanQuote[],
  tier: PaidPlanTier,
): number | null {
  const monthly = findQuote(plans, `${tier}-monthly`);
  const yearly = findQuote(plans, `${tier}-yearly`);
  if (!monthly || !yearly || monthly.amount <= 0) return null;
  const annualized = monthly.amount * 12;
  if (yearly.amount >= annualized) return null;
  const pct = Math.round(((annualized - yearly.amount) / annualized) * 100);
  return pct > 0 ? pct : null;
}

export function maxAnnualSavingsPercent(plans: readonly PlanQuote[]): number | null {
  let best = 0;
  for (const tier of PAID_TIERS) {
    const pct = computeAnnualSavingsPercent(plans, tier);
    if (pct !== null && pct > best) best = pct;
  }
  return best > 0 ? best : null;
}

export function formatPlanTitle(plan: StripePlan): string {
  const [tier, period] = plan.split('-') as [PaidPlanTier, BillingInterval];
  return `${TIER_NAMES[tier]} ${period === 'yearly' ? 'yearly' : 'monthly'}`;
}
