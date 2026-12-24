import React, { createContext, useCallback, useContext, useEffect, useMemo, useState } from 'react';

export type ThemePreference = 'light' | 'dark' | 'system';
export type ResolvedTheme = 'light' | 'dark';
export type ReaderFontFamily = 'serif' | 'sans' | 'mono';
export type ReaderSurface = 'match' | 'light' | 'sepia' | 'dark';

export interface ReaderTypographySettings {
  fontFamily: ReaderFontFamily;
  fontSize: number; // px, 15..22
  lineHeight: number; // 1.55..1.95
  surface: ReaderSurface;
}

interface ThemeContextValue {
  theme: ThemePreference;
  resolvedTheme: ResolvedTheme;
  setTheme: (next: ThemePreference) => void;
  readerSettings: ReaderTypographySettings;
  updateReaderSettings: (patch: Partial<ReaderTypographySettings>) => void;
}

const THEME_STORAGE_KEY = 'readerpod.theme';
const TYPO_STORAGE_KEY = 'readerpod.readerTypography';

const DEFAULT_TYPO: ReaderTypographySettings = {
  fontFamily: 'serif',
  fontSize: 18,
  lineHeight: 1.78,
  surface: 'match',
};

const ThemeContext = createContext<ThemeContextValue | null>(null);

function getSystemTheme(): ResolvedTheme {
  if (typeof window === 'undefined' || !window.matchMedia) return 'light';
  return window.matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light';
}

export function ThemeProvider({ children }: { children: React.ReactNode }) {
  const [theme, setThemeState] = useState<ThemePreference>(() => {
    if (typeof window === 'undefined') return 'system';
    try {
      const saved = localStorage.getItem(THEME_STORAGE_KEY);
      if (saved === 'light' || saved === 'dark' || saved === 'system') return saved;
    } catch {
      // ignore storage failure
    }
    return 'system';
  });

  const [systemTheme, setSystemTheme] = useState<ResolvedTheme>(getSystemTheme);

  const [readerSettings, setReaderSettings] = useState<ReaderTypographySettings>(() => {
    if (typeof window === 'undefined') return DEFAULT_TYPO;
    try {
      const raw = localStorage.getItem(TYPO_STORAGE_KEY);
      if (raw) {
        const parsed = JSON.parse(raw) as Partial<ReaderTypographySettings>;
        return {
          fontFamily:
            parsed.fontFamily === 'serif' || parsed.fontFamily === 'sans' || parsed.fontFamily === 'mono'
              ? parsed.fontFamily
              : DEFAULT_TYPO.fontFamily,
          fontSize:
            typeof parsed.fontSize === 'number'
              ? Math.max(15, Math.min(22, parsed.fontSize))
              : DEFAULT_TYPO.fontSize,
          lineHeight:
            typeof parsed.lineHeight === 'number'
              ? Math.max(1.5, Math.min(2.0, parsed.lineHeight))
              : DEFAULT_TYPO.lineHeight,
          surface:
            parsed.surface === 'match' ||
            parsed.surface === 'light' ||
            parsed.surface === 'sepia' ||
            parsed.surface === 'dark'
              ? parsed.surface
              : DEFAULT_TYPO.surface,
        };
      }
    } catch {
      // ignore
    }
    return DEFAULT_TYPO;
  });

  useEffect(() => {
    if (typeof window === 'undefined' || !window.matchMedia) return;
    const mq = window.matchMedia('(prefers-color-scheme: dark)');
    const onChange = () => setSystemTheme(mq.matches ? 'dark' : 'light');
    mq.addEventListener('change', onChange);
    return () => mq.removeEventListener('change', onChange);
  }, []);

  const resolvedTheme: ResolvedTheme = theme === 'system' ? systemTheme : theme;

  useEffect(() => {
    const root = document.documentElement;
    if (resolvedTheme === 'dark') {
      root.classList.add('dark');
    } else {
      root.classList.remove('dark');
    }
  }, [resolvedTheme]);

  const setTheme = useCallback((next: ThemePreference) => {
    setThemeState(next);
    try {
      localStorage.setItem(THEME_STORAGE_KEY, next);
    } catch {
      // ignore
    }
  }, []);

  const updateReaderSettings = useCallback((patch: Partial<ReaderTypographySettings>) => {
    setReaderSettings((prev) => {
      const next = { ...prev, ...patch };
      try {
        localStorage.setItem(TYPO_STORAGE_KEY, JSON.stringify(next));
      } catch {
        // ignore
      }
      return next;
    });
  }, []);

  const value = useMemo<ThemeContextValue>(
    () => ({
      theme,
      resolvedTheme,
      setTheme,
      readerSettings,
      updateReaderSettings,
    }),
    [theme, resolvedTheme, setTheme, readerSettings, updateReaderSettings],
  );

  return <ThemeContext.Provider value={value}>{children}</ThemeContext.Provider>;
}

export function useTheme(): ThemeContextValue {
  const ctx = useContext(ThemeContext);
  if (!ctx) throw new Error('useTheme must be used inside ThemeProvider');
  return ctx;
}

export function useThemeOptional(): ThemeContextValue | null {
  return useContext(ThemeContext);
}
