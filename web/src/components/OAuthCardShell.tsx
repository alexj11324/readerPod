import type React from 'react';
import { CompactThemeToggle } from './CompactThemeToggle';

interface OAuthCardShellProps {
  children: React.ReactNode;
  maxWidthClass?: string;
  contextLabel?: string;
  cardTestId?: string;
}

/**
 * Shared desktop-grade OAuth card frame for `/oauth/authorize` and `/oauth/callback`.
 * Uses a calm neutral backdrop, a single hairline-bordered card with whisper elevation,
 * a subtle top context bar, and a quiet legal/protocol footer strip below the card.
 */
export function OAuthCardShell({
  children,
  maxWidthClass = 'max-w-[820px]',
  contextLabel = 'Authorize with ReaderPod',
  cardTestId,
}: OAuthCardShellProps) {
  return (
    <div className="flex min-h-dvh flex-col items-center justify-center bg-[var(--bg-canvas)] px-4 py-6 sm:px-6 sm:py-12">
      <div
        data-testid={cardTestId}
        className={[
          'w-full overflow-hidden rounded-2xl border border-[var(--border-hairline)] bg-[var(--bg-card)] shadow-[var(--shadow-card)]',
          maxWidthClass,
        ].join(' ')}
      >
        <div className="flex items-center justify-between gap-3 border-b border-[var(--border-hairline)] px-5 py-3 sm:px-9 sm:py-3.5">
          <div className="flex min-w-0 items-center gap-2.5">
            <img
              src="/app-icon.png"
              alt=""
              aria-hidden="true"
              width={18}
              height={18}
              className="h-[18px] w-[18px] shrink-0 rounded-[4px] object-cover ring-1 ring-black/8 dark:ring-white/12"
            />
            <span className="truncate text-[13px] font-medium text-[var(--text-secondary)]">
              {contextLabel}
            </span>
          </div>
          <CompactThemeToggle />
        </div>

        {children}
      </div>

      <footer
        data-testid="oauth-meta-strip"
        className={[
          'mt-3.5 flex w-full items-center justify-between gap-3 px-1 text-[12px] text-[var(--text-faint)]',
          maxWidthClass,
        ].join(' ')}
      >
        <span>ReaderPod · OAuth 2.0 + PKCE</span>
        <div className="flex shrink-0 items-center gap-4">
          <a
            href="https://getreaderpod.app/privacy"
            target="_blank"
            rel="noopener noreferrer"
            className="transition-colors hover:text-[var(--text-secondary)]"
          >
            Privacy
          </a>
          <a
            href="https://getreaderpod.app/terms"
            target="_blank"
            rel="noopener noreferrer"
            className="transition-colors hover:text-[var(--text-secondary)]"
          >
            Terms
          </a>
          <a
            href="https://getreaderpod.app/support"
            target="_blank"
            rel="noopener noreferrer"
            className="transition-colors hover:text-[var(--text-secondary)]"
          >
            Support
          </a>
        </div>
      </footer>
    </div>
  );
}
