import { WebAnalyticsPreference } from './WebAnalyticsPreference';
import { Link, NavLink } from 'react-router-dom';
import {
  Archive,
  BookOpenText,
  Compass,
  CreditCard,
  Layers,
  Monitor,
  Moon,
  PanelLeftClose,
  Plus,
  Rss,
  Search,
  Sun,
  X,
} from 'lucide-react';
import { BrandMark } from './BrandMark';
import { ReaderPodAccountMenu } from '../lib/auth';
import { isBillingOriginAvailable } from '../lib/billingOrigin';
import { useTheme, type ThemePreference } from '../lib/theme';

export const PRIMARY_NAV = [
  { to: '/discover', label: 'Discover', icon: Compass },
  { to: '/feeds', label: 'Feeds', icon: Rss },
  { to: '/queue', label: 'Queue', icon: Layers },
  { to: '/search', label: 'Search', icon: Search },
] as const;

export const LIBRARY_NAV = [
  { to: '/highlights', label: 'Notebook', icon: BookOpenText },
  { to: '/archive', label: 'Archive', icon: Archive },
] as const;

const THEME_OPTIONS: Array<{ value: ThemePreference; label: string; icon: typeof Sun }> = [
  { value: 'light', label: 'Light theme', icon: Sun },
  { value: 'dark', label: 'Dark theme', icon: Moon },
  { value: 'system', label: 'System theme', icon: Monitor },
];

export interface AppSidebarProps {
  desktopOpen: boolean;
  mobileOpen: boolean;
  queueUnreadCount: number | null;
  notebookEntryCount: number | null;
  onCollapseDesktop: () => void;
  onCloseMobile: () => void;
  onSaveUrl: () => void;
}

/**
 * Canonical ReaderPod Desktop Left-Sidebar & Responsive Slide-Over Drawer,
 * aligned with ReaderPod's own `iPadRootSplitView.swift` (`Reading` + `Library`).
 *
 * - Cool Apple/iPadOS neutral rail (`#F5F5F7` Light / `#141416` Dark) with 1px hairline separation.
 * - `READING`: exact 4 canonical tabs (`Discover`, `Feeds`, `Queue`, `Search`) per AGENTS.md §1.
 * - `LIBRARY`: `Notebook` (live highlights+notes count) and `Archive`.
 * - Single mounted `<aside>` element across desktop and mobile to prevent duplicate DOM nodes.
 */
export function AppSidebar({
  desktopOpen,
  mobileOpen,
  queueUnreadCount,
  notebookEntryCount,
  onCollapseDesktop,
  onCloseMobile,
  onSaveUrl,
}: AppSidebarProps) {
  const { theme, setTheme } = useTheme();
  const showBillingLink = isBillingOriginAvailable();

  if (!desktopOpen && !mobileOpen) {
    return null;
  }

  let asidePositionClass: string;
  if (desktopOpen && mobileOpen) {
    asidePositionClass =
      'fixed inset-y-0 left-0 z-50 flex w-[252px] max-w-[82vw] shadow-2xl lg:sticky lg:top-0 lg:z-20 lg:h-screen lg:w-[212px] lg:max-w-none lg:shrink-0 lg:shadow-none';
  } else if (desktopOpen) {
    asidePositionClass =
      'hidden lg:sticky lg:top-0 lg:z-20 lg:flex lg:h-screen lg:w-[212px] lg:shrink-0';
  } else {
    asidePositionClass =
      'fixed inset-y-0 left-0 z-50 flex w-[252px] max-w-[82vw] shadow-2xl lg:hidden';
  }

  return (
    <>
      {mobileOpen && (
        <div
          aria-hidden="true"
          data-testid="sidebar-mobile-backdrop"
          onClick={onCloseMobile}
          className="fixed inset-0 z-40 bg-black/40 backdrop-blur-[2px] lg:hidden"
        />
      )}

      <aside
        aria-label="Sidebar navigation"
        data-testid="app-sidebar"
        className={[
          asidePositionClass,
          'flex-col border-r border-[var(--border-hairline)] bg-[var(--bg-sidebar)] text-[var(--text-primary)] select-none',
        ].join(' ')}
      >
        {/* Top Brand Row + Quiet Collapse Control (52px matching main topbar) */}
        <div className="flex h-[52px] items-center justify-between gap-2 px-4">
          <Link
            to="/queue"
            onClick={onCloseMobile}
            className="rounded-lg py-0.5 focus:outline-none focus-visible:ring-2 focus-visible:ring-[var(--accent-link)]"
          >
            <BrandMark />
          </Link>

          <button
            type="button"
            onClick={onCollapseDesktop}
            aria-label="Collapse sidebar"
            title="Collapse sidebar ([)"
            data-testid="sidebar-collapse-btn"
            className="hidden h-7 w-7 items-center justify-center rounded-md text-[var(--text-faint)] transition-colors hover:bg-[var(--bg-sidebar-hover)] hover:text-[var(--text-primary)] lg:flex"
          >
            <PanelLeftClose className="h-3.5 w-3.5" />
          </button>

          <button
            type="button"
            onClick={onCloseMobile}
            aria-label="Close navigation menu"
            data-testid="sidebar-mobile-close-btn"
            className="flex h-7 w-7 items-center justify-center rounded-md text-[var(--text-muted)] transition-colors hover:bg-[var(--bg-sidebar-hover)] hover:text-[var(--text-primary)] lg:hidden"
          >
            <X className="h-4 w-4" />
          </button>
        </div>

        {/* Scrollable Navigation Sections — Matter pure-white borderless rail */}
        <div className="flex-1 overflow-y-auto px-2.5 pb-4 pt-2">
          {/* Primary Section: exact 4 canonical tabs per AGENTS.md §1 */}
          <nav
            aria-label="Primary navigation"
            data-testid="sidebar-primary-nav"
            className="space-y-0.5"
          >
            {PRIMARY_NAV.map(({ to, label, icon: Icon }) => (
              <NavLink
                key={to}
                to={to}
                onClick={onCloseMobile}
                data-testid={`nav-${label.toLowerCase()}`}
                className={({ isActive }) =>
                  [
                    'group flex h-[34px] items-center justify-between gap-2 rounded-lg px-2.5 text-[13.5px] transition-colors',
                    isActive
                      ? 'bg-[var(--bg-subtle)] font-semibold text-[var(--text-primary)]'
                      : 'font-normal text-[var(--text-secondary)] hover:bg-[var(--bg-sidebar-hover)] hover:text-[var(--text-primary)]',
                  ].join(' ')
                }
              >
                {({ isActive }) => (
                  <>
                    <span className="flex min-w-0 items-center gap-2.5">
                      <Icon
                        className={[
                          'h-[15px] w-[15px] shrink-0 transition-colors',
                          isActive
                            ? 'stroke-[2.2] text-[var(--text-primary)]'
                            : 'stroke-[1.7] text-[var(--text-muted)] group-hover:text-[var(--text-primary)]',
                        ].join(' ')}
                      />
                      <span className="truncate">{label}</span>
                    </span>

                    {to === '/queue' &&
                      typeof queueUnreadCount === 'number' &&
                      queueUnreadCount > 0 && (
                        <span
                          data-testid="nav-queue-count"
                          className="shrink-0 text-[11.5px] font-medium tabular-nums text-[var(--text-muted)]"
                        >
                          {queueUnreadCount}
                        </span>
                      )}
                  </>
                )}
              </NavLink>
            ))}
          </nav>

          {/* Secondary Section: Library (`Notebook` + `Archive`) */}
          <div className="mt-6">
            <div className="mb-1.5 px-2.5 text-[11.5px] font-medium text-[var(--text-faint)]">
              Library
            </div>
            <nav
              aria-label="Library navigation"
              data-testid="sidebar-library-nav"
              className="space-y-0.5"
            >
              {LIBRARY_NAV.map(({ to, label, icon: Icon }) => (
                <NavLink
                  key={to}
                  to={to}
                  onClick={onCloseMobile}
                  data-testid={`nav-${label.toLowerCase()}`}
                  className={({ isActive }) =>
                    [
                      'group flex h-[34px] items-center justify-between gap-2 rounded-lg px-2.5 text-[13.5px] transition-colors',
                      isActive
                        ? 'bg-[var(--bg-subtle)] font-semibold text-[var(--text-primary)]'
                        : 'font-normal text-[var(--text-secondary)] hover:bg-[var(--bg-sidebar-hover)] hover:text-[var(--text-primary)]',
                    ].join(' ')
                  }
                >
                  {({ isActive }) => (
                    <>
                      <span className="flex min-w-0 items-center gap-2.5">
                        <Icon
                          className={[
                            'h-[15px] w-[15px] shrink-0 transition-colors',
                            isActive
                              ? 'stroke-[2.2] text-[var(--text-primary)]'
                              : 'stroke-[1.7] text-[var(--text-muted)] group-hover:text-[var(--text-primary)]',
                          ].join(' ')}
                        />
                        <span className="truncate">{label}</span>
                      </span>

                      {to === '/highlights' &&
                        typeof notebookEntryCount === 'number' &&
                        notebookEntryCount > 0 && (
                          <span
                            data-testid="nav-notebook-count"
                            className="shrink-0 text-[11.5px] font-medium tabular-nums text-[var(--text-muted)]"
                          >
                            {notebookEntryCount}
                          </span>
                        )}
                    </>
                  )}
                </NavLink>
              ))}
            </nav>
          </div>
        </div>

        {/* Bottom Quiet Footer: Subtle Save Link + Plans + Borderless Theme & Account */}
        <div className="border-t border-[var(--border-hairline)] px-3 py-3 space-y-2">
          <WebAnalyticsPreference />
          <button
            type="button"
            onClick={() => {
              onCloseMobile();
              onSaveUrl();
            }}
            data-testid="sidebar-save-url"
            className="inline-flex h-8 w-full items-center justify-center gap-1.5 rounded-lg border border-[var(--border-strong)] bg-[var(--bg-card)] px-3 text-[12.5px] font-medium text-[var(--text-primary)] shadow-[0_1px_2px_rgba(0,0,0,0.04)] transition-colors hover:bg-[var(--bg-subtle)] active:scale-[0.99] focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-[var(--accent-link)]"
          >
            <Plus className="h-3.5 w-3.5 stroke-[2]" />
            <span>Save Link</span>
          </button>

          {showBillingLink && (
            <NavLink
              to="/membership"
              onClick={onCloseMobile}
              data-testid="sidebar-membership-link"
              className={({ isActive }) =>
                [
                  'group flex h-7 items-center gap-2 rounded-md px-2 text-[12px] transition-colors focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-[var(--accent-link)]',
                  isActive
                    ? 'font-semibold text-[var(--text-primary)]'
                    : 'font-normal text-[var(--text-muted)] hover:bg-[var(--bg-sidebar-hover)] hover:text-[var(--text-primary)]',
                ].join(' ')
              }
            >
              <CreditCard className="h-3.5 w-3.5 shrink-0" aria-hidden="true" />
              <span className="truncate">Plans &amp; billing</span>
            </NavLink>
          )}

          <div className="flex items-center justify-between gap-2 pt-0.5">
            <div
              role="radiogroup"
              aria-label="Theme preference"
              className="inline-flex items-center rounded-lg bg-[var(--bg-subtle)] p-0.5 ring-1 ring-inset ring-[var(--border-hairline)]"
            >
              {THEME_OPTIONS.map(({ value, label, icon: Icon }) => {
                const active = theme === value;
                return (
                  <button
                    key={value}
                    type="button"
                    role="radio"
                    aria-checked={active}
                    aria-label={label}
                    title={label}
                    data-testid={`theme-toggle-${value}`}
                    onClick={() => setTheme(value)}
                    className={[
                      'flex h-6 w-7 items-center justify-center rounded-[5px] transition-all focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-[var(--accent-link)]',
                      active
                        ? 'bg-[var(--bg-card)] text-[var(--text-primary)] shadow-[0_1px_2px_rgba(0,0,0,0.08)] ring-1 ring-black/[0.06] dark:bg-[var(--bg-active)] dark:ring-white/[0.10]'
                        : 'text-[var(--text-muted)] hover:text-[var(--text-primary)]',
                    ].join(' ')}
                  >
                    <Icon className="h-3.5 w-3.5" />
                  </button>
                );
              })}
            </div>

            <ReaderPodAccountMenu menuPlacement="up" />
          </div>
        </div>
      </aside>
    </>
  );
}
