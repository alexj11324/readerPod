import { WebAnalyticsPreference } from '../components/WebAnalyticsPreference';
import {
  BookOpen,
  Check,
  CreditCard,
  Headphones,
  Languages,
  MessageSquareText,
} from 'lucide-react';
import { BrandMark } from '../components/BrandMark';
import { CompactThemeToggle } from '../components/CompactThemeToggle';
import { ReaderPodSignInBox, useReaderPodAuth } from '../lib/auth';

const READING_FEATURES = [
  {
    icon: BookOpen,
    label: 'Offline reading & PDFs',
    detail: 'Clean article view and DRM-free PDFs on every device.',
  },
  {
    icon: Languages,
    label: 'Bilingual translation',
    detail: 'Paragraph-by-paragraph translation right inside the reader.',
  },
  {
    icon: Headphones,
    label: 'AI voices & Folio',
    detail: 'Read-along audio narration and passage-grounded answers.',
  },
] as const;

const MEMBERSHIP_HIGHLIGHTS = [
  {
    tier: 'Free',
    summary: 'Offline reader, PDFs, highlights, 50 RSS feeds, 15 translations/mo, 30 Folio queries/mo.',
  },
  {
    tier: 'Plus',
    summary: 'Unlimited Standard AI voices, Discover picks, newsletter forwarding, 500 feeds, 150 translations/mo.',
  },
  {
    tier: 'Pro',
    summary: '5h/mo Frontier AI voices, up to 2,000 feeds, 500 translations/mo, 600 Folio queries/mo.',
  },
] as const;

function MembershipContextShowcase() {
  return (
    <div className="w-full max-w-[440px]">
      <div className="rounded-2xl border border-[var(--border-hairline)] bg-[var(--bg-card)] p-7 shadow-[var(--shadow-card)]">
        <h2 className="font-editorial text-[24px] font-semibold leading-[1.22] tracking-[-0.02em] text-[var(--text-primary)]">
          One membership across iPhone, iPad, and Web
        </h2>
        <p className="mt-2 text-[13.5px] leading-[1.6] text-[var(--text-secondary)]">
          Sign in to verify your current tier, view live USD plan pricing, and manage your ReaderPod
          subscription.
        </p>

        <ul className="mt-6 divide-y divide-[var(--border-hairline)] border-y border-[var(--border-hairline)]">
          {MEMBERSHIP_HIGHLIGHTS.map((item) => (
            <li key={item.tier} className="flex items-start gap-3 py-3.5">
              <span className="mt-0.5 flex h-5 w-5 shrink-0 items-center justify-center rounded-full bg-[var(--accent-brand-soft)] text-[var(--accent-link)]">
                <Check className="h-3 w-3 stroke-[2.5]" aria-hidden="true" />
              </span>
              <div className="min-w-0">
                <div className="text-[13.5px] font-semibold text-[var(--text-primary)]">
                  {item.tier}
                </div>
                <p className="mt-0.5 text-[12.5px] leading-[1.5] text-[var(--text-muted)]">
                  {item.summary}
                </p>
              </div>
            </li>
          ))}
        </ul>

        <p className="mt-5 text-[12px] leading-[1.6] text-[var(--text-muted)]">
          New accounts include a silent 7-day trial on sign-in with no card required. Website
          subscriptions are billed through Stripe and Link.
        </p>
      </div>
    </div>
  );
}

function EditorialReaderShowcase() {
  return (
    <div className="w-full max-w-[440px]">
      <div className="rounded-2xl border border-[var(--border-hairline)] bg-[var(--bg-card)] p-7 shadow-[var(--shadow-card)]">
        <div className="flex items-center justify-between text-[12px] text-[var(--text-muted)]">
          <span className="font-medium text-[var(--accent-link)]">paulgraham.com</span>
          <span>6 min read</span>
        </div>

        <h2 className="font-editorial mt-3 text-[25px] font-semibold leading-[1.2] tracking-[-0.02em] text-[var(--text-primary)]">
          The Need to Read
        </h2>

        <p className="font-editorial mt-3.5 text-[15px] leading-[1.72] text-[var(--text-secondary)]">
          Why is it so important to read well? Because{' '}
          <mark className="rp-highlight rp-highlight-style-highlight rp-highlight-yellow cursor-default">
            good writing is a way of thinking carefully, testing each claim until only durable ideas
            remain standing.
          </mark>
        </p>

        <div className="mt-4 flex items-start gap-2.5 border-l-2 border-[var(--accent-brand-border)] py-0.5 pl-3.5 text-[12.5px] leading-[1.55] text-[var(--text-secondary)]">
          <MessageSquareText
            className="mt-0.5 h-3.5 w-3.5 shrink-0 text-[var(--accent-link)]"
            aria-hidden="true"
          />
          <p>
            <span className="font-semibold text-[var(--text-primary)]">Folio note:</span> Connects
            clear reading directly to clear writing and long-term retention.
          </p>
        </div>

        <dl className="mt-6 grid grid-cols-1 gap-3.5 border-t border-[var(--border-hairline)] pt-5">
          {READING_FEATURES.map(({ icon: Icon, label, detail }) => (
            <div key={label} className="flex items-start gap-3">
              <Icon
                className="mt-0.5 h-4 w-4 shrink-0 text-[var(--accent-link)]"
                aria-hidden="true"
              />
              <div className="min-w-0">
                <dt className="text-[13px] font-semibold text-[var(--text-primary)]">{label}</dt>
                <dd className="mt-0.5 text-[12px] leading-[1.45] text-[var(--text-muted)]">
                  {detail}
                </dd>
              </div>
            </div>
          ))}
        </dl>
      </div>
    </div>
  );
}

export function SignInPage({ redirectUrl = '/queue' }: { redirectUrl?: string }) {
  const { mode } = useReaderPodAuth();
  const isMembershipFlow = redirectUrl.startsWith('/membership');

  return (
    <div className="grid min-h-dvh grid-cols-1 bg-[var(--bg-canvas)] text-[var(--text-primary)] lg:grid-cols-12">
      {/* Primary Auth Column */}
      <div className="flex min-w-0 flex-col justify-between px-5 py-6 sm:px-8 sm:py-8 lg:col-span-6">
        <header className="flex items-center justify-between gap-4">
          <a
            href="https://getreaderpod.app"
            className="rounded-lg py-0.5 focus-visible:outline-2 focus-visible:outline-offset-4 focus-visible:outline-[var(--accent-link)]"
          >
            <BrandMark />
          </a>
          <CompactThemeToggle />
        </header>

        <main
          aria-label="Sign in to ReaderPod"
          className="mx-auto my-10 w-full min-w-0 max-w-[380px] sm:my-12"
        >
          {mode !== 'clerk' && (
            <div className="mb-6 text-left">
              <h1 className="font-editorial text-[32px] font-semibold leading-[1.15] tracking-[-0.025em] text-[var(--text-primary)]">
                {isMembershipFlow ? 'Sign in to manage your plan' : 'Sign in to ReaderPod'}
              </h1>
              <p className="mt-2 text-[14px] leading-[1.55] text-[var(--text-secondary)]">
                {isMembershipFlow
                  ? 'Continue with Apple, Google, or an email code to check your membership.'
                  : 'Continue with Apple, Google, or an email code to open your library.'}
              </p>
            </div>
          )}

          <ReaderPodSignInBox redirectUrl={redirectUrl} presentation="page" />

          {isMembershipFlow && (
            <div
              data-testid="signin-membership-context"
              className="mt-6 flex items-start gap-2.5 border-t border-[var(--border-hairline)] pt-4 text-[12.5px] leading-[1.55] text-[var(--text-muted)]"
            >
              <CreditCard className="mt-0.5 h-3.5 w-3.5 shrink-0" aria-hidden="true" />
              <span>
                Sign in to view live plans and manage membership. One subscription covers iPhone,
                iPad, and Web.
              </span>
            </div>
          )}
        </main>

        <footer className="flex flex-wrap items-center justify-between gap-3 text-[12px] text-[var(--text-faint)]">
          <div className="flex flex-wrap items-center gap-3">
            <span>ReaderPod</span>
            <WebAnalyticsPreference />
          </div>
          <div className="flex items-center gap-4">
            <a
              href="https://getreaderpod.app/terms"
              target="_blank"
              rel="noopener noreferrer"
              className="transition-colors hover:text-[var(--text-secondary)]"
            >
              Terms
            </a>
            <a
              href="https://getreaderpod.app/privacy"
              target="_blank"
              rel="noopener noreferrer"
              className="transition-colors hover:text-[var(--text-secondary)]"
            >
              Privacy
            </a>
            <a
              href="https://getreaderpod.app/support"
              target="_blank"
              rel="noopener noreferrer"
              className="transition-colors hover:text-[var(--text-secondary)]"
            >
              Support
            </a>
          </div>
        </footer>
      </div>

      {/* Quiet Editorial Showcase Column (Desktop) */}
      <aside
        aria-label="About ReaderPod"
        className="hidden border-l border-[var(--border-hairline)] bg-[var(--bg-sidebar)] px-10 py-12 lg:col-span-6 lg:flex lg:items-center lg:justify-center"
      >
        {isMembershipFlow ? <MembershipContextShowcase /> : <EditorialReaderShowcase />}
      </aside>
    </div>
  );
}
