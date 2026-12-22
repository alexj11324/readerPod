import React, { useEffect, useState } from 'react';
import { Link, useLocation, useNavigate } from 'react-router-dom';
import { ChevronRight, Menu, PanelLeftOpen, Plus } from 'lucide-react';
import { AppSidebar } from './AppSidebar';
import { BrandMark } from './BrandMark';
import { SaveUrlModal } from './SaveUrlModal';
import { isEditableTarget, useSidebar } from '../lib/sidebar';
import { useToast } from '../lib/toast';
import { useApi } from '../lib/useApi';
import type { LibraryItem } from '../types/api';

export interface BreadcrumbItem {
  label: string;
  to?: string;
}

interface AppShellProps {
  children: React.ReactNode;
  breadcrumbs?: BreadcrumbItem[];
  queueUnreadCount?: number;
  notebookEntryCount?: number;
  onItemSaved?: (item: LibraryItem, deduplicated: boolean) => void;
  onOpenSaveModal?: () => void;
  maxWidthClass?: string;
}

/**
 * Industry-standard Desktop Left-Sidebar + Main Content Canvas layout.
 *
 * - Desktop (`>= 1024px`): Fixed/sticky 248px cool-neutral left sidebar rail,
 *   collapsible via button or `[` shortcut, ZERO top floating capsule tab bar.
 * - Narrow (`< 1024px`): Clean compact mobile top bar (`Menu` + brand + `+ Save URL`)
 *   opening the left sidebar as a slide-over drawer.
 */
export function AppShell({
  children,
  breadcrumbs,
  queueUnreadCount: queueUnreadCountProp,
  notebookEntryCount: notebookEntryCountProp,
  onItemSaved,
  onOpenSaveModal,
  maxWidthClass = 'max-w-[900px]',
}: AppShellProps) {
  const api = useApi();
  const navigate = useNavigate();
  const location = useLocation();
  const { showToast } = useToast();
  const {
    desktopOpen,
    setDesktopOpen,
    toggleDesktopSidebar,
    queueUnreadCount: contextUnreadCount,
    setQueueUnreadCount,
    notebookEntryCount: contextNotebookCount,
    setNotebookEntryCount,
  } = useSidebar();

  const [mobileOpen, setMobileOpen] = useState(false);
  const [internalSaveOpen, setInternalSaveOpen] = useState(false);

  const effectiveQueueUnread =
    typeof queueUnreadCountProp === 'number' ? queueUnreadCountProp : contextUnreadCount;
  const effectiveNotebookCount =
    typeof notebookEntryCountProp === 'number' ? notebookEntryCountProp : contextNotebookCount;

  // Close mobile drawer automatically on route change
  useEffect(() => {
    setMobileOpen(false);
  }, [location.pathname, location.search]);

  // Populate live Queue unread badge once if this page didn't already supply it
  useEffect(() => {
    if (typeof queueUnreadCountProp === 'number') {
      if (contextUnreadCount !== queueUnreadCountProp) {
        setQueueUnreadCount(queueUnreadCountProp);
      }
      return;
    }
    if (contextUnreadCount !== null) return;

    let active = true;
    api
      .listLibraryItems({ state: 'queue', limit: 100 })
      .then((res) => {
        if (!active) return;
        const unread = (res.items || []).filter(
          (i) => !i.is_completed && i.progress_ratio < 0.95,
        ).length;
        setQueueUnreadCount(unread);
      })
      .catch(() => {
        // Silent best-effort badge count; never block page rendering
      });

    return () => {
      active = false;
    };
  }, [api, queueUnreadCountProp, contextUnreadCount, setQueueUnreadCount]);

  // Populate live Notebook entry badge once if this page didn't already supply it
  useEffect(() => {
    if (typeof notebookEntryCountProp === 'number') {
      if (contextNotebookCount !== notebookEntryCountProp) {
        setNotebookEntryCount(notebookEntryCountProp);
      }
      return;
    }
    if (contextNotebookCount !== null) return;

    let active = true;
    api
      .listAllNotebookAnnotations({ maxPages: 3 })
      .then((res) => {
        if (!active) return;
        setNotebookEntryCount((res.items || []).length);
      })
      .catch(() => {
        // Silent best-effort badge count; never block page rendering
      });

    return () => {
      active = false;
    };
  }, [api, notebookEntryCountProp, contextNotebookCount, setNotebookEntryCount]);

  // Global keyboard shortcuts: `[` toggles sidebar, `/` or Cmd/Ctrl+K jumps to Search, Esc closes mobile drawer
  useEffect(() => {
    const focusOrNavigateSearch = () => {
      if (location.pathname === '/search') {
        const input = document.querySelector<HTMLInputElement>(
          '[data-testid="search-library-input"]',
        );
        input?.focus();
      } else {
        navigate('/search', { state: { focusSearch: true } });
      }
    };

    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape' && mobileOpen) {
        setMobileOpen(false);
        return;
      }

      if (e.isComposing || e.defaultPrevented || isEditableTarget(e.target)) {
        return;
      }

      if ((e.metaKey || e.ctrlKey) && !e.altKey && e.key.toLowerCase() === 'k') {
        e.preventDefault();
        focusOrNavigateSearch();
        return;
      }

      if (e.metaKey || e.ctrlKey || e.altKey) {
        return;
      }

      if (e.key === '[') {
        e.preventDefault();
        if (typeof window !== 'undefined' && window.innerWidth < 1024) {
          setMobileOpen((v) => !v);
        } else {
          toggleDesktopSidebar();
        }
      } else if (e.key === '/') {
        e.preventDefault();
        focusOrNavigateSearch();
      }
    };

    window.addEventListener('keydown', onKeyDown);
    return () => window.removeEventListener('keydown', onKeyDown);
  }, [location.pathname, mobileOpen, navigate, toggleDesktopSidebar]);

  const handleSaveTrigger = () => {
    if (onOpenSaveModal) {
      onOpenSaveModal();
    } else {
      setInternalSaveOpen(true);
    }
  };

  return (
    <div className="flex min-h-screen bg-[var(--bg-canvas)] text-[var(--text-primary)]">
      {/* Desktop Left Sidebar + Narrow Slide-Over Drawer */}
      <AppSidebar
        desktopOpen={desktopOpen}
        mobileOpen={mobileOpen}
        queueUnreadCount={effectiveQueueUnread}
        notebookEntryCount={effectiveNotebookCount}
        onCollapseDesktop={() => setDesktopOpen(false)}
        onCloseMobile={() => setMobileOpen(false)}
        onSaveUrl={handleSaveTrigger}
      />

      {/* Right Workspace Column */}
      <div className="relative flex min-w-0 flex-1 flex-col">
        {/* Compact Mobile Top Bar (< 1024px ONLY — zero top bar on desktop) */}
        <header
          data-testid="mobile-topbar"
          className="sticky top-0 z-30 flex h-13 items-center justify-between gap-3 border-b border-[var(--border-hairline)] bg-[var(--bg-topbar)] px-3.5 backdrop-blur-md lg:hidden"
        >
          <div className="flex min-w-0 items-center gap-2.5">
            <button
              type="button"
              onClick={() => setMobileOpen(true)}
              aria-label="Open navigation menu"
              aria-expanded={mobileOpen}
              data-testid="mobile-menu-button"
              className="flex h-8 w-8 shrink-0 items-center justify-center rounded-lg text-[var(--text-secondary)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]"
            >
              <Menu className="h-5 w-5" />
            </button>
            <Link
              to="/queue"
              className="shrink-0 rounded-lg py-1 focus:outline-none focus-visible:ring-2 focus-visible:ring-[var(--accent-link)]"
            >
              <BrandMark />
            </Link>
          </div>

          <button
            type="button"
            onClick={handleSaveTrigger}
            data-testid="mobile-save-url"
            className="inline-flex h-8 shrink-0 items-center gap-1 rounded-full bg-[var(--text-primary)] px-3 text-xs font-semibold text-[var(--bg-canvas)] transition-opacity hover:opacity-90 active:scale-[0.97]"
          >
            <Plus className="h-3.5 w-3.5 stroke-[2.25]" />
            <span>Save Link</span>
          </button>
        </header>

        {/* Desktop Re-Expand Sidebar Trigger (only when collapsed on >= 1024px) */}
        {!desktopOpen && (
          <button
            type="button"
            onClick={() => setDesktopOpen(true)}
            aria-label="Expand sidebar"
            title="Show sidebar ([)"
            data-testid="sidebar-expand-btn"
            className="fixed left-4 top-4 z-20 hidden h-8 w-8 items-center justify-center rounded-lg border border-[var(--border-hairline)] bg-[var(--bg-card)]/95 text-[var(--text-secondary)] shadow-xs backdrop-blur-sm transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)] lg:flex"
          >
            <PanelLeftOpen className="h-4 w-4" />
          </button>
        )}

        {/* Main Content Canvas */}
        <main
          className={[
            'mx-auto w-full flex-1 px-4 pb-16 pt-6 sm:px-8 sm:pt-8',
            maxWidthClass,
            !desktopOpen ? 'lg:pl-16' : '',
          ].join(' ')}
        >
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
      </div>

      {!onOpenSaveModal && (
        <SaveUrlModal
          open={internalSaveOpen}
          onClose={() => setInternalSaveOpen(false)}
          onSaved={(savedItem, deduplicated) => {
            showToast(deduplicated ? 'Already in your library' : 'Saved to Queue');
            if (!deduplicated && typeof contextUnreadCount === 'number') {
              setQueueUnreadCount(contextUnreadCount + 1);
            }
            onItemSaved?.(savedItem, deduplicated);
          }}
        />
      )}
    </div>
  );
}
