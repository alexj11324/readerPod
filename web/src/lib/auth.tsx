import React, {
  createContext,
  useCallback,
  useContext,
  useEffect,
  useMemo,
  useRef,
  useState,
} from 'react';
import {
  ClerkProvider,
  SignIn as ClerkSignIn,
  UserButton as ClerkUserButton,
  useAuth as useClerkAuth,
  useUser as useClerkUser,
} from '@clerk/react';
import { CreditCard, LogOut, Mail, ShieldCheck } from 'lucide-react';
import { isBillingOriginAvailable } from './billingOrigin';
import { useThemeOptional, type ResolvedTheme } from './theme';

export { isBillingOriginAvailable };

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

function clerkPalette(resolvedTheme: ResolvedTheme, surface: 'canvas' | 'card') {
  if (resolvedTheme === 'dark') {
    const bg = surface === 'canvas' ? '#0A0A0A' : '#141414';
    return {
      colorPrimary: '#FFFFFF',
      colorPrimaryForeground: '#0A0A0A',
      colorBackground: bg,
      colorForeground: '#FAFAFA',
      colorMuted: '#1A1A1A',
      colorMutedForeground: '#8A8A8A',
      colorInput: '#141414',
      colorInputForeground: '#FAFAFA',
      colorBorder: 'rgba(255, 255, 255, 0.12)',
      colorNeutral: '#FAFAFA',
      colorRing: 'rgba(255, 255, 255, 0.30)',
      colorDanger: '#FCA5A5',
      colorSuccess: '#86EFAC',
      colorWarning: '#D4D4D4',
      buttonBorder: '1px solid rgba(255, 255, 255, 0.14)',
      buttonHoverBg: 'rgba(255, 255, 255, 0.08)',
      inputBg: '#141414',
      inputBorder: '1px solid rgba(255, 255, 255, 0.16)',
      primaryBg: '#FFFFFF',
      primaryHoverBg: '#E5E5E5',
      primaryFg: '#0A0A0A',
    };
  }

  return {
    colorPrimary: '#0A0A0A',
    colorPrimaryForeground: '#FFFFFF',
    colorBackground: '#FFFFFF',
    colorForeground: '#0A0A0A',
    colorMuted: '#F5F5F5',
    colorMutedForeground: '#666666',
    colorInput: '#FFFFFF',
    colorInputForeground: '#0A0A0A',
    colorBorder: 'rgba(0, 0, 0, 0.12)',
    colorNeutral: '#0A0A0A',
    colorRing: 'rgba(0, 0, 0, 0.24)',
    colorDanger: '#B91C1C',
    colorSuccess: '#15803D',
    colorWarning: '#404040',
    buttonBorder: '1px solid rgba(0, 0, 0, 0.13)',
    buttonHoverBg: '#F5F5F5',
    inputBg: '#FFFFFF',
    inputBorder: '1px solid rgba(0, 0, 0, 0.15)',
    primaryBg: '#0A0A0A',
    primaryHoverBg: '#262626',
    primaryFg: '#FFFFFF',
  };
}

function buildClerkProviderAppearance(resolvedTheme: ResolvedTheme) {
  const palette = clerkPalette(resolvedTheme, 'card');
  return {
    options: {
      logoPlacement: 'none' as const,
      socialButtonsVariant: 'blockButton' as const,
      socialButtonsPlacement: 'top' as const,
      termsPageUrl: 'https://getreaderpod.app/terms',
      privacyPageUrl: 'https://getreaderpod.app/privacy',
      helpPageUrl: 'https://getreaderpod.app/support',
    },
    variables: {
      fontFamily: "'Inter', -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif",
      fontFamilyButtons: "'Inter', -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif",
      fontFamilyMono: "'SF Mono', ui-monospace, SFMono-Regular, Menlo, monospace",
      borderRadius: '0.75rem',
      colorPrimary: palette.colorPrimary,
      colorPrimaryForeground: palette.colorPrimaryForeground,
      colorBackground: palette.colorBackground,
      colorForeground: palette.colorForeground,
      colorMuted: palette.colorMuted,
      colorMutedForeground: palette.colorMutedForeground,
      colorInput: palette.colorInput,
      colorInputForeground: palette.colorInputForeground,
      colorBorder: palette.colorBorder,
      colorNeutral: palette.colorNeutral,
      colorRing: palette.colorRing,
      colorDanger: palette.colorDanger,
      colorSuccess: palette.colorSuccess,
      colorWarning: palette.colorWarning,
    },
  };
}

function buildSignInAppearance(
  resolvedTheme: ResolvedTheme,
  presentation: 'page' | 'embedded',
) {
  const palette = clerkPalette(resolvedTheme, presentation === 'page' ? 'canvas' : 'card');
  const isPage = presentation === 'page';

  return {
    options: {
      elevation: 'flush' as const,
      logoPlacement: 'none' as const,
      socialButtonsVariant: 'blockButton' as const,
      socialButtonsPlacement: 'top' as const,
      termsPageUrl: 'https://getreaderpod.app/terms',
      privacyPageUrl: 'https://getreaderpod.app/privacy',
      helpPageUrl: 'https://getreaderpod.app/support',
    },
    variables: {
      fontFamily: "'Inter', -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif",
      fontFamilyButtons: "'Inter', -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif",
      fontFamilyMono: "'SF Mono', ui-monospace, SFMono-Regular, Menlo, monospace",
      borderRadius: '0.75rem',
      colorPrimary: palette.colorPrimary,
      colorPrimaryForeground: palette.colorPrimaryForeground,
      colorBackground: palette.colorBackground,
      colorForeground: palette.colorForeground,
      colorMuted: palette.colorMuted,
      colorMutedForeground: palette.colorMutedForeground,
      colorInput: palette.colorInput,
      colorInputForeground: palette.colorInputForeground,
      colorBorder: palette.colorBorder,
      colorNeutral: palette.colorNeutral,
      colorRing: palette.colorRing,
      colorDanger: palette.colorDanger,
      colorSuccess: palette.colorSuccess,
      colorWarning: palette.colorWarning,
    },
    elements: {
      rootBox: {
        width: '100%',
        minWidth: 0,
      },
      cardBox: {
        width: '100%',
        minWidth: 0,
        overflow: 'visible',
        boxShadow: 'none',
        border: 0,
        background: 'transparent',
      },
      card: {
        background: 'transparent',
        boxShadow: 'none',
        border: 0,
        padding: 0,
        gap: isPage ? '1.375rem' : '1.125rem',
        overflow: 'visible',
      },
      header: {
        textAlign: 'left',
        alignItems: 'flex-start',
        gap: '0.375rem',
      },
      headerTitle: {
        fontSize: isPage ? '1.75rem' : '1.125rem',
        lineHeight: 1.2,
        letterSpacing: isPage ? '-0.028em' : '-0.02em',
        fontWeight: 600,
        color: palette.colorForeground,
      },
      headerSubtitle: {
        fontSize: '0.875rem',
        lineHeight: 1.5,
        color: palette.colorMutedForeground,
      },
      socialButtons: {
        display: 'grid',
        gridTemplateColumns: 'minmax(0, 1fr)',
        gap: '0.625rem',
      },
      socialButtonsBlockButton: {
        minHeight: '2.75rem',
        borderRadius: '0.75rem',
        border: palette.buttonBorder,
        backgroundColor: palette.inputBg,
        color: palette.colorForeground,
        boxShadow: 'none',
        fontSize: '0.875rem',
        fontWeight: 500,
        transition: 'background-color 150ms ease, border-color 150ms ease',
        '&:hover': {
          backgroundColor: palette.buttonHoverBg,
        },
      },
      socialButtonsBlockButtonText: {
        fontWeight: 500,
        fontSize: '0.875rem',
        color: palette.colorForeground,
      },
      dividerLine: {
        backgroundColor: palette.colorBorder,
      },
      dividerText: {
        fontSize: '0.75rem',
        textTransform: 'lowercase',
        color: palette.colorMutedForeground,
      },
      formFieldLabel: {
        fontSize: '0.8125rem',
        fontWeight: 500,
        color: palette.colorForeground,
      },
      formFieldInput: {
        minHeight: '2.75rem',
        borderRadius: '0.75rem',
        border: palette.inputBorder,
        backgroundColor: palette.inputBg,
        color: palette.colorInputForeground,
        fontSize: '0.9375rem',
        boxShadow: 'none',
      },
      otpCodeFieldInput: {
        borderRadius: '0.625rem',
        border: palette.inputBorder,
        backgroundColor: palette.inputBg,
        color: palette.colorInputForeground,
        fontVariantNumeric: 'tabular-nums',
      },
      formButtonPrimary: {
        minHeight: '2.75rem',
        borderRadius: '0.75rem',
        backgroundColor: palette.primaryBg,
        color: palette.primaryFg,
        boxShadow: 'none',
        fontSize: '0.875rem',
        fontWeight: 600,
        transition: 'opacity 150ms ease',
        '&:hover': {
          backgroundColor: palette.primaryHoverBg,
        },
        '&::after': {
          backgroundImage: 'none !important',
          boxShadow: 'none',
        },
      },
      footer: {
        background: 'transparent',
        border: 0,
        boxShadow: 'none',
        padding: 0,
        marginTop: '0.25rem',
      },
      footerAction: {
        background: 'transparent',
        boxShadow: 'none',
        paddingInline: 0,
        justifyContent: 'flex-start',
      },
      footerActionText: {
        fontSize: '0.8125rem',
        color: palette.colorMutedForeground,
      },
      footerActionLink: {
        fontSize: '0.8125rem',
        fontWeight: 600,
        color: palette.colorForeground,
        textDecoration: 'underline',
        textUnderlineOffset: '3px',
      },
      identityPreview: {
        borderRadius: '0.75rem',
        border: palette.buttonBorder,
        backgroundColor: palette.colorMuted,
      },
      alert: {
        borderRadius: '0.75rem',
      },
    },
  };
}

const CLERK_LOCALIZATION = {
  signIn: {
    start: {
      title: 'Sign in to ReaderPod',
      subtitle: 'Continue with Apple, Google, or an email code.',
    },
    emailCode: {
      title: 'Check your email',
      subtitle: 'Enter the 6-digit verification code sent to {{identifier}}.',
    },
  },
  signUp: {
    start: {
      title: 'Create your ReaderPod account',
      subtitle: 'New accounts include a complimentary 7-day trial, no card required.',
    },
    emailCode: {
      title: 'Verify your email',
      subtitle: 'Enter the 6-digit verification code sent to {{identifier}}.',
    },
  },
  socialButtonsBlockButtonManyInView: 'Continue with {{provider|titleize}}',
  dividerText: 'or',
  formButtonPrimary: 'Continue with email',
};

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
  const themeCtx = useThemeOptional();
  const resolvedTheme: ResolvedTheme = themeCtx?.resolvedTheme ?? 'light';
  const providerAppearance = useMemo(
    () => buildClerkProviderAppearance(resolvedTheme),
    [resolvedTheme],
  );

  if (IS_LOCAL_DEV_AUTH_ENABLED) {
    return <LocalDevAuthProvider>{children}</LocalDevAuthProvider>;
  }

  if (CLERK_PUBLISHABLE_KEY) {
    return (
      <ClerkProvider
        publishableKey={CLERK_PUBLISHABLE_KEY}
        appearance={providerAppearance}
        localization={CLERK_LOCALIZATION}
      >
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

export function ReaderPodSignInBox({
  redirectUrl,
  presentation = 'embedded',
}: {
  redirectUrl?: string;
  presentation?: 'page' | 'embedded';
}) {
  const { mode, devSignIn } = useReaderPodAuth();
  const themeCtx = useThemeOptional();
  const resolvedTheme: ResolvedTheme = themeCtx?.resolvedTheme ?? 'light';

  const appearance = useMemo(
    () => buildSignInAppearance(resolvedTheme, presentation),
    [resolvedTheme, presentation],
  );

  if (mode === 'clerk') {
    return (
      <div className="w-full min-w-0">
        <ClerkSignIn
          routing="hash"
          withSignUp
          forceRedirectUrl={redirectUrl}
          signUpForceRedirectUrl={redirectUrl}
          appearance={appearance}
        />
      </div>
    );
  }

  if (IS_LOCAL_DEV_AUTH_ENABLED && mode === 'local-dev' && devSignIn) {
    return (
      <div className="w-full space-y-4 text-left">
        <div className="rounded-xl border border-[var(--border-hairline)] bg-[var(--bg-subtle)]/70 p-4">
          <div className="flex items-start gap-3">
            <div className="mt-0.5 flex h-8 w-8 shrink-0 items-center justify-center rounded-lg bg-[var(--bg-card)] text-[var(--text-primary)] ring-1 ring-[var(--border-hairline)]">
              <ShieldCheck className="h-4 w-4" aria-hidden="true" />
            </div>
            <div className="min-w-0">
              <p className="text-[13.5px] font-semibold text-[var(--text-primary)]">
                Local preview authentication
              </p>
              <p className="mt-0.5 text-[12.5px] leading-relaxed text-[var(--text-secondary)]">
                Production uses Clerk with Sign in with Apple, Google, and 6-digit email codes.
              </p>
            </div>
          </div>

          <div className="mt-3.5 flex flex-wrap gap-1.5 text-[11.5px] font-medium text-[var(--text-muted)]">
            <span className="inline-flex items-center gap-1 rounded-md bg-[var(--bg-card)] px-2 py-1 ring-1 ring-[var(--border-hairline)]">
              Apple
            </span>
            <span className="inline-flex items-center gap-1 rounded-md bg-[var(--bg-card)] px-2 py-1 ring-1 ring-[var(--border-hairline)]">
              Google
            </span>
            <span className="inline-flex items-center gap-1 rounded-md bg-[var(--bg-card)] px-2 py-1 ring-1 ring-[var(--border-hairline)]">
              <Mail className="h-3 w-3" aria-hidden="true" />
              Email OTP
            </span>
          </div>
        </div>

        <button
          type="button"
          onClick={devSignIn}
          className="inline-flex h-11 w-full items-center justify-center rounded-xl bg-[var(--accent-brand)] px-4 text-[14px] font-semibold text-[var(--accent-brand-fg)] transition-colors hover:bg-[var(--accent-brand-hover)] active:scale-[0.99] focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-[var(--accent-link)]"
        >
          Continue as Local Dev Reader
        </button>
      </div>
    );
  }

  return (
    <div className="rounded-xl border border-[var(--border-hairline)] bg-[var(--bg-subtle)]/70 p-5 text-left">
      <p className="text-[14px] font-semibold text-[var(--text-primary)]">
        Authentication not configured
      </p>
      <p className="mt-1.5 text-[12.5px] leading-relaxed text-[var(--text-secondary)]">
        Set <code className="font-code rounded bg-[var(--bg-card)] px-1.5 py-0.5 ring-1 ring-[var(--border-hairline)]">VITE_CLERK_PUBLISHABLE_KEY</code>{' '}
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
  const menuRef = useRef<HTMLDivElement>(null);
  const showBillingLink = isBillingOriginAvailable();

  useEffect(() => {
    if (!open) return;
    const onPointerDown = (e: MouseEvent) => {
      if (menuRef.current && !menuRef.current.contains(e.target as Node)) {
        setOpen(false);
      }
    };
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape') setOpen(false);
    };
    document.addEventListener('mousedown', onPointerDown);
    window.addEventListener('keydown', onKeyDown);
    return () => {
      document.removeEventListener('mousedown', onPointerDown);
      window.removeEventListener('keydown', onKeyDown);
    };
  }, [open]);

  if (mode === 'clerk') {
    return (
      <div className="flex items-center">
        <ClerkUserButton
          appearance={{
            elements: {
              avatarBox: 'w-8 h-8',
            },
          }}
        >
          {showBillingLink && (
            <ClerkUserButton.MenuItems>
              <ClerkUserButton.Link
                label="Membership & billing"
                labelIcon={<CreditCard className="h-4 w-4" aria-hidden="true" />}
                href="/membership"
              />
            </ClerkUserButton.MenuItems>
          )}
        </ClerkUserButton>
      </div>
    );
  }

  if (!user) return null;

  const popoverPositionClass =
    menuPlacement === 'up' ? 'bottom-full right-0 mb-2 w-[192px]' : 'top-full right-0 mt-2 w-60';

  return (
    <div ref={menuRef} className="relative">
      <button
        type="button"
        onClick={() => setOpen((v) => !v)}
        aria-expanded={open}
        aria-label="Account menu"
        title={`${user.fullName} (${user.email})`}
        className="flex h-7 w-7 items-center justify-center rounded-full border border-[var(--border-hairline)] bg-[var(--bg-subtle)] text-[10.5px] font-semibold text-[var(--text-primary)] transition-colors hover:bg-[var(--bg-control)] active:scale-95 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-[var(--accent-link)]"
      >
        {user.initials}
      </button>
      {open && (
        <div
          role="menu"
          className={`absolute z-50 rounded-2xl border border-[var(--border-hairline)] bg-[var(--bg-popover)] p-2 shadow-[var(--shadow-popover)] ${popoverPositionClass}`}
        >
          <div className="border-b border-[var(--border-hairline)] px-2.5 pb-2 pt-1">
            <div className="truncate text-xs font-semibold text-[var(--text-primary)]">
              {user.fullName}
            </div>
            <div className="truncate text-[11px] text-[var(--text-muted)]">{user.email}</div>
          </div>
          {showBillingLink && (
            <a
              href="/membership"
              role="menuitem"
              onClick={() => setOpen(false)}
              className="mt-1 flex w-full items-center gap-2 rounded-xl px-2.5 py-2 text-xs font-medium text-[var(--text-primary)] transition-colors hover:bg-[var(--bg-hover)]"
            >
              <CreditCard className="h-3.5 w-3.5 text-[var(--text-muted)]" aria-hidden="true" />
              <span>Membership &amp; billing</span>
            </a>
          )}
          <button
            type="button"
            role="menuitem"
            onClick={() => {
              setOpen(false);
              void signOut();
            }}
            className="mt-0.5 flex w-full items-center gap-2 rounded-xl px-2.5 py-2 text-xs font-medium text-[var(--status-danger-fg)] transition-colors hover:bg-[var(--status-danger-bg)]"
          >
            <LogOut className="h-3.5 w-3.5" aria-hidden="true" />
            <span>Sign out</span>
          </button>
        </div>
      )}
    </div>
  );
}
