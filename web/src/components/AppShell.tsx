import React, { useEffect, useState } from 'react';
import { Link, useLocation, useNavigate } from 'react-router-dom';
import { ChevronRight, Menu, PanelLeftOpen, Plus } from 'lucide-react';
import { AppSidebar } from './AppSidebar';
import { BrandMark } from './BrandMark';
import { SaveUrlModal } from './SaveUrlModal';
import { computeNotebookEntryCount, isEditableTarget, useSidebar } from '../lib/sidebar';
import { useToast } from '../lib/toast';
import { useApi } from '../lib/useApi';
import type { LibraryItem } from '../types/api';

export interface BreadcrumbItem {
  label: string;
  to?: string;
}

interface AppShellProps {
  children: React.ReactNode;
  header?: React.ReactNode;
  breadcrumbs?: BreadcrumbItem[];
  queueUnreadCount?: number;
  notebookEntryCount?: number;
  onItemSaved?: (item: LibraryItem, deduplicated: boolean) => void;
  onOpenSaveModal?: () => void;
  maxWidthClass?: string;
}

/**
 * Matter-inspired Desktop Left-Sidebar + Hairline Topbar + Pure Monochrome Canvas.
 *
 * - Desktop (`>= 1024px`): Crisp 212px pure-canvas left rail with 1px hairline divider,
 *   collapsible via button or `[` shortcut, ZERO top floating capsule tab bar.
 * - Optional `header` slot renders a flush 52px hairline topbar directly above content.
 * - Narrow (`< 1024px`): Compact mobile top bar opening the left sidebar as a slide-over drawer.
 */
export function AppShell({
  children,
  header,
  breadcrumbs,
  queueUnreadCount: queueUnreadCountProp,
  notebookEntryCount: notebookEntryCountProp,
  onItemSaved,
  onOpenSaveModal,
  maxWidthClass = '',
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

  // Populate live Queue unread & Notebook badges once with canonical shared formula
  useEffect(() => {
    if (typeof queueUnreadCountProp === 'number' && contextUnreadCount !== queueUnreadCountProp) {
      setQueueUnreadCount(queueUnreadCountProp);
    }
    if (typeof notebookEntryCountProp === 'number' && contextNotebookCount !== notebookEntryCountProp) {
      setNotebookEntryCount(notebookEntryCountProp);
    }

    const needsQueue = typeof queueUnreadCountProp !== 'number' && contextUnreadCount === null;
    const needsNotebook = typeof notebookEntryCountProp !== 'number' && contextNotebookCount === null;
    if (!needsQueue && !needsNotebook) return;

    let active = true;
    Promise.all([
      needsQueue
        ? api.listLibraryItems({ state: 'queue', limit: 100 }).catch(() => null)
        : Promise.resolve(null),
      needsNotebook
        ? api.listLibraryItems({ limit: 100 }).catch(() => null)
        : Promise.resolve(null),
      needsNotebook
        ? api.listAllNotebookAnnotations({ maxPages: 3 }).catch(() => null)
        : Promise.resolve(null),
    ]).then(([queueRes, allLibRes, nbRes]) => {
      if (!active) return;
      if (needsQueue && queueRes) {
        const unread = (queueRes.items || []).filter(
          (i) => i.state === 'queue' && !i.is_completed && i.progress_ratio < 0.95,
        ).length;
        setQueueUnreadCount(unread);
      }
      if (needsNotebook && nbRes) {
        setNotebookEntryCount(computeNotebookEntryCount(allLibRes?.items || [], nbRes.items || []));
      }
    });

    return () => {
      active = false;
    };
  }, [
    api,
    queueUnreadCountProp,
    notebookEntryCountProp,
    contextUnreadCount,
    contextNotebookCount,
    setQueueUnreadCount,
    setNotebookEntryCount,
  ]);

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
          className="sticky top-0 z-30 flex h-12 items-center justify-between gap-3 border-b border-[var(--border-hairline)] bg-[var(--bg-topbar)] px-3.5 backdrop-blur-md lg:hidden"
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
            className="inline-flex h-8 shrink-0 items-center gap-1.5 rounded-md border border-[var(--border-strong)] bg-[var(--bg-card)] px-2.5 text-[12px] font-medium text-[var(--text-primary)] shadow-[0_1px_2px_rgba(0,0,0,0.04)] transition-colors hover:bg-[var(--bg-subtle)] focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-[var(--accent-link)]"
          >
            <Plus className="h-3.5 w-3.5" />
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
            className="fixed left-3.5 top-2.5 z-30 hidden h-8 w-8 items-center justify-center rounded-lg border border-[var(--border-hairline)] bg-[var(--bg-card)]/95 text-[var(--text-secondary)] backdrop-blur-sm transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)] lg:flex"
          >
            <PanelLeftOpen className="h-4 w-4" />
          </button>
        )}

        {/* Optional Flush 52px Hairline Topbar — exact horizontal alignment with main workspace */}
        {header && (
          <div
            className={[
              'sticky top-12 z-20 flex h-[52px] shrink-0 items-center border-b border-[var(--border-hairline)] bg-[var(--bg-topbar)] px-4 backdrop-blur-md sm:px-7 lg:top-0 lg:px-8',
              !desktopOpen ? 'lg:pl-14' : '',
            ].join(' ')}
          >
            <div className="flex w-full min-w-0 items-center justify-between gap-3">
              {header}
            </div>
          </div>
        )}

        {/* Main Content Canvas — anchored flush with topbar & sidebar across all screen widths */}
        <main
          className={[
            'w-full flex-1 px-4 pb-16 sm:px-7 lg:px-8',
            header ? 'pt-4 sm:pt-5' : 'pt-6 sm:pt-8',
            maxWidthClass,
            !desktopOpen ? 'lg:pl-14' : '',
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
