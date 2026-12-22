import React, { useState } from 'react';
import { Link, NavLink } from 'react-router-dom';
import {
  ChevronRight,
  Compass,
  Layers,
  Monitor,
  Moon,
  Plus,
  Rss,
  Search,
  Sun,
} from 'lucide-react';
import { BrandMark } from './BrandMark';
import { SaveUrlModal } from './SaveUrlModal';
import { ReaderPodAccountMenu } from '../lib/auth';
import { useTheme, type ThemePreference } from '../lib/theme';
import { useToast } from '../lib/toast';
import type { LibraryItem } from '../types/api';

const PRIMARY_NAV = [
  { to: '/discover', label: 'Discover', icon: Compass },
  { to: '/feeds', label: 'Feeds', icon: Rss },
  { to: '/queue', label: 'Queue', icon: Layers },
  { to: '/search', label: 'Search', icon: Search },
] as const;

const THEME_OPTIONS: Array<{ value: ThemePreference; label: string; icon: typeof Sun }> = [
  { value: 'light', label: 'Light theme', icon: Sun },
  { value: 'dark', label: 'Dark theme', icon: Moon },
  { value: 'system', label: 'System theme', icon: Monitor },
];

export interface BreadcrumbItem {
  label: string;
  to?: string;
}

interface AppShellProps {
  children: React.ReactNode;
  breadcrumbs?: BreadcrumbItem[];
  onItemSaved?: (item: LibraryItem, deduplicated: boolean) => void;
  onOpenSaveModal?: () => void;
  maxWidthClass?: string;
}

export function AppShell({
  children,
  breadcrumbs,
  onItemSaved,
  onOpenSaveModal,
  maxWidthClass = 'max-w-[960px]',
}: AppShellProps) {
  const { theme, setTheme } = useTheme();
  const { showToast } = useToast();
  const [internalSaveOpen, setInternalSaveOpen] = useState(false);

  const handleSaveTrigger = () => {
    if (onOpenSaveModal) {
      onOpenSaveModal();
    } else {
      setInternalSaveOpen(true);
    }
  };

  return (
    <div className="min-h-screen bg-[var(--bg-canvas)] text-[var(--text-primary)]">
      {/* Browser-native sticky top navigation bar (56px desktop, clean 2-row on narrow screens) */}
      <header className="sticky top-0 z-30 border-b border-[var(--border-hairline)] bg-[var(--bg-topbar)] backdrop-blur-md">
        <div className="mx-auto flex h-14 max-w-[1160px] items-center justify-between gap-3 px-4 sm:px-6">
          {/* Left: BrandMark */}
          <Link
            to="/queue"
            className="shrink-0 rounded-lg py-1 focus:outline-none focus-visible:ring-2 focus-visible:ring-[var(--accent-link)]"
          >
            <BrandMark />
          </Link>

          {/* Center: Exact 4 ReaderPod primary destinations (desktop/tablet) */}
          <nav
            aria-label="Primary navigation"
            className="hidden items-center gap-0.5 rounded-full bg-[var(--bg-control)] p-1 md:flex"
          >
            {PRIMARY_NAV.map(({ to, label, icon: Icon }) => (
              <NavLink
                key={to}
                to={to}
                data-testid={`nav-${label.toLowerCase()}`}
                className={({ isActive }) =>
                  [
                    'inline-flex items-center gap-1.5 rounded-full px-3.5 py-1.5 text-[13px] font-medium transition-all',
                    isActive
                      ? 'bg-[var(--bg-active)] text-[var(--text-primary)] shadow-xs ring-1 ring-[var(--border-hairline)]'
                      : 'text-[var(--text-secondary)] hover:text-[var(--text-primary)]',
                  ].join(' ')
                }
              >
                <Icon className="h-3.5 w-3.5 stroke-[2]" />
                <span>{label}</span>
              </NavLink>
            ))}
          </nav>

          {/* Right: Save URL + Theme toggle + Account */}
          <div className="flex shrink-0 items-center gap-2">
            <button
              type="button"
              onClick={handleSaveTrigger}
              data-testid="topbar-save-url"
              className="inline-flex h-8 items-center gap-1.5 rounded-full bg-[var(--text-primary)] px-3 text-xs font-semibold text-[var(--bg-card)] transition-opacity hover:opacity-90 active:scale-[0.97]"
            >
              <Plus className="h-3.5 w-3.5 stroke-[2.25]" />
              <span className="hidden sm:inline">Save URL</span>
              <span className="sm:hidden">Save</span>
            </button>

            <div
              role="radiogroup"
              aria-label="Theme preference"
              className="flex items-center rounded-full bg-[var(--bg-control)] p-0.5"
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
                      'flex h-7 w-7 items-center justify-center rounded-full transition-all',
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

            <ReaderPodAccountMenu />
          </div>
        </div>

        {/* Narrow/Mobile responsive horizontal tab strip (browser-native, not fake iOS tab bar) */}
        <nav
          aria-label="Mobile primary navigation"
          className="flex items-center gap-1 overflow-x-auto border-t border-[var(--border-hairline)] px-3 py-1.5 md:hidden"
        >
          {PRIMARY_NAV.map(({ to, label, icon: Icon }) => (
            <NavLink
              key={to}
              to={to}
              data-testid={`mobile-nav-${label.toLowerCase()}`}
              className={({ isActive }) =>
                [
                  'inline-flex flex-1 items-center justify-center gap-1.5 whitespace-nowrap rounded-full px-3 py-1.5 text-xs font-medium transition-colors',
                  isActive
                    ? 'bg-[var(--bg-card)] text-[var(--text-primary)] shadow-xs ring-1 ring-[var(--border-hairline)]'
                    : 'text-[var(--text-secondary)] hover:text-[var(--text-primary)]',
                ].join(' ')
              }
            >
              <Icon className="h-3.5 w-3.5" />
              <span>{label}</span>
            </NavLink>
          ))}
        </nav>
      </header>

      {/* Main Centered Grouped Canvas Workspace */}
      <main className={`mx-auto w-full ${maxWidthClass} px-4 pb-16 pt-6 sm:px-6 sm:pt-7`}>
        {breadcrumbs && breadcrumbs.length > 0 && (
          <nav
            aria-label="Breadcrumb"
            className="mb-4 flex items-center gap-1.5 text-xs font-medium text-[var(--text-muted)]"
          >
            {breadcrumbs.map((crumb, idx) => (
              <React.Fragment key={`${crumb.label}-${idx}`}>
                {idx > 0 && <ChevronRight className="h-3.5 w-3.5 text-[var(--text-faint)]" />}
                {crumb.to ? (
                  <Link
                    to={crumb.to}
                    className="text-[var(--accent-link)] transition-opacity hover:opacity-80"
                  >
                    {crumb.label}
                  </Link>
                ) : (
                  <span className="text-[var(--text-primary)]">{crumb.label}</span>
                )}
              </React.Fragment>
            ))}
          </nav>
        )}

        {children}
      </main>

      {!onOpenSaveModal && (
        <SaveUrlModal
          open={internalSaveOpen}
          onClose={() => setInternalSaveOpen(false)}
          onSaved={(savedItem, deduplicated) => {
            showToast(deduplicated ? 'Already in your library' : 'Saved to Queue');
            onItemSaved?.(savedItem, deduplicated);
          }}
        />
      )}
    </div>
  );
}
