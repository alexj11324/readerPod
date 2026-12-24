import { Minus, Plus } from 'lucide-react';
import {
  useTheme,
  type ReaderFontFamily,
  type ReaderSurface,
} from '../lib/theme';

const FONT_FAMILIES: Array<{ value: ReaderFontFamily; label: string; sampleClass: string }> = [
  { value: 'serif', label: 'Serif', sampleClass: 'font-editorial' },
  { value: 'sans', label: 'Sans', sampleClass: 'font-ui' },
  { value: 'mono', label: 'Mono', sampleClass: 'font-code' },
];

const SURFACES: Array<{ value: ReaderSurface; label: string; swatch: string }> = [
  { value: 'match', label: 'Auto', swatch: 'bg-gradient-to-br from-[#FFFFFF] to-[#0A0A0A]' },
  { value: 'light', label: 'Paper', swatch: 'bg-[#FFFFFF]' },
  { value: 'sepia', label: 'Sepia', swatch: 'bg-[#F3EAD8]' },
  { value: 'dark', label: 'Dark', swatch: 'bg-[#0A0A0A]' },
];

export function TypographyPopover({
  open,
  placement = 'bottom-right',
}: {
  open: boolean;
  placement?: 'bottom-right' | 'margin-left';
}) {
  const { readerSettings, updateReaderSettings, setTheme } = useTheme();

  if (!open) return null;

  const positionClass =
    placement === 'margin-left'
      ? 'right-0 top-full mt-2 lg:left-full lg:right-auto lg:top-0 lg:ml-2.5 lg:mt-0'
      : 'right-0 top-full mt-2';

  return (
    <div
      role="dialog"
      aria-label="Reader typography settings"
      data-testid="typography-popover"
      onMouseDown={(e) => e.stopPropagation()}
      className={`rp-card absolute z-40 w-[264px] p-4 shadow-[var(--shadow-popover)] ${positionClass}`}
    >
      {/* Typeface */}
      <div>
        <div className="text-[11px] font-semibold uppercase tracking-[0.04em] text-[var(--text-faint)]">
          Typeface
        </div>
        <div className="mt-2 grid grid-cols-3 gap-1.5">
          {FONT_FAMILIES.map(({ value, label, sampleClass }) => {
            const active = readerSettings.fontFamily === value;
            return (
              <button
                key={value}
                type="button"
                onClick={() => updateReaderSettings({ fontFamily: value })}
                className={[
                  'rounded-xl border px-2 py-1.5 text-xs font-medium transition-colors',
                  sampleClass,
                  active
                    ? 'border-[var(--accent-link)] bg-[var(--accent-link-bg)] text-[var(--accent-link)]'
                    : 'border-[var(--border-hairline)] text-[var(--text-secondary)] hover:bg-[var(--bg-hover)]',
                ].join(' ')}
              >
                {label}
              </button>
            );
          })}
        </div>
      </div>

      {/* Text Size */}
      <div className="mt-4">
        <div className="flex items-center justify-between">
          <span className="text-[11px] font-semibold uppercase tracking-[0.04em] text-[var(--text-faint)]">
            Text Size
          </span>
          <span className="text-xs tabular-nums text-[var(--text-muted)]">
            {readerSettings.fontSize}px
          </span>
        </div>
        <div className="mt-2 flex items-center gap-2">
          <button
            type="button"
            aria-label="Decrease font size"
            disabled={readerSettings.fontSize <= 15}
            onClick={() =>
              updateReaderSettings({ fontSize: Math.max(15, readerSettings.fontSize - 1) })
            }
            className="flex h-8 flex-1 items-center justify-center rounded-xl border border-[var(--border-hairline)] text-[var(--text-secondary)] transition-colors hover:bg-[var(--bg-hover)] disabled:opacity-40"
          >
            <Minus className="h-3.5 w-3.5" />
          </button>
          <button
            type="button"
            aria-label="Increase font size"
            disabled={readerSettings.fontSize >= 22}
            onClick={() =>
              updateReaderSettings({ fontSize: Math.min(22, readerSettings.fontSize + 1) })
            }
            className="flex h-8 flex-1 items-center justify-center rounded-xl border border-[var(--border-hairline)] text-[var(--text-secondary)] transition-colors hover:bg-[var(--bg-hover)] disabled:opacity-40"
          >
            <Plus className="h-3.5 w-3.5" />
          </button>
        </div>
      </div>

      {/* Paper Surface / Theme */}
      <div className="mt-4">
        <div className="text-[11px] font-semibold uppercase tracking-[0.04em] text-[var(--text-faint)]">
          Reading Theme
        </div>
        <div className="mt-2 grid grid-cols-4 gap-1.5">
          {SURFACES.map(({ value, label, swatch }) => {
            const active = readerSettings.surface === value;
            return (
              <button
                key={value}
                type="button"
                onClick={() => {
                  updateReaderSettings({ surface: value });
                  if (value === 'dark') setTheme('dark');
                  else if (value === 'light') setTheme('light');
                  else if (value === 'match') setTheme('system');
                }}
                className={[
                  'flex flex-col items-center gap-1 rounded-xl border p-1.5 text-[10.5px] font-medium transition-colors',
                  active
                    ? 'border-[var(--accent-link)] bg-[var(--accent-link-bg)] text-[var(--accent-link)]'
                    : 'border-[var(--border-hairline)] text-[var(--text-secondary)] hover:bg-[var(--bg-hover)]',
                ].join(' ')}
              >
                <span
                  className={[
                    'h-4 w-4 rounded-full border border-black/15 dark:border-white/20',
                    swatch,
                  ].join(' ')}
                />
                <span>{label}</span>
              </button>
            );
          })}
        </div>
      </div>
    </div>
  );
}
