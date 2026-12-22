import React, { createContext, useCallback, useContext, useMemo, useState } from 'react';

const SIDEBAR_STORAGE_KEY = 'readerpod.sidebarOpen';

export interface SidebarContextValue {
  desktopOpen: boolean;
  setDesktopOpen: (next: boolean) => void;
  toggleDesktopSidebar: () => void;
  queueUnreadCount: number | null;
  setQueueUnreadCount: (count: number | null) => void;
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
    }),
    [desktopOpen, setDesktopOpen, toggleDesktopSidebar, queueUnreadCount],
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
  };
}
