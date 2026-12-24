import { useCallback, useEffect, useRef, useState } from 'react';
import { Link, useSearchParams } from 'react-router-dom';
import {
  AlertCircle,
  ArrowLeft,
  ArrowRight,
  ArrowUpRight,
  Check,
  CheckCircle2,
  ChevronDown,
  Clock,
  CreditCard,
  Loader2,
  Lock,
  LogOut,
  Minus,
  RefreshCw,
} from 'lucide-react';
import {
  BILLING_PATHS,
  isQuoteRevision,
  isStripePlan,
  managedCheckoutUrl,
  membershipState,
  stripePlans,
  type BillingMode,
  type MembershipStatus,
  type MembershipTier,
  type PlanQuote,
  type StripePlan,
} from '../../checkout-contract';
import { BrandMark } from '../components/BrandMark';
import { CompactThemeToggle } from '../components/CompactThemeToggle';
import { useReaderPodAuth } from '../lib/auth';
import {
  BILLING_FAQ,
  BILLING_INTERVALS,
  COMPARISON_GROUPS,
  PAID_TIERS,
  TIER_DEFINITIONS,
  TIER_NAMES,
  computeAnnualSavingsPercent,
  findQuote,
  formatPlanTitle,
  formatUsdCents,
  maxAnnualSavingsPercent,
  type BillingInterval,
  type ComparisonCell,
  type PaidPlanTier,
} from '../lib/membershipCatalog';

const ERROR_MESSAGES: Record<string, string> = {
  checkout_unavailable: 'Website checkout is unavailable right now.',
  sign_in_required: 'Sign in again to continue.',
  existing_membership:
    'This account already has a paid membership. Manage it through the original store.',
  checkout_reconciliation_required:
    'We could not confirm the earlier checkout. Contact ReaderPod support before making another payment.',
  checkout_quote_locked:
    'An earlier checkout uses a different price. Wait for it to expire before checking out at the new price.',
  checkout_quote_changed: 'This price has changed. Refresh membership to check the current price.',
  checkout_in_progress:
    'An earlier checkout has not finished. Select the same plan to reopen it, or return after it expires.',
  membership_could_not_be_verified:
    'Could not confirm this account’s membership. Try again in a moment.',
};

const CONTROL_FOCUS =
  'focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-[var(--accent-link)]';

type View = { tier: MembershipTier; status: MembershipStatus; plans: PlanQuote[] };

function checkoutView(value: unknown): View | null {
  if (!membershipState(value)) return null;
  const plans = (value as { plans?: unknown }).plans;
  if (!Array.isArray(plans)) return null;
  if (value.tier !== 'free' && value.status !== 'expired') {
    return plans.length === 0 ? { ...value, plans } : null;
  }
  if (
    plans.length !== stripePlans.length ||
    !plans.every(
      (item) =>
        item &&
        isStripePlan(item.plan) &&
        item.currency === 'usd' &&
        Number.isSafeInteger(item.amount) &&
        item.amount > 0 &&
        isQuoteRevision(item.revision),
    ) ||
    new Set(plans.map((item) => item.plan)).size !== stripePlans.length
  ) {
    return null;
  }
  return { ...value, plans };
}

function attemptStorageKey(mode: BillingMode, userId?: string): string | null {
  return userId ? `readerpod.checkoutAttempt.${mode}.${userId}` : null;
}

function readAttemptHint(mode: BillingMode, userId?: string): StripePlan | null {
  if (typeof window === 'undefined') return null;
  const key = attemptStorageKey(mode, userId);
  if (!key) return null;
  try {
    const raw = sessionStorage.getItem(key);
    return isStripePlan(raw) ? raw : null;
  } catch {
    return null;
  }
}

function writeAttemptHint(mode: BillingMode, userId: string | undefined, plan: StripePlan | null) {
  if (typeof window === 'undefined') return;
  const key = attemptStorageKey(mode, userId);
  if (!key) return;
  try {
    if (plan) sessionStorage.setItem(key, plan);
    else sessionStorage.removeItem(key);
  } catch {
    // ignore storage restrictions
  }
}

function renderComparisonCell(cell: ComparisonCell, tier: 'free' | PaidPlanTier) {
  if (cell.kind === 'included') {
    return (
      <span className="inline-flex items-center justify-center text-[var(--accent-link)]">
        <Check className="h-4 w-4 stroke-[2.25]" aria-label={`Included in ${TIER_NAMES[tier]}`} />
      </span>
    );
  }
  if (cell.kind === 'excluded') {
    return (
      <span className="inline-flex items-center justify-center text-[var(--text-faint)]">
        <Minus className="h-4 w-4" aria-label={`Not included in ${TIER_NAMES[tier]}`} />
      </span>
    );
  }
  return (
    <span className="text-[12px] font-medium text-[var(--text-primary)] tabular-nums sm:text-[13px]">
      {cell.value}
    </span>
  );
}

const browserNavigate = (url: string) => window.location.assign(url);

export function MembershipPage({
  mode,
  navigate = browserNavigate,
}: {
  mode: BillingMode;
  navigate?: (url: string) => void;
}) {
  const { getToken, user, signOut } = useReaderPodAuth();
  const [params] = useSearchParams();
  const returned = params.get('result');

  const [pending, setPending] = useState(false);
  const [loading, setLoading] = useState(true);
  const [switchingAccount, setSwitchingAccount] = useState(false);
  const [errorCode, setErrorCode] = useState<string>('');
  const [message, setMessage] = useState('');
  const [selectedTier, setSelectedTier] = useState<PaidPlanTier>('plus');
  const [period, setPeriod] = useState<BillingInterval>('yearly');
  const [view, setView] = useState<View | null>(null);
  const [lastAttemptedPlan, setLastAttemptedPlan] = useState<StripePlan | null>(() =>
    readAttemptHint(mode, user?.id),
  );

  const plan: StripePlan = `${selectedTier}-${period}`;
  const busy = useRef(false);
  const checkoutSummaryRef = useRef<HTMLDivElement | null>(null);
  const path = BILLING_PATHS[mode];

  const load = useCallback(
    async (signal: AbortSignal) => {
      setLoading(true);
      setErrorCode('');
      setMessage('');
      setView(null);
      try {
        const token = await getToken();
        if (signal.aborted) return;
        if (!token) {
          setErrorCode('sign_in_required');
          setMessage(ERROR_MESSAGES.sign_in_required);
          return;
        }
        const response = await fetch(path, {
          headers: { Authorization: 'Bearer ' + token },
          cache: 'no-store',
          redirect: 'error',
          signal,
        });
        const payload = (await response.json()) as { code?: string };
        if (signal.aborted) return;
        const current = response.ok ? checkoutView(payload) : null;
        if (current) {
          setView(current);
          if (current.tier !== 'free' && current.status !== 'expired') {
            writeAttemptHint(mode, user?.id, null);
            setLastAttemptedPlan(null);
          }
        } else {
          const code = payload.code ?? 'checkout_unavailable';
          setErrorCode(code);
          setMessage(ERROR_MESSAGES[code] ?? ERROR_MESSAGES.checkout_unavailable);
        }
      } catch {
        if (!signal.aborted) {
          setErrorCode('membership_could_not_be_verified');
          setMessage(ERROR_MESSAGES.membership_could_not_be_verified);
        }
      } finally {
        if (!signal.aborted) setLoading(false);
      }
    },
    [getToken, mode, path, user?.id],
  );

  const refresh = useRef<AbortController | null>(null);
  const reload = useCallback(() => {
    refresh.current?.abort();
    const controller = new AbortController();
    refresh.current = controller;
    void load(controller.signal);
  }, [load]);

  const checkout = useRef<AbortController | null>(null);
  const buyer = useRef(user?.id);
  buyer.current = user?.id;

  useEffect(() => {
    setLastAttemptedPlan(readAttemptHint(mode, user?.id));
    reload();
    return () => {
      refresh.current?.abort();
      checkout.current?.abort();
    };
  }, [mode, reload, user?.id]);

  async function openCheckout(targetPlan: StripePlan = plan) {
    const quote = view?.plans.find((item) => item.plan === targetPlan);
    if (busy.current || !quote) return;
    busy.current = true;
    setPending(true);
    setErrorCode('');
    setMessage('');
    const requestedBuyer = user?.id;
    const controller = new AbortController();
    checkout.current = controller;
    try {
      const token = await getToken();
      if (controller.signal.aborted) return;
      if (!token || buyer.current !== requestedBuyer) {
        setErrorCode('sign_in_required');
        setMessage(ERROR_MESSAGES.sign_in_required);
        return;
      }
      const response = await fetch(path, {
        method: 'POST',
        headers: {
          Authorization: 'Bearer ' + token,
          'X-ReaderPod-Checkout-Plan': targetPlan,
          'X-ReaderPod-Checkout-Quote': quote.revision,
        },
        cache: 'no-store',
        redirect: 'error',
        signal: controller.signal,
      });
      const payload = (await response.json()) as { id?: unknown; url?: unknown; code?: string };
      if (controller.signal.aborted || buyer.current !== requestedBuyer) return;
      if (!response.ok) {
        const code = payload.code ?? 'checkout_unavailable';
        setErrorCode(code);
        setMessage(ERROR_MESSAGES[code] ?? ERROR_MESSAGES.checkout_unavailable);
        return;
      }
      const url = managedCheckoutUrl(payload.url, payload.id, mode);
      if (!url) throw new Error('Unexpected checkout destination');
      writeAttemptHint(mode, requestedBuyer, targetPlan);
      setLastAttemptedPlan(targetPlan);
      navigate(url);
    } catch {
      if (!controller.signal.aborted) {
        setErrorCode('membership_could_not_be_verified');
        setMessage(ERROR_MESSAGES.membership_could_not_be_verified);
      }
    } finally {
      busy.current = false;
      setPending(false);
    }
  }

  async function handleSwitchAccount() {
    if (pending || switchingAccount || typeof signOut !== 'function') return;
    setSwitchingAccount(true);
    try {
      await signOut();
    } catch {
      setSwitchingAccount(false);
    }
  }

  function handleSelectTierCard(tier: PaidPlanTier, focusSummary = false) {
    setSelectedTier(tier);
    if (focusSummary && checkoutSummaryRef.current && typeof checkoutSummaryRef.current.scrollIntoView === 'function') {
      checkoutSummaryRef.current.scrollIntoView({ behavior: 'smooth', block: 'nearest' });
    }
  }

  const offers = view?.plans ?? [];
  const hasPaidMembership = Boolean(view && view.tier !== 'free' && view.status !== 'expired');
  const activeTier: 'free' | PaidPlanTier =
    view && view.status !== 'expired' && (view.tier === 'plus' || view.tier === 'pro')
      ? view.tier
      : 'free';

  const statusText = loading
    ? 'Checking membership…'
    : view
      ? `Current membership: ${TIER_NAMES[activeTier]}`
      : 'Membership not verified';

  const selectedQuote = findQuote(offers, plan);
  const selectedSavingsPct = computeAnnualSavingsPercent(offers, selectedTier);
  const maxSavingsPct = maxAnnualSavingsPercent(offers);
  const intervalLabel = period === 'monthly' ? 'month' : 'year';
  const accountLabel = (user?.email || user?.fullName || '').trim();
  const accountInitial = (
    Array.from(user?.initials?.trim() || '')[0] ||
    Array.from(accountLabel)[0] ||
    'R'
  ).toUpperCase();

  const canReopenAttempt =
    errorCode === 'checkout_in_progress' &&
    lastAttemptedPlan !== null &&
    lastAttemptedPlan !== plan &&
    Boolean(findQuote(offers, lastAttemptedPlan));

  return (
    <div className="min-h-dvh bg-[var(--bg-canvas)] text-[var(--text-primary)]">
      {/* Top Navigation Bar */}
      <header className="sticky top-0 z-30 border-b border-[var(--border-hairline)] bg-[var(--bg-topbar)] backdrop-blur-md">
        <div className="mx-auto flex h-14 max-w-[1060px] items-center justify-between gap-3 px-4 sm:px-8">
          <div className="flex min-w-0 items-center gap-2.5">
            <Link
              to="/queue"
              className={`shrink-0 rounded-lg py-0.5 ${CONTROL_FOCUS}`}
              aria-label="ReaderPod library"
            >
              <BrandMark />
            </Link>
            {mode === 'sandbox' && (
              <span className="inline-flex shrink-0 items-center rounded-full border border-[var(--status-warning-border)] bg-[var(--status-warning-bg)] px-2 py-0.5 text-[11px] font-semibold tracking-wide text-[var(--status-warning-fg)] sm:px-2.5">
                Sandbox
                <span className="hidden lg:inline">&nbsp;· No real payment</span>
              </span>
            )}
          </div>

          <div className="flex shrink-0 items-center gap-1.5 sm:gap-2.5">
            {accountLabel && (
              <div
                data-testid="membership-account-pill"
                className="hidden max-w-[180px] items-center gap-2 rounded-full border border-[var(--border-hairline)] bg-[var(--bg-card)] py-1 pl-1.5 pr-2.5 md:inline-flex lg:max-w-[240px]"
              >
                <span
                  aria-hidden="true"
                  className="flex h-5 w-5 shrink-0 items-center justify-center rounded-full bg-[var(--accent-brand)] text-[10px] font-semibold text-[var(--accent-brand-fg)] select-none"
                >
                  {accountInitial}
                </span>
                <span
                  className="min-w-0 truncate text-[12px] font-medium text-[var(--text-primary)]"
                  title={accountLabel}
                >
                  {accountLabel}
                </span>
              </div>
            )}

            {typeof signOut === 'function' && (
              <button
                type="button"
                onClick={() => void handleSwitchAccount()}
                disabled={pending || switchingAccount}
                aria-label="Switch account"
                title="Switch account"
                data-testid="membership-switch-account"
                className={`inline-flex h-8 items-center gap-1.5 rounded-lg px-2 text-[12.5px] font-medium text-[var(--text-secondary)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)] disabled:opacity-50 sm:px-2.5 ${CONTROL_FOCUS}`}
              >
                <LogOut className="h-3.5 w-3.5" aria-hidden="true" />
                <span className="hidden md:inline">
                  {switchingAccount ? 'Signing out…' : 'Switch account'}
                </span>
              </button>
            )}

            <CompactThemeToggle />

            <Link
              to="/queue"
              aria-label="Back to library"
              className={`inline-flex h-8 items-center gap-1.5 rounded-lg border border-[var(--border-hairline)] bg-[var(--bg-card)] px-2 text-[12.5px] font-medium text-[var(--text-secondary)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)] sm:px-2.5 ${CONTROL_FOCUS}`}
            >
              <ArrowLeft className="h-3.5 w-3.5" aria-hidden="true" />
              <span className="hidden sm:inline">Library</span>
            </Link>
          </div>
        </div>
      </header>

      <main className="mx-auto max-w-[1060px] px-4 pb-16 pt-8 sm:px-8 sm:pt-12">
        {/* Post-Checkout Return Banners (Fail-Closed: Never claim access until authority confirms) */}
        {returned === 'submitted' && !hasPaidMembership && (
          <div
            role="status"
            data-testid="checkout-submitted-banner"
            className="mb-7 flex flex-col gap-4 rounded-2xl border border-[var(--border-strong)] bg-[var(--bg-card)] p-5 shadow-[var(--shadow-card)] sm:flex-row sm:items-center sm:justify-between"
          >
            <div className="flex items-start gap-3.5">
              <div className="mt-0.5 flex h-9 w-9 shrink-0 items-center justify-center rounded-full bg-[var(--accent-brand-soft)] text-[var(--accent-link)]">
                <Clock className="h-4 w-4" aria-hidden="true" />
              </div>
              <div className="min-w-0">
                <p className="text-[14.5px] font-semibold text-[var(--text-primary)]">
                  You returned from checkout
                </p>
                <p className="mt-1 text-[13.5px] leading-[1.55] text-[var(--text-secondary)]">
                  Check your membership below. It updates automatically once Stripe confirms your
                  payment, usually within a few seconds.
                </p>
              </div>
            </div>
            <button
              type="button"
              onClick={reload}
              disabled={loading || pending}
              className={`inline-flex h-10 shrink-0 items-center justify-center gap-2 rounded-xl bg-[var(--accent-brand)] px-4 text-[13px] font-semibold text-[var(--accent-brand-fg)] transition-colors hover:bg-[var(--accent-brand-hover)] disabled:opacity-50 ${CONTROL_FOCUS}`}
            >
              <RefreshCw
                className={`h-3.5 w-3.5 ${loading ? 'animate-spin' : ''}`}
                aria-hidden="true"
              />
              <span>Check status</span>
            </button>
          </div>
        )}

        {returned === 'submitted' && hasPaidMembership && (
          <div
            role="status"
            data-testid="checkout-confirmed-banner"
            className="mb-7 flex flex-col gap-4 rounded-2xl border border-[var(--status-success-border)] bg-[var(--status-success-bg)] p-5 sm:flex-row sm:items-center sm:justify-between"
          >
            <div className="flex items-start gap-3.5">
              <div className="mt-0.5 flex h-9 w-9 shrink-0 items-center justify-center rounded-full bg-[var(--bg-card)] text-[var(--status-success-fg)] ring-1 ring-[var(--status-success-border)]">
                <CheckCircle2 className="h-5 w-5" aria-hidden="true" />
              </div>
              <div className="min-w-0">
                <p className="text-[15px] font-semibold text-[var(--text-primary)]">
                  Welcome to ReaderPod {TIER_NAMES[activeTier]}
                </p>
                <p className="mt-1 text-[13.5px] leading-[1.55] text-[var(--text-secondary)]">
                  Your membership is confirmed and active across iPhone, iPad, and Web.
                </p>
              </div>
            </div>
            <Link
              to="/queue"
              className={`inline-flex h-10 shrink-0 items-center justify-center gap-1.5 rounded-xl bg-[var(--accent-brand)] px-4 text-[13px] font-semibold text-[var(--accent-brand-fg)] transition-colors hover:bg-[var(--accent-brand-hover)] ${CONTROL_FOCUS}`}
            >
              <span>Open library</span>
              <ArrowRight className="h-3.5 w-3.5" aria-hidden="true" />
            </Link>
          </div>
        )}

        {returned === 'canceled' && (
          <div
            role="status"
            data-testid="checkout-canceled-banner"
            className="mb-7 flex items-start gap-3 rounded-2xl border border-[var(--border-hairline)] bg-[var(--bg-card)] p-4 text-[13.5px] leading-[1.55] text-[var(--text-secondary)] shadow-[var(--shadow-card)]"
          >
            <AlertCircle
              className="mt-0.5 h-4 w-4 shrink-0 text-[var(--text-muted)]"
              aria-hidden="true"
            />
            <p>
              You left checkout before finishing. No new charge was made, and you can review plans
              or reopen checkout below.
            </p>
          </div>
        )}

        {/* Hero Heading & Authoritative Membership Status */}
        <section className="text-center">
          <h1 className="font-editorial text-balance text-[34px] font-semibold leading-[1.12] tracking-[-0.025em] text-[var(--text-primary)] sm:text-[44px]">
            {hasPaidMembership ? 'Your ReaderPod membership' : 'Plans for calm, deeper reading'}
          </h1>
          <p className="mx-auto mt-3 max-w-[54ch] text-pretty text-[15px] leading-[1.6] text-[var(--text-secondary)]">
            One membership syncs your library, translations, AI voices, and Folio across iPhone,
            iPad, and Web.
          </p>

          <div className="mt-5 flex flex-wrap items-center justify-center gap-3">
            <span
              role="status"
              data-testid="membership-status-pill"
              className="inline-flex items-center gap-2 rounded-full border border-[var(--border-hairline)] bg-[var(--bg-card)] px-3.5 py-1.5 text-[13px] font-medium text-[var(--text-primary)] shadow-[var(--shadow-card)]"
            >
              {loading ? (
                <Loader2 className="h-3.5 w-3.5 animate-spin text-[var(--text-muted)]" aria-hidden="true" />
              ) : (
                <span
                  aria-hidden="true"
                  className={[
                    'h-2 w-2 rounded-full',
                    hasPaidMembership
                      ? 'bg-[var(--status-success-fg)]'
                      : view
                        ? 'bg-[var(--accent-brand)]'
                        : 'bg-[var(--status-warning-fg)]',
                  ].join(' ')}
                />
              )}
              <span>{statusText}</span>
            </span>

            <button
              type="button"
              onClick={reload}
              disabled={loading || pending}
              className={`inline-flex min-h-9 items-center gap-1.5 rounded-full border border-[var(--border-hairline)] bg-[var(--bg-card)] px-3.5 py-1.5 text-[13px] font-medium text-[var(--text-secondary)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)] disabled:opacity-50 ${CONTROL_FOCUS}`}
            >
              <RefreshCw
                className={`h-3.5 w-3.5 ${loading ? 'animate-spin' : ''}`}
                aria-hidden="true"
              />
              <span>Refresh membership</span>
            </button>
          </div>
        </section>

        {/* Structured Error & Recovery Banner */}
        {message && (
          <div
            role="status"
            data-testid="membership-error-banner"
            className="mx-auto mt-7 flex max-w-[780px] flex-col gap-3 rounded-2xl border border-[var(--status-danger-border)] bg-[var(--status-danger-bg)] p-4 sm:flex-row sm:items-center sm:justify-between"
          >
            <div className="flex items-start gap-3">
              <AlertCircle
                className="mt-0.5 h-4 w-4 shrink-0 text-[var(--status-danger-fg)]"
                aria-hidden="true"
              />
              <p className="text-[13.5px] leading-[1.55] text-[var(--text-primary)]">{message}</p>
            </div>
            <div className="flex shrink-0 flex-wrap items-center gap-2">
              {canReopenAttempt && lastAttemptedPlan && (
                <button
                  type="button"
                  onClick={() => void openCheckout(lastAttemptedPlan)}
                  disabled={pending}
                  data-testid="reopen-previous-checkout"
                  className={`inline-flex h-9 items-center justify-center rounded-xl bg-[var(--accent-brand)] px-3.5 text-[12.5px] font-semibold text-[var(--accent-brand-fg)] transition-colors hover:bg-[var(--accent-brand-hover)] disabled:opacity-50 ${CONTROL_FOCUS}`}
                >
                  Reopen {formatPlanTitle(lastAttemptedPlan)}
                </button>
              )}
              {(errorCode === 'checkout_quote_changed' ||
                errorCode === 'checkout_quote_locked' ||
                errorCode === 'membership_could_not_be_verified' ||
                errorCode === 'checkout_unavailable') && (
                <button
                  type="button"
                  onClick={reload}
                  disabled={loading || pending}
                  className={`inline-flex h-9 items-center justify-center rounded-xl border border-[var(--border-strong)] bg-[var(--bg-card)] px-3.5 text-[12.5px] font-medium text-[var(--text-primary)] transition-colors hover:bg-[var(--bg-hover)] disabled:opacity-50 ${CONTROL_FOCUS}`}
                >
                  Try again
                </button>
              )}
              {errorCode === 'checkout_reconciliation_required' && (
                <a
                  href="https://getreaderpod.app/support"
                  target="_blank"
                  rel="noopener noreferrer"
                  className={`inline-flex h-9 items-center justify-center gap-1 rounded-xl border border-[var(--border-strong)] bg-[var(--bg-card)] px-3.5 text-[12.5px] font-medium text-[var(--text-primary)] transition-colors hover:bg-[var(--bg-hover)] ${CONTROL_FOCUS}`}
                >
                  <span>Contact support</span>
                  <ArrowUpRight className="h-3.5 w-3.5" aria-hidden="true" />
                </a>
              )}
              {errorCode === 'sign_in_required' && typeof signOut === 'function' && (
                <button
                  type="button"
                  onClick={() => void handleSwitchAccount()}
                  disabled={switchingAccount}
                  className={`inline-flex h-9 items-center justify-center rounded-xl bg-[var(--accent-brand)] px-3.5 text-[12.5px] font-semibold text-[var(--accent-brand-fg)] transition-colors hover:bg-[var(--accent-brand-hover)] disabled:opacity-50 ${CONTROL_FOCUS}`}
                >
                  Sign in again
                </button>
              )}
            </div>
          </div>
        )}

        {/* Loading Skeleton matching 3-column Plan Grid (Zero CLS) */}
        {loading && (
          <section aria-busy="true" aria-label="Loading plans" className="mt-10">
            <div className="mx-auto mb-8 h-11 w-[260px] animate-pulse rounded-full bg-[var(--bg-subtle)]" />
            <div className="grid grid-cols-1 gap-5 lg:grid-cols-3">
              {[0, 1, 2].map((idx) => (
                <div
                  key={idx}
                  className="rounded-2xl border border-[var(--border-hairline)] bg-[var(--bg-card)] p-6"
                >
                  <div className="h-6 w-20 animate-pulse rounded bg-[var(--bg-subtle)]" />
                  <div className="mt-2 h-4 w-4/5 animate-pulse rounded bg-[var(--bg-subtle)]" />
                  <div className="mt-6 h-10 w-32 animate-pulse rounded bg-[var(--bg-subtle)]" />
                  <div className="mt-6 h-11 w-full animate-pulse rounded-xl bg-[var(--bg-subtle)]" />
                  <div className="mt-6 space-y-3 border-t border-[var(--border-hairline)] pt-5">
                    {[0, 1, 2, 3].map((row) => (
                      <div key={row} className="h-4 w-11/12 animate-pulse rounded bg-[var(--bg-subtle)]" />
                    ))}
                  </div>
                </div>
              ))}
            </div>
          </section>
        )}

        {/* Active Paid Membership Card (Linear Billing pattern) */}
        {!loading && hasPaidMembership && view && (
          <section
            aria-labelledby="active-membership-heading"
            data-testid="active-membership-card"
            className="mx-auto mt-10 max-w-[780px] rounded-2xl border border-[var(--border-strong)] bg-[var(--bg-card)] p-6 shadow-[var(--shadow-card)] sm:p-8"
          >
            <div className="flex flex-wrap items-start justify-between gap-4">
              <div>
                <div className="flex items-center gap-2.5">
                  <h2
                    id="active-membership-heading"
                    className="font-editorial text-[24px] font-semibold tracking-[-0.02em] text-[var(--text-primary)]"
                  >
                    ReaderPod {TIER_NAMES[activeTier]}
                  </h2>
                  <span
                    className={[
                      'inline-flex items-center rounded-full px-2.5 py-0.5 text-[11.5px] font-semibold',
                      view.status === 'grace_period'
                        ? 'bg-[var(--status-warning-bg)] text-[var(--status-warning-fg)]'
                        : 'bg-[var(--status-success-bg)] text-[var(--status-success-fg)]',
                    ].join(' ')}
                  >
                    {view.status === 'grace_period' ? 'Grace period' : 'Active'}
                  </span>
                </div>
                <p className="mt-1.5 text-[14px] text-[var(--text-secondary)]">
                  {TIER_DEFINITIONS[activeTier].tagline}
                </p>
              </div>

              <Link
                to="/queue"
                className={`inline-flex h-10 items-center justify-center gap-1.5 rounded-xl bg-[var(--accent-brand)] px-4 text-[13.5px] font-semibold text-[var(--accent-brand-fg)] transition-colors hover:bg-[var(--accent-brand-hover)] ${CONTROL_FOCUS}`}
              >
                <span>Open library</span>
                <ArrowRight className="h-4 w-4" aria-hidden="true" />
              </Link>
            </div>

            {view.status === 'grace_period' && (
              <div className="mt-5 rounded-xl border border-[var(--status-warning-border)] bg-[var(--status-warning-bg)] p-3.5 text-[13px] leading-[1.55] text-[var(--status-warning-fg)]">
                Your subscription is in a billing grace period. Update your payment method in Link
                (for website billing) or Apple Account Subscriptions (for App Store billing) to
                avoid interruption.
              </div>
            )}

            <ul className="mt-6 grid grid-cols-1 gap-2.5 border-y border-[var(--border-hairline)] py-5 sm:grid-cols-2">
              {TIER_DEFINITIONS[activeTier].highlights.map((item) => (
                <li
                  key={item}
                  className="flex items-start gap-2.5 text-[13.5px] leading-[1.45] text-[var(--text-secondary)]"
                >
                  <Check
                    className="mt-0.5 h-4 w-4 shrink-0 text-[var(--accent-link)]"
                    aria-hidden="true"
                  />
                  <span>{item}</span>
                </li>
              ))}
            </ul>

            <div className="mt-5 flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
              <p className="max-w-[360px] text-[12.5px] leading-[1.55] text-[var(--text-muted)]">
                Manage or cancel your subscription through the store where you originally purchased
                it.
              </p>
              <div className="flex shrink-0 flex-wrap items-center gap-2.5">
                <a
                  href="https://app.link.com/"
                  target="_blank"
                  rel="noopener noreferrer"
                  className={`inline-flex h-9 items-center gap-1.5 rounded-xl border border-[var(--border-strong)] bg-[var(--bg-card)] px-3.5 text-[13px] font-medium text-[var(--text-primary)] transition-colors hover:bg-[var(--bg-hover)] ${CONTROL_FOCUS}`}
                >
                  <CreditCard className="h-3.5 w-3.5 text-[var(--text-muted)]" aria-hidden="true" />
                  <span>Manage in Link</span>
                  <ArrowUpRight className="h-3.5 w-3.5 text-[var(--text-muted)]" aria-hidden="true" />
                </a>
                <a
                  href="https://apps.apple.com/account/subscriptions"
                  target="_blank"
                  rel="noopener noreferrer"
                  className={`inline-flex h-9 items-center gap-1.5 rounded-xl border border-[var(--border-hairline)] bg-[var(--bg-card)] px-3.5 text-[13px] font-medium text-[var(--text-secondary)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)] ${CONTROL_FOCUS}`}
                >
                  <span>App Store</span>
                  <ArrowUpRight className="h-3.5 w-3.5 text-[var(--text-muted)]" aria-hidden="true" />
                </a>
              </div>
            </div>
          </section>
        )}

        {/* Purchasable Plans + Pre-Checkout Order Review (Claude + ChatGPT + Descript pattern) */}
        {!loading && offers.length > 0 && selectedQuote && (
          <section aria-labelledby="choose-plan-heading" className="mt-9">
            <h2 id="choose-plan-heading" className="sr-only">
              Choose a plan
            </h2>

            {/* Billing Interval Segmented Control */}
            <div className="flex justify-center">
              <fieldset
                disabled={pending}
                className="inline-grid grid-cols-2 items-center gap-1 rounded-full border border-[var(--border-hairline)] bg-[var(--bg-subtle)] p-1 disabled:opacity-60"
              >
                <legend className="sr-only">Billing interval</legend>
                {BILLING_INTERVALS.map((value) => {
                  const isYearly = value === 'yearly';
                  return (
                    <label key={value} className="relative cursor-pointer select-none">
                      <input
                        type="radio"
                        name="membership-period"
                        value={value}
                        checked={period === value}
                        onChange={() => setPeriod(value)}
                        className="peer sr-only"
                      />
                      <span className="inline-flex min-h-10 w-full items-center justify-center gap-2 rounded-full px-5 text-[13.5px] font-medium text-[var(--text-secondary)] transition-all peer-checked:bg-[var(--bg-card)] peer-checked:font-semibold peer-checked:text-[var(--text-primary)] peer-checked:shadow-[0_1px_2px_rgba(0,0,0,0.08)] peer-checked:ring-1 peer-checked:ring-[var(--border-hairline)] peer-focus-visible:outline-2 peer-focus-visible:outline-offset-2 peer-focus-visible:outline-[var(--accent-link)]">
                        <span>{isYearly ? 'Yearly' : 'Monthly'}</span>
                        {isYearly && maxSavingsPct !== null && (
                          <span className="rounded-full bg-[var(--accent-link-bg)] px-2 py-0.5 text-[11px] font-semibold text-[var(--accent-link)] tabular-nums">
                            Save up to {maxSavingsPct}%
                          </span>
                        )}
                      </span>
                    </label>
                  );
                })}
              </fieldset>
            </div>

            {/* 3-Column Tier Grid: Free | Plus | Pro */}
            <div className="mt-8 grid grid-cols-1 items-stretch gap-5 lg:grid-cols-3">
              {/* Free Card (Baseline Reference) */}
              <div className="flex flex-col rounded-2xl border border-[var(--border-hairline)] bg-[var(--bg-card)] p-6 shadow-[var(--shadow-card)]">
                <div>
                  <div className="flex items-center justify-between gap-2">
                    <h3 className="text-[19px] font-semibold tracking-[-0.02em] text-[var(--text-primary)]">
                      {TIER_DEFINITIONS.free.name}
                    </h3>
                    <span className="rounded-full bg-[var(--bg-subtle)] px-2.5 py-0.5 text-[11px] font-semibold text-[var(--text-muted)]">
                      Current plan
                    </span>
                  </div>
                  <p className="mt-1.5 min-h-[40px] text-[13.5px] leading-[1.5] text-[var(--text-secondary)]">
                    {TIER_DEFINITIONS.free.tagline}
                  </p>
                </div>

                <div className="mt-5">
                  <div className="flex items-baseline gap-1.5">
                    <span className="text-[36px] font-semibold leading-none tracking-[-0.03em] text-[var(--text-primary)] tabular-nums">
                      $0
                    </span>
                    <span className="text-[13px] text-[var(--text-muted)]">USD / month</span>
                  </div>
                  <p className="mt-1.5 text-[12.5px] text-[var(--text-muted)]">Free forever</p>
                </div>

                <div className="mt-6">
                  <button
                    type="button"
                    disabled
                    className="inline-flex h-11 w-full items-center justify-center rounded-xl border border-[var(--border-hairline)] bg-[var(--bg-subtle)]/80 px-4 text-[13.5px] font-medium text-[var(--text-muted)]"
                  >
                    Your current plan
                  </button>
                </div>

                <ul className="mt-6 flex-1 space-y-2.5 border-t border-[var(--border-hairline)] pt-5">
                  {TIER_DEFINITIONS.free.highlights.map((feature) => (
                    <li
                      key={feature}
                      className="flex items-start gap-2.5 text-[13.5px] leading-[1.45] text-[var(--text-secondary)]"
                    >
                      <Check
                        className="mt-0.5 h-4 w-4 shrink-0 text-[var(--text-muted)]"
                        aria-hidden="true"
                      />
                      <span>{feature}</span>
                    </li>
                  ))}
                </ul>
              </div>

              {/* Plus & Pro Selectable Paid Cards */}
              <fieldset disabled={pending} className="contents">
                <legend className="sr-only">Membership plan</legend>
                {PAID_TIERS.map((tier) => {
                  const def = TIER_DEFINITIONS[tier];
                  const quote = findQuote(offers, `${tier}-${period}`);
                  if (!quote) return null;

                  const isSelected = selectedTier === tier;
                  const savingsPct = computeAnnualSavingsPercent(offers, tier);
                  const perMonthDisplay =
                    period === 'yearly'
                      ? formatUsdCents(Math.round(quote.amount / 12))
                      : formatUsdCents(quote.amount);
                  const billingCaption =
                    period === 'yearly'
                      ? `Billed ${formatUsdCents(quote.amount)} USD / year`
                      : `Billed ${formatUsdCents(quote.amount)} USD / month`;

                  return (
                    <label
                      key={tier}
                      data-testid={`plan-card-${tier}`}
                      className={[
                        'group relative flex cursor-pointer flex-col rounded-2xl border p-6 transition-all has-[:focus-visible]:outline-2 has-[:focus-visible]:outline-offset-2 has-[:focus-visible]:outline-[var(--accent-link)]',
                        isSelected
                          ? 'border-[var(--accent-brand)] bg-[var(--bg-card)] shadow-[0_10px_30px_-10px_rgba(0,0,0,0.14)] ring-1 ring-[var(--accent-brand)] dark:shadow-[0_10px_32px_-8px_rgba(0,0,0,0.55)]'
                          : 'border-[var(--border-hairline)] bg-[var(--bg-card)] shadow-[var(--shadow-card)] hover:border-[var(--border-strong)]',
                      ].join(' ')}
                    >
                      <input
                        type="radio"
                        name="membership-tier"
                        value={tier}
                        checked={isSelected}
                        onChange={() => handleSelectTierCard(tier)}
                        aria-label={def.name}
                        aria-describedby={`membership-price-${tier} membership-benefits-${tier}`}
                        className="peer sr-only"
                      />

                      <div className="flex items-center justify-between gap-2">
                        <div className="flex items-center gap-2">
                          <h3 className="text-[19px] font-semibold tracking-[-0.02em] text-[var(--text-primary)]">
                            {def.name}
                          </h3>
                          {def.badge && (
                            <span className="rounded-full bg-[var(--accent-brand-soft)] px-2.5 py-0.5 text-[11px] font-semibold text-[var(--accent-link)]">
                              {def.badge}
                            </span>
                          )}
                        </div>

                        <span
                          aria-hidden="true"
                          className={[
                            'grid h-5 w-5 shrink-0 place-items-center rounded-full border transition-colors',
                            isSelected
                              ? 'border-[var(--accent-brand)] bg-[var(--accent-brand)] text-[var(--accent-brand-fg)]'
                              : 'border-[var(--border-strong)] bg-transparent',
                          ].join(' ')}
                        >
                          {isSelected && <Check className="h-3 w-3 stroke-[3]" />}
                        </span>
                      </div>

                      <p
                        id={`membership-benefits-${tier}`}
                        className="mt-1.5 min-h-[40px] text-[13.5px] leading-[1.5] text-[var(--text-secondary)]"
                      >
                        {def.tagline}
                      </p>

                      <div id={`membership-price-${tier}`} className="mt-5">
                        <div className="flex items-baseline gap-1.5">
                          <span className="text-[36px] font-semibold leading-none tracking-[-0.03em] text-[var(--text-primary)] tabular-nums">
                            {perMonthDisplay}
                          </span>
                          <span className="text-[13px] text-[var(--text-muted)]">USD / month</span>
                        </div>
                        <div className="mt-1.5 flex flex-wrap items-center gap-2 text-[12.5px] text-[var(--text-muted)] tabular-nums">
                          <span>{billingCaption}</span>
                          {period === 'yearly' && savingsPct !== null && (
                            <span className="rounded-md bg-[var(--bg-subtle)] px-1.5 py-0.5 text-[11px] font-semibold text-[var(--text-primary)] ring-1 ring-inset ring-[var(--border-hairline)]">
                              Save {savingsPct}%
                            </span>
                          )}
                        </div>
                      </div>

                      <div className="mt-6">
                        <span
                          aria-hidden="true"
                          onClick={() => handleSelectTierCard(tier, true)}
                          className={[
                            'inline-flex h-11 w-full items-center justify-center gap-2 rounded-xl px-4 text-[13.5px] font-semibold transition-all',
                            isSelected
                              ? 'bg-[var(--accent-brand)] text-[var(--accent-brand-fg)] shadow-xs'
                              : 'border border-[var(--border-strong)] bg-[var(--bg-card)] text-[var(--text-primary)] group-hover:bg-[var(--bg-hover)]',
                          ].join(' ')}
                        >
                          {isSelected ? (
                            <>
                              <Check className="h-4 w-4 stroke-[2.5]" />
                              <span>Selected · {def.name}</span>
                            </>
                          ) : (
                            <span>Select {def.name}</span>
                          )}
                        </span>
                      </div>

                      <div className="mt-6 flex-1 border-t border-[var(--border-hairline)] pt-5">
                        {def.listLead && (
                          <p className="mb-3 text-[12.5px] font-semibold text-[var(--text-primary)]">
                            {def.listLead}
                          </p>
                        )}
                        <ul className="space-y-2.5">
                          {def.highlights.map((feature) => (
                            <li
                              key={feature}
                              className="flex items-start gap-2.5 text-[13.5px] leading-[1.45] text-[var(--text-secondary)]"
                            >
                              <Check
                                className="mt-0.5 h-4 w-4 shrink-0 text-[var(--accent-link)]"
                                aria-hidden="true"
                              />
                              <span>{feature}</span>
                            </li>
                          ))}
                        </ul>
                      </div>
                    </label>
                  );
                })}
              </fieldset>
            </div>

            {/* Pre-Checkout Order Summary & Stripe Payment Handoff */}
            <div
              ref={checkoutSummaryRef}
              data-testid="checkout-summary-card"
              className="mt-7 rounded-2xl border border-[var(--border-strong)] bg-[var(--bg-card)] p-6 shadow-[var(--shadow-card)] sm:p-7"
            >
              <div className="grid grid-cols-1 gap-6 lg:grid-cols-12 lg:items-center lg:gap-8">
                {/* Order Details */}
                <div className="min-w-0 lg:col-span-7">
                  <div className="flex flex-wrap items-center justify-between gap-2">
                    <h3 className="text-[16px] font-semibold tracking-[-0.015em] text-[var(--text-primary)]">
                      {mode === 'sandbox' ? 'Test checkout summary' : 'Checkout summary'}
                    </h3>
                    {period === 'monthly' && selectedSavingsPct !== null && (
                      <button
                        type="button"
                        disabled={pending}
                        onClick={() => setPeriod('yearly')}
                        className={`rounded-full bg-[var(--accent-link-bg)] px-3 py-1 text-[12px] font-semibold text-[var(--accent-link)] transition-opacity hover:opacity-85 disabled:opacity-50 ${CONTROL_FOCUS}`}
                      >
                        Switch to yearly and save {selectedSavingsPct}%
                      </button>
                    )}
                  </div>

                  <dl className="mt-4 divide-y divide-[var(--border-hairline)] border-y border-[var(--border-hairline)] text-[13.5px]">
                    {accountLabel && (
                      <div className="flex items-center justify-between gap-4 py-2.5">
                        <dt className="text-[var(--text-muted)]">Account</dt>
                        <dd className="flex min-w-0 items-center gap-2 font-medium text-[var(--text-primary)]">
                          <span className="truncate">{accountLabel}</span>
                        </dd>
                      </div>
                    )}
                    <div className="flex items-center justify-between gap-4 py-2.5">
                      <dt className="text-[var(--text-muted)]">Selected plan</dt>
                      <dd className="font-semibold text-[var(--text-primary)]">
                        ReaderPod {TIER_NAMES[selectedTier]} ·{' '}
                        {period === 'yearly' ? 'Yearly' : 'Monthly'}
                      </dd>
                    </div>
                    <div className="flex items-center justify-between gap-4 py-2.5">
                      <dt className="text-[var(--text-muted)]">Base price</dt>
                      <dd className="font-semibold text-[var(--text-primary)] tabular-nums">
                        {formatUsdCents(selectedQuote.amount)} USD / {intervalLabel}
                      </dd>
                    </div>
                    <div className="flex items-center justify-between gap-4 py-2.5">
                      <dt className="text-[var(--text-muted)]">Sales tax, VAT or GST</dt>
                      <dd className="text-[var(--text-secondary)]">Calculated at checkout</dd>
                    </div>
                  </dl>
                </div>

                {/* Checkout Action & Disclosure */}
                <div className="flex flex-col justify-between gap-3.5 lg:col-span-5">
                  <div>
                    <div className="flex items-baseline justify-between gap-2">
                      <span className="text-[13px] font-medium text-[var(--text-secondary)]">
                        Subtotal
                      </span>
                      <span className="text-[22px] font-semibold tracking-[-0.025em] text-[var(--text-primary)] tabular-nums">
                        {formatUsdCents(selectedQuote.amount)}{' '}
                        <span className="text-[13px] font-normal text-[var(--text-muted)]">
                          USD / {intervalLabel}
                        </span>
                      </span>
                    </div>
                    <p className="mt-1 text-[12px] leading-[1.5] text-[var(--text-muted)]">
                      Auto-renews every {intervalLabel} until canceled in Link. Stripe displays your
                      final total and any applicable tax before you pay.
                    </p>
                  </div>

                  <button
                    type="button"
                    onClick={() => void openCheckout()}
                    disabled={pending}
                    data-testid="checkout-submit-button"
                    className={`inline-flex min-h-12 w-full items-center justify-center gap-2 rounded-xl bg-[var(--accent-brand)] px-5 py-3 text-[14px] font-semibold text-[var(--accent-brand-fg)] shadow-sm transition-colors hover:bg-[var(--accent-brand-hover)] active:scale-[0.99] disabled:opacity-55 ${CONTROL_FOCUS}`}
                  >
                    {pending ? (
                      <>
                        <Loader2 className="h-4 w-4 animate-spin" aria-hidden="true" />
                        <span>Opening checkout…</span>
                      </>
                    ) : (
                      <>
                        <span>
                          {mode === 'sandbox' ? 'Open test checkout' : 'Continue to checkout'}
                        </span>
                        <ArrowRight className="h-4 w-4" aria-hidden="true" />
                      </>
                    )}
                  </button>

                  <p className="flex items-center justify-center gap-1.5 text-center text-[12px] text-[var(--text-muted)]">
                    <Lock className="h-3.5 w-3.5 shrink-0" aria-hidden="true" />
                    <span>Secured by Stripe &amp; Link · Card details stay with Stripe</span>
                  </p>
                </div>
              </div>
            </div>
          </section>
        )}

        {/* Full Feature Comparison Table (Linear Plans pattern) */}
        <section aria-labelledby="compare-plans-heading" className="mt-16">
          <div className="flex flex-wrap items-end justify-between gap-3">
            <div>
              <h2
                id="compare-plans-heading"
                className="text-[22px] font-semibold tracking-[-0.025em] text-[var(--text-primary)]"
              >
                Compare plans
              </h2>
              <p className="mt-1 text-[14px] text-[var(--text-secondary)]">
                Every quota and capability across Free, Plus, and Pro.
              </p>
            </div>
          </div>

          <div className="mt-6 overflow-x-auto rounded-2xl border border-[var(--border-hairline)] bg-[var(--bg-card)] shadow-[var(--shadow-card)]">
            <table className="w-full border-collapse text-left">
              <thead>
                <tr className="border-b border-[var(--border-hairline)] bg-[var(--bg-subtle)]/70">
                  <th
                    scope="col"
                    className="w-[40%] px-3 py-3 text-[12px] font-semibold text-[var(--text-secondary)] sm:w-[46%] sm:px-5 sm:py-3.5 sm:text-[12.5px]"
                  >
                    Feature
                  </th>
                  {(['free', 'plus', 'pro'] as const).map((tier) => (
                    <th
                      key={tier}
                      scope="col"
                      className="w-[20%] px-2 py-3 text-center text-[12px] font-semibold text-[var(--text-primary)] sm:w-[18%] sm:px-4 sm:py-3.5 sm:text-[13px]"
                    >
                      <span>{TIER_NAMES[tier]}</span>
                      {view && activeTier === tier && (
                        <span className="ml-1 hidden rounded-full bg-[var(--bg-card)] px-2 py-0.5 text-[10px] font-semibold text-[var(--text-secondary)] ring-1 ring-[var(--border-hairline)] sm:inline-block">
                          Current
                        </span>
                      )}
                    </th>
                  ))}
                </tr>
              </thead>
              <tbody>
                {COMPARISON_GROUPS.map((group) => (
                  <GroupRows key={group.title} group={group} />
                ))}
              </tbody>
            </table>
          </div>
        </section>

        {/* Billing FAQ & Self-Service Help */}
        <section
          aria-labelledby="billing-faq-heading"
          className="mt-16 grid grid-cols-1 gap-10 border-t border-[var(--border-hairline)] pt-12 lg:grid-cols-12"
        >
          <div className="lg:col-span-7">
            <h2
              id="billing-faq-heading"
              className="text-[20px] font-semibold tracking-[-0.02em] text-[var(--text-primary)]"
            >
              Common questions
            </h2>
            <div className="mt-4 divide-y divide-[var(--border-hairline)] border-y border-[var(--border-hairline)]">
              {BILLING_FAQ.map((item) => (
                <details key={item.question} className="group py-4">
                  <summary
                    className={`flex cursor-pointer list-none items-center justify-between gap-4 rounded-md text-[14px] font-medium text-[var(--text-primary)] ${CONTROL_FOCUS}`}
                  >
                    <span>{item.question}</span>
                    <ChevronDown
                      className="h-4 w-4 shrink-0 text-[var(--text-muted)] transition-transform duration-150 group-open:rotate-180"
                      aria-hidden="true"
                    />
                  </summary>
                  <p className="mt-2.5 pr-6 text-[13.5px] leading-[1.6] text-[var(--text-secondary)]">
                    {item.answer}
                  </p>
                </details>
              ))}
            </div>
          </div>

          <div className="lg:col-span-5">
            <h2 className="text-[20px] font-semibold tracking-[-0.02em] text-[var(--text-primary)]">
              Billing &amp; support
            </h2>
            <p className="mt-2 text-[13.5px] leading-[1.6] text-[var(--text-secondary)]">
              Stripe sells website subscriptions through Link and handles applicable sales tax, VAT,
              and GST where covered. Link emails receipts and invoices. App Store subscriptions are
              managed separately through Apple.
            </p>

            <ul className="mt-5 divide-y divide-[var(--border-hairline)] border-y border-[var(--border-hairline)]">
              <li>
                <a
                  href="https://app.link.com/"
                  target="_blank"
                  rel="noopener noreferrer"
                  className={`flex min-h-12 items-center justify-between gap-3 py-2 text-[13.5px] font-medium text-[var(--text-primary)] transition-colors hover:text-[var(--accent-link)] ${CONTROL_FOCUS}`}
                >
                  <span>Manage or cancel website billing in Link</span>
                  <ArrowUpRight className="h-4 w-4 shrink-0 text-[var(--text-muted)]" aria-hidden="true" />
                </a>
              </li>
              <li>
                <a
                  href="https://support.link.com/topics/sold-through-link"
                  target="_blank"
                  rel="noopener noreferrer"
                  className={`flex min-h-12 items-center justify-between gap-3 py-2 text-[13.5px] font-medium text-[var(--text-primary)] transition-colors hover:text-[var(--accent-link)] ${CONTROL_FOCUS}`}
                >
                  <span>Ask Link about a payment or refund</span>
                  <ArrowUpRight className="h-4 w-4 shrink-0 text-[var(--text-muted)]" aria-hidden="true" />
                </a>
              </li>
              <li>
                <a
                  href="https://apps.apple.com/account/subscriptions"
                  target="_blank"
                  rel="noopener noreferrer"
                  className={`flex min-h-12 items-center justify-between gap-3 py-2 text-[13.5px] font-medium text-[var(--text-primary)] transition-colors hover:text-[var(--accent-link)] ${CONTROL_FOCUS}`}
                >
                  <span>Manage App Store subscriptions</span>
                  <ArrowUpRight className="h-4 w-4 shrink-0 text-[var(--text-muted)]" aria-hidden="true" />
                </a>
              </li>
            </ul>
          </div>
        </section>

        {/* Quiet Legal Footer */}
        <footer
          aria-label="ReaderPod information"
          className="mt-12 flex flex-wrap items-center justify-between gap-4 border-t border-[var(--border-hairline)] pt-6 text-[13px] text-[var(--text-muted)]"
        >
          <span>ReaderPod · Aspectly Labs</span>
          <div className="flex flex-wrap items-center gap-5">
            <a
              href="https://getreaderpod.app/terms"
              target="_blank"
              rel="noopener noreferrer"
              className={`rounded transition-colors hover:text-[var(--text-primary)] ${CONTROL_FOCUS}`}
            >
              Terms
            </a>
            <a
              href="https://getreaderpod.app/privacy"
              target="_blank"
              rel="noopener noreferrer"
              className={`rounded transition-colors hover:text-[var(--text-primary)] ${CONTROL_FOCUS}`}
            >
              Privacy
            </a>
            <a
              href="https://getreaderpod.app/support"
              target="_blank"
              rel="noopener noreferrer"
              className={`rounded transition-colors hover:text-[var(--text-primary)] ${CONTROL_FOCUS}`}
            >
              ReaderPod support
            </a>
          </div>
        </footer>
      </main>
    </div>
  );
}

function GroupRows({ group }: { group: (typeof COMPARISON_GROUPS)[number] }) {
  return (
    <>
      <tr className="border-b border-[var(--border-hairline)] bg-[var(--bg-elevated)]/60">
        <th
          colSpan={4}
          scope="colgroup"
          className="px-3 py-2 text-[11px] font-semibold uppercase tracking-[0.06em] text-[var(--text-muted)] sm:px-5 sm:py-2.5 sm:text-[11.5px]"
        >
          {group.title}
        </th>
      </tr>
      {group.rows.map((row) => (
        <tr
          key={row.feature}
          className="border-b border-[var(--border-hairline)] last:border-b-0 hover:bg-[var(--bg-hover)]/50"
        >
          <td className="px-3 py-2.5 text-[12.5px] leading-snug text-[var(--text-secondary)] sm:px-5 sm:py-3 sm:text-[13.5px]">
            {row.feature}
          </td>
          <td className="px-2 py-2.5 text-center sm:px-4 sm:py-3">{renderComparisonCell(row.free, 'free')}</td>
          <td className="px-2 py-2.5 text-center sm:px-4 sm:py-3">{renderComparisonCell(row.plus, 'plus')}</td>
          <td className="px-2 py-2.5 text-center sm:px-4 sm:py-3">{renderComparisonCell(row.pro, 'pro')}</td>
        </tr>
      ))}
    </>
  );
}
