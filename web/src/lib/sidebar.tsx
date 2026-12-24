import React, { createContext, useCallback, useContext, useMemo, useState } from 'react';

const SIDEBAR_STORAGE_KEY = 'readerpod.sidebarOpen';

/**
 * Returns true if the event target is an editable form control or inside a
 * contenteditable region (hardened for both real browsers and jsdom).
 */
export function isEditableTarget(target: EventTarget | null): boolean {
  const el =
    target instanceof Element
      ? target
      : target instanceof Node
        ? target.parentElement
        : null;
  if (!el) return false;
  const tag = el.tagName;
  if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT') return true;
  if (el instanceof HTMLElement && el.isContentEditable) return true;
  return Boolean(
    el.closest(
      '[contenteditable=""], [contenteditable="true"], [contenteditable="plaintext-only"]',
    ),
  );
}

/**
 * Canonical sidebar Notebook count: highlights + standalone article-note-only items.
 * Shared across AppShell, HighlightsPage, SearchPage, and ReaderPage so sidebar badges
 * never jump between routes.
 */
export function computeNotebookEntryCount(
  libraryItems: Array<{ id: string; note: string }>,
  annotations: Array<{ annotation: { library_item_id: string } }>,
): number {
  const annotatedItemIds = new Set(annotations.map((entry) => entry.annotation.library_item_id));
  const noteOnlyCount = libraryItems.filter(
    (item) => item.note.trim().length > 0 && !annotatedItemIds.has(item.id),
  ).length;
  return annotations.length + noteOnlyCount;
}

export interface SidebarContextValue {
  desktopOpen: boolean;
  setDesktopOpen: (next: boolean) => void;
  toggleDesktopSidebar: () => void;
  queueUnreadCount: number | null;
  setQueueUnreadCount: (count: number | null) => void;
  notebookEntryCount: number | null;
  setNotebookEntryCount: (count: number | null) => void;
}

const SidebarContext = createContext<SidebarContextValue | null>(null);

function readStoredSidebarOpen(): boolean {
  if (typeof window === 'undefined') return true;
  try {
    const raw = localStorage.getItem(SIDEBAR_STORAGE_KEY);
    if (raw === '0') return false;
    if (raw === '1') return true;
  } catch {
    // ignore storage errors
  }
  return true;
}

export function SidebarProvider({ children }: { children: React.ReactNode }) {
  const [desktopOpen, setDesktopOpenState] = useState<boolean>(readStoredSidebarOpen);
  const [queueUnreadCount, setQueueUnreadCount] = useState<number | null>(null);
  const [notebookEntryCount, setNotebookEntryCount] = useState<number | null>(null);

  const setDesktopOpen = useCallback((next: boolean) => {
    setDesktopOpenState(next);
    try {
      localStorage.setItem(SIDEBAR_STORAGE_KEY, next ? '1' : '0');
    } catch {
      // ignore storage errors
    }
  }, []);

  const toggleDesktopSidebar = useCallback(() => {
    setDesktopOpenState((prev) => {
      const next = !prev;
      try {
        localStorage.setItem(SIDEBAR_STORAGE_KEY, next ? '1' : '0');
      } catch {
        // ignore storage errors
      }
      return next;
    });
  }, []);

  const value = useMemo<SidebarContextValue>(
    () => ({
      desktopOpen,
      setDesktopOpen,
      toggleDesktopSidebar,
      queueUnreadCount,
      setQueueUnreadCount,
      notebookEntryCount,
      setNotebookEntryCount,
    }),
    [desktopOpen, setDesktopOpen, toggleDesktopSidebar, queueUnreadCount, notebookEntryCount],
  );

  return <SidebarContext.Provider value={value}>{children}</SidebarContext.Provider>;
}

/**
 * Returns shared sidebar state when mounted under `<SidebarProvider>`, or
 * falls back gracefully to isolated local state in standalone component tests.
 */
export function useSidebar(): SidebarContextValue {
  const ctx = useContext(SidebarContext);
  const [localOpen, setLocalOpen] = useState<boolean>(readStoredSidebarOpen);
  const [localUnread, setLocalUnread] = useState<number | null>(null);
  const [localNotebook, setLocalNotebook] = useState<number | null>(null);

  const setLocalDesktopOpen = useCallback((next: boolean) => {
    setLocalOpen(next);
    try {
      localStorage.setItem(SIDEBAR_STORAGE_KEY, next ? '1' : '0');
    } catch {
      // ignore
    }
  }, []);

  const toggleLocalDesktop = useCallback(() => {
    setLocalOpen((prev) => {
      const next = !prev;
      try {
        localStorage.setItem(SIDEBAR_STORAGE_KEY, next ? '1' : '0');
      } catch {
        // ignore
      }
      return next;
    });
  }, []);

  if (ctx) return ctx;

  return {
    desktopOpen: localOpen,
    setDesktopOpen: setLocalDesktopOpen,
    toggleDesktopSidebar: toggleLocalDesktop,
    queueUnreadCount: localUnread,
    setQueueUnreadCount: setLocalUnread,
    notebookEntryCount: localNotebook,
    setNotebookEntryCount: setLocalNotebook,
  };
}
