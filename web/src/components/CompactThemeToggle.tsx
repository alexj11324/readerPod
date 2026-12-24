import { Monitor, Moon, Sun } from 'lucide-react';
import { useThemeOptional, type ThemePreference } from '../lib/theme';

const THEME_OPTIONS: ReadonlyArray<{
  value: ThemePreference;
  label: string;
  icon: typeof Sun;
}> = [
  { value: 'light', label: 'Light theme', icon: Sun },
  { value: 'dark', label: 'Dark theme', icon: Moon },
  { value: 'system', label: 'System theme', icon: Monitor },
];

export function CompactThemeToggle({ className = '' }: { className?: string }) {
  const themeCtx = useThemeOptional();
  if (!themeCtx) return null;

  const { theme, setTheme } = themeCtx;

  return (
    <div
      role="radiogroup"
      aria-label="Theme preference"
      className={[
        'inline-flex items-center rounded-lg bg-[var(--bg-subtle)] p-0.5 ring-1 ring-inset ring-[var(--border-hairline)]',
        className,
      ]
        .filter(Boolean)
        .join(' ')}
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
              'flex h-7 w-7 items-center justify-center rounded-md transition-colors focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-[var(--accent-link)]',
              active
                ? 'bg-[var(--bg-card)] text-[var(--text-primary)] shadow-[0_1px_2px_rgba(0,0,0,0.06)] ring-1 ring-[var(--border-hairline)]'
                : 'text-[var(--text-muted)] hover:text-[var(--text-primary)]',
            ].join(' ')}
          >
            <Icon className="h-3.5 w-3.5" aria-hidden="true" />
          </button>
        );
      })}
    </div>
  );
}
