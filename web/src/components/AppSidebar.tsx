import { Link, NavLink } from 'react-router-dom';
import {
  Archive,
  BookOpenText,
  Compass,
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

  if (!desktopOpen && !mobileOpen) {
    return null;
  }

  let asidePositionClass: string;
  if (desktopOpen && mobileOpen) {
    asidePositionClass =
      'fixed inset-y-0 left-0 z-50 flex w-[268px] max-w-[82vw] shadow-2xl lg:sticky lg:top-0 lg:z-20 lg:h-screen lg:w-[248px] lg:max-w-none lg:shrink-0 lg:shadow-none';
  } else if (desktopOpen) {
    asidePositionClass =
      'hidden lg:sticky lg:top-0 lg:z-20 lg:flex lg:h-screen lg:w-[248px] lg:shrink-0';
  } else {
    asidePositionClass =
      'fixed inset-y-0 left-0 z-50 flex w-[268px] max-w-[82vw] shadow-2xl lg:hidden';
  }

  return (
    <>
      {mobileOpen && (
        <div
          aria-hidden="true"
          data-testid="sidebar-mobile-backdrop"
          onClick={onCloseMobile}
          className="fixed inset-0 z-40 bg-black/35 backdrop-blur-[1px] lg:hidden"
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
        {/* Top Brand Row + Collapse / Close Control */}
        <div className="flex items-center justify-between gap-2 px-3.5 pb-2 pt-3.5">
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
            className="hidden h-7 w-7 items-center justify-center rounded-lg text-[var(--text-muted)] transition-colors hover:bg-[var(--bg-sidebar-hover)] hover:text-[var(--text-primary)] lg:flex"
          >
            <PanelLeftClose className="h-4 w-4" />
          </button>

          <button
            type="button"
            onClick={onCloseMobile}
            aria-label="Close navigation menu"
            data-testid="sidebar-mobile-close-btn"
            className="flex h-7 w-7 items-center justify-center rounded-lg text-[var(--text-muted)] transition-colors hover:bg-[var(--bg-sidebar-hover)] hover:text-[var(--text-primary)] lg:hidden"
          >
            <X className="h-4 w-4" />
          </button>
        </div>

        {/* Primary Rail CTA: Clean full-width + Save Link */}
        <div className="px-3 pb-3.5 pt-1.5">
          <button
            type="button"
            onClick={() => {
              onCloseMobile();
              onSaveUrl();
            }}
            data-testid="sidebar-save-url"
            className="inline-flex h-9 w-full items-center justify-center gap-1.5 rounded-xl bg-[var(--text-primary)] px-3 text-[13px] font-semibold text-[var(--bg-canvas)] transition-opacity hover:opacity-90 active:scale-[0.98]"
          >
            <Plus className="h-3.5 w-3.5 stroke-[2.5]" />
            <span>Save Link</span>
          </button>
        </div>

        {/* Scrollable Navigation Sections (`iPadRootSplitView.swift`: Reading + Library) */}
        <div className="flex-1 overflow-y-auto px-2.5 pb-4">
          {/* Primary Section: READING (exact 4 canonical tabs per AGENTS.md §1) */}
          <div className="mb-1.5 px-2.5 text-[10.5px] font-semibold uppercase tracking-[0.07em] text-[var(--text-faint)]">
            Reading
          </div>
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
                    'group flex h-9 items-center justify-between gap-2.5 rounded-[10px] px-2.5 text-[13.5px] transition-all',
                    isActive
                      ? 'bg-[var(--bg-active)] font-semibold text-[var(--text-primary)] shadow-[0_1px_2px_rgba(0,0,0,0.06)] ring-1 ring-[var(--border-hairline)]'
                      : 'font-medium text-[var(--text-secondary)] hover:bg-[var(--bg-sidebar-hover)] hover:text-[var(--text-primary)]',
                  ].join(' ')
                }
              >
                {({ isActive }) => (
                  <>
                    <span className="flex min-w-0 items-center gap-2.5">
                      <Icon
                        className={[
                          'h-4 w-4 shrink-0 stroke-[1.9] transition-colors',
                          isActive
                            ? 'text-[var(--accent-link)]'
                            : 'text-[var(--text-muted)] group-hover:text-[var(--text-primary)]',
                        ].join(' ')}
                      />
                      <span className="truncate">{label}</span>
                    </span>

                    {to === '/queue' &&
                      typeof queueUnreadCount === 'number' &&
                      queueUnreadCount > 0 && (
                        <span
                          data-testid="nav-queue-count"
                          className={[
                            'inline-flex min-w-[20px] shrink-0 items-center justify-center rounded-full px-1.5 py-0.5 text-[11px] font-semibold tabular-nums leading-none',
                            isActive
                              ? 'bg-[var(--accent-link-bg)] text-[var(--accent-link)]'
                              : 'bg-[var(--bg-sidebar-control)] text-[var(--text-secondary)]',
                          ].join(' ')}
                        >
                          {queueUnreadCount}
                        </span>
                      )}

                    {to === '/search' && (
                      <kbd
                        aria-hidden="true"
                        className="font-code hidden rounded-md bg-[var(--bg-sidebar-control)]/90 px-1.5 py-0.5 text-[10px] font-medium leading-none text-[var(--text-muted)] ring-1 ring-[var(--border-hairline)] lg:inline-block"
                      >
                        /
                      </kbd>
                    )}
                  </>
                )}
              </NavLink>
            ))}
          </nav>

          {/* Secondary Section: LIBRARY (`Notebook` + `Archive` matching iPadRootSplitView.swift) */}
          <div className="mt-6">
            <div className="mb-1.5 px-2.5 text-[10.5px] font-semibold uppercase tracking-[0.07em] text-[var(--text-faint)]">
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
                      'group flex h-9 items-center justify-between gap-2.5 rounded-[10px] px-2.5 text-[13.5px] transition-all',
                      isActive
                        ? 'bg-[var(--bg-active)] font-semibold text-[var(--text-primary)] shadow-[0_1px_2px_rgba(0,0,0,0.06)] ring-1 ring-[var(--border-hairline)]'
                        : 'font-medium text-[var(--text-secondary)] hover:bg-[var(--bg-sidebar-hover)] hover:text-[var(--text-primary)]',
                    ].join(' ')
                  }
                >
                  {({ isActive }) => (
                    <>
                      <span className="flex min-w-0 items-center gap-2.5">
                        <Icon
                          className={[
                            'h-4 w-4 shrink-0 stroke-[1.9] transition-colors',
                            isActive
                              ? 'text-[var(--accent-link)]'
                              : 'text-[var(--text-muted)] group-hover:text-[var(--text-primary)]',
                          ].join(' ')}
                        />
                        <span className="truncate">{label}</span>
                      </span>

                      {to === '/highlights' &&
                        typeof notebookEntryCount === 'number' &&
                        notebookEntryCount > 0 && (
                          <span
                            data-testid="nav-notebook-count"
                            className={[
                              'inline-flex min-w-[20px] shrink-0 items-center justify-center rounded-full px-1.5 py-0.5 text-[11px] font-semibold tabular-nums leading-none',
                              isActive
                                ? 'bg-[var(--accent-link-bg)] text-[var(--accent-link)]'
                                : 'bg-[var(--bg-sidebar-control)] text-[var(--text-secondary)]',
                            ].join(' ')}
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

        {/* Bottom Pinned Footer: Theme Selector + Account Menu */}
        <div className="border-t border-[var(--border-hairline)] px-3 py-3">
          <div className="flex items-center justify-between gap-2">
            <div
              role="radiogroup"
              aria-label="Theme preference"
              className="inline-flex items-center rounded-lg bg-[var(--bg-sidebar-control)] p-0.5"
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
                      'flex h-7 w-7 items-center justify-center rounded-md transition-all',
                      active
                        ? 'bg-[var(--bg-active)] text-[var(--text-primary)] shadow-xs ring-1 ring-[var(--border-hairline)]'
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
