import React, { createContext, useCallback, useContext, useMemo, useRef, useState } from 'react';

export interface ToastOptions {
  actionLabel?: string;
  onAction?: () => void | Promise<void>;
}

interface ToastItem {
  id: number;
  message: string;
  actionLabel?: string;
  onAction?: () => void | Promise<void>;
}

interface ToastContextValue {
  showToast: (message: string, options?: ToastOptions) => void;
}

const ToastContext = createContext<ToastContextValue | null>(null);

export function ToastProvider({ children }: { children: React.ReactNode }) {
  const [toast, setToast] = useState<ToastItem | null>(null);
  const timerRef = useRef<number | null>(null);
  const nextIdRef = useRef(1);

  const showToast = useCallback((message: string, options?: ToastOptions) => {
    if (timerRef.current !== null) {
      window.clearTimeout(timerRef.current);
    }
    const id = nextIdRef.current++;
    setToast({
      id,
      message,
      actionLabel: options?.actionLabel,
      onAction: options?.onAction,
    });
    const durationMs = options?.actionLabel ? 4200 : 2400;
    timerRef.current = window.setTimeout(() => {
      setToast((current) => (current?.id === id ? null : current));
      timerRef.current = null;
    }, durationMs);
  }, []);

  const value = useMemo<ToastContextValue>(() => ({ showToast }), [showToast]);

  return (
    <ToastContext.Provider value={value}>
      {children}
      {toast && (
        <div
          role="status"
          aria-live="polite"
          data-testid="readerpod-toast"
          className="pointer-events-none fixed bottom-6 left-1/2 z-50 -translate-x-1/2"
        >
          <div className="pointer-events-auto flex items-center gap-3 rounded-full bg-[var(--toast-bg)] px-4 py-2 text-xs font-medium text-[var(--toast-fg)] shadow-[var(--shadow-popover)] ring-1 ring-white/10">
            <span>{toast.message}</span>
            {toast.actionLabel && toast.onAction && (
              <button
                type="button"
                onClick={() => {
                  const action = toast.onAction;
                  setToast(null);
                  if (timerRef.current !== null) {
                    window.clearTimeout(timerRef.current);
                    timerRef.current = null;
                  }
                  void action?.();
                }}
                className="font-semibold text-[var(--toast-action)] transition-opacity hover:opacity-80"
              >
                {toast.actionLabel}
              </button>
            )}
          </div>
        </div>
      )}
    </ToastContext.Provider>
  );
}

export function useToast(): ToastContextValue {
  const ctx = useContext(ToastContext);
  if (!ctx) throw new Error('useToast must be used inside ToastProvider');
  return ctx;
}
