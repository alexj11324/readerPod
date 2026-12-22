import React, { createContext, useCallback, useContext, useMemo, useState } from 'react';
import {
  ClerkProvider,
  SignIn as ClerkSignIn,
  UserButton as ClerkUserButton,
  useAuth as useClerkAuth,
  useUser as useClerkUser,
} from '@clerk/react';

export interface ReaderPodUser {
  id: string;
  email: string;
  fullName: string;
  initials: string;
  imageUrl?: string | null;
}

export interface AuthContextValue {
  mode: 'clerk' | 'local-dev' | 'unconfigured';
  isLoaded: boolean;
  isSignedIn: boolean;
  user: ReaderPodUser | null;
  getToken: () => Promise<string | null>;
  signOut: () => Promise<void>;
  /** Only usable when mode === 'local-dev' (DEV build with VITE_LOCAL_DEV_AUTH=true). */
  devSignIn?: () => void;
}

const AuthContext = createContext<AuthContextValue | null>(null);

const CLERK_PUBLISHABLE_KEY = (import.meta.env.VITE_CLERK_PUBLISHABLE_KEY || '').trim();

/**
 * Local dev preview auth harness is STRICTLY gated by `import.meta.env.DEV` AND
 * `VITE_LOCAL_DEV_AUTH=true`. Vite statically replaces `import.meta.env.DEV` with `false`
 * in production builds, dead-code-eliminating the local dev provider entirely.
 */
export const IS_LOCAL_DEV_AUTH_ENABLED =
  import.meta.env.DEV && import.meta.env.VITE_LOCAL_DEV_AUTH === 'true';

function ClerkAuthBridge({ children }: { children: React.ReactNode }) {
  const { isLoaded, isSignedIn, getToken, signOut } = useClerkAuth();
  const { user: clerkUser } = useClerkUser();

  const user = useMemo<ReaderPodUser | null>(() => {
    if (!clerkUser) return null;
    const email = clerkUser.primaryEmailAddress?.emailAddress || '';
    const fullName =
      clerkUser.fullName ||
      [clerkUser.firstName, clerkUser.lastName].filter(Boolean).join(' ') ||
      email.split('@')[0] ||
      'Reader';
    const initials = fullName
      .split(/\s+/)
      .slice(0, 2)
      .map((part) => part[0]?.toUpperCase() || '')
      .join('');
    return {
      id: clerkUser.id,
      email,
      fullName,
      initials: initials || 'R',
      imageUrl: clerkUser.imageUrl,
    };
  }, [clerkUser]);

  const handleGetToken = useCallback(async () => {
    try {
      return await getToken();
    } catch {
      return null;
    }
  }, [getToken]);

  const handleSignOut = useCallback(async () => {
    await signOut();
  }, [signOut]);

  const value = useMemo<AuthContextValue>(
    () => ({
      mode: 'clerk',
      isLoaded,
      isSignedIn: Boolean(isSignedIn),
      user,
      getToken: handleGetToken,
      signOut: handleSignOut,
    }),
    [isLoaded, isSignedIn, user, handleGetToken, handleSignOut],
  );

  return <AuthContext.Provider value={value}>{children}</AuthContext.Provider>;
}

function LocalDevAuthProvider({ children }: { children: React.ReactNode }) {
  const [signedIn, setSignedIn] = useState<boolean>(() => {
    if (typeof window === 'undefined') return true;
    const params = new URLSearchParams(window.location.search);
    return params.get('dev_signed_out') !== '1';
  });

  const user = useMemo<ReaderPodUser | null>(() => {
    if (!signedIn) return null;
    return {
      id: 'dev_user_readerpod',
      email: 'alex@getreaderpod.app',
      fullName: 'Alex Jiang',
      initials: 'AJ',
      imageUrl: null,
    };
  }, [signedIn]);

  const getToken = useCallback(async () => {
    return signedIn ? 'dev_local_preview_token' : null;
  }, [signedIn]);

  const signOut = useCallback(async () => {
    setSignedIn(false);
  }, []);

  const devSignIn = useCallback(() => {
    setSignedIn(true);
  }, []);

  const value = useMemo<AuthContextValue>(
    () => ({
      mode: 'local-dev',
      isLoaded: true,
      isSignedIn: signedIn,
      user,
      getToken,
      signOut,
      devSignIn,
    }),
    [signedIn, user, getToken, signOut, devSignIn],
  );

  return <AuthContext.Provider value={value}>{children}</AuthContext.Provider>;
}

function UnconfiguredAuthProvider({ children }: { children: React.ReactNode }) {
  const value = useMemo<AuthContextValue>(
    () => ({
      mode: 'unconfigured',
      isLoaded: true,
      isSignedIn: false,
      user: null,
      getToken: async () => null,
      signOut: async () => {},
    }),
    [],
  );
  return <AuthContext.Provider value={value}>{children}</AuthContext.Provider>;
}

export function ReaderPodAuthProvider({ children }: { children: React.ReactNode }) {
  if (IS_LOCAL_DEV_AUTH_ENABLED) {
    return <LocalDevAuthProvider>{children}</LocalDevAuthProvider>;
  }

  if (CLERK_PUBLISHABLE_KEY) {
    return (
      <ClerkProvider publishableKey={CLERK_PUBLISHABLE_KEY}>
        <ClerkAuthBridge>{children}</ClerkAuthBridge>
      </ClerkProvider>
    );
  }

  return <UnconfiguredAuthProvider>{children}</UnconfiguredAuthProvider>;
}

export function useReaderPodAuth(): AuthContextValue {
  const ctx = useContext(AuthContext);
  if (!ctx) {
    throw new Error('useReaderPodAuth must be used inside ReaderPodAuthProvider');
  }
  return ctx;
}

export function ReaderPodSignInBox({ redirectUrl }: { redirectUrl?: string }) {
  const { mode, devSignIn } = useReaderPodAuth();

  if (mode === 'clerk') {
    return (
      <div className="flex justify-center">
        <ClerkSignIn
          routing="hash"
          forceRedirectUrl={redirectUrl}
          appearance={{
            elements: {
              rootBox: 'w-full',
              card: 'shadow-none border border-[var(--border-hairline)] bg-[var(--bg-card)] rounded-2xl',
            },
          }}
        />
      </div>
    );
  }

  if (mode === 'local-dev' && devSignIn) {
    return (
      <div className="rp-card p-6 text-center">
        <p className="text-sm text-[var(--text-secondary)]">
          Local development preview session is signed out.
        </p>
        <button
          type="button"
          onClick={devSignIn}
          className="mt-4 inline-flex w-full items-center justify-center rounded-full bg-[var(--text-primary)] px-4 py-2.5 text-sm font-medium text-[var(--bg-card)] transition-opacity hover:opacity-90 active:scale-[0.98]"
        >
          Continue as Local Dev Reader
        </button>
      </div>
    );
  }

  return (
    <div className="rp-card p-6 text-center">
      <p className="text-sm font-medium text-[var(--text-primary)]">
        Authentication Not Configured
      </p>
      <p className="mt-2 text-xs leading-relaxed text-[var(--text-muted)]">
        Set <code className="font-code rounded bg-[var(--bg-subtle)] px-1.5 py-0.5">VITE_CLERK_PUBLISHABLE_KEY</code>{' '}
        for Clerk sign-in on <code className="font-code">clerk.getreaderpod.app</code>.
      </p>
    </div>
  );
}

export function ReaderPodAccountMenu({
  menuPlacement = 'down',
}: {
  menuPlacement?: 'up' | 'down';
} = {}) {
  const { mode, user, signOut } = useReaderPodAuth();
  const [open, setOpen] = useState(false);

  if (mode === 'clerk') {
    return (
      <div className="flex items-center">
        <ClerkUserButton
          appearance={{
            elements: {
              avatarBox: 'w-8 h-8',
            },
          }}
        />
      </div>
    );
  }

  if (!user) return null;

  const popoverPositionClass =
    menuPlacement === 'up' ? 'bottom-full right-0 mb-2' : 'top-full right-0 mt-2';

  return (
    <div className="relative">
      <button
        type="button"
        onClick={() => setOpen((v) => !v)}
        aria-expanded={open}
        aria-label="Account menu"
        title={`${user.fullName} (${user.email})`}
        className="flex h-8 w-8 items-center justify-center rounded-full bg-[var(--text-primary)] text-[11px] font-semibold text-[var(--bg-card)] transition-opacity hover:opacity-90 active:scale-95"
      >
        {user.initials}
      </button>
      {open && (
        <div
          role="menu"
          className={`absolute z-50 w-56 rounded-2xl border border-[var(--border-hairline)] bg-[var(--bg-popover)] p-2 shadow-xl ${popoverPositionClass}`}
        >
          <div className="border-b border-[var(--border-hairline)] px-2.5 pb-2 pt-1">
            <div className="truncate text-xs font-semibold text-[var(--text-primary)]">
              {user.fullName}
            </div>
            <div className="truncate text-[11px] text-[var(--text-muted)]">{user.email}</div>
          </div>
          <button
            type="button"
            role="menuitem"
            onClick={() => {
              setOpen(false);
              void signOut();
            }}
            className="mt-1 flex w-full items-center rounded-xl px-2.5 py-2 text-xs font-medium text-red-600 transition-colors hover:bg-[var(--bg-hover)] dark:text-red-400"
          >
            Sign out
          </button>
        </div>
      )}
    </div>
  );
}
