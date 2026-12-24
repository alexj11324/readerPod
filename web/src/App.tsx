import React from 'react';
import { BrowserRouter, Navigate, Outlet, Route, Routes, useLocation } from 'react-router-dom';
import { Loader2 } from 'lucide-react';
import { ProductAccountGate } from './lib/ProductAccountGate';
import { isBillingOriginAvailable, ReaderPodAuthProvider, useReaderPodAuth } from './lib/auth';
import { SidebarProvider } from './lib/sidebar';
import { ThemeProvider } from './lib/theme';
import { ToastProvider } from './lib/toast';
import { DiscoverPage } from './pages/DiscoverPage';
import { FeedsPage } from './pages/FeedsPage';
import { HighlightsPage } from './pages/HighlightsPage';
import { LibraryListPage } from './pages/LibraryListPage';
import { OAuthAuthorizePage } from './pages/OAuthAuthorizePage';
import { OAuthCallbackPage } from './pages/OAuthCallbackPage';
import { ReaderPage } from './pages/ReaderPage';
import { SearchPage } from './pages/SearchPage';
import { MembershipPage } from './pages/MembershipPage';
import { BILLING_ORIGINS } from '../checkout-contract';
import { WebAnalyticsLanding } from './components/WebAnalyticsPreference';
import { SignInPage } from './pages/SignInPage';

function RequireAuth({ children }: { children: React.ReactNode }) {
  const { isLoaded, isSignedIn } = useReaderPodAuth();
  const location = useLocation();

  if (!isLoaded) {
    return (
      <div className="flex min-h-screen items-center justify-center bg-[var(--bg-canvas)]">
        <Loader2 className="h-5 w-5 animate-spin text-[var(--text-muted)]" />
      </div>
    );
  }

  if (!isSignedIn) {
    return <SignInPage redirectUrl={`${location.pathname}${location.search}`} />;
  }

  return <ProductAccountGate>{children}</ProductAccountGate>;
}

function SignInRoute() {
  const { isLoaded, isSignedIn } = useReaderPodAuth();
  if (!isLoaded) {
    return (
      <div className="flex min-h-screen items-center justify-center bg-[var(--bg-canvas)]">
        <Loader2 className="h-5 w-5 animate-spin text-[var(--text-muted)]" />
      </div>
    );
  }
  if (isSignedIn) {
    return <Navigate to="/queue" replace />;
  }
  return <SignInPage redirectUrl="/queue" />;
}

export function AppRoutes() {
  return (
    <Routes>
      {/* Pure OAuth 2.0 + PKCE routes & explicit sign-in entry */}
      <Route path="/sign-in" element={<SignInRoute />} />
      <Route path="/oauth/authorize" element={<OAuthAuthorizePage />} />
      <Route path="/oauth/callback" element={<OAuthCallbackPage />} />

      {/* Authenticated Product Routes (guarded by Clerk + ProductAccountGate) */}
      <Route
        element={
          <RequireAuth>
            <Outlet />
          </RequireAuth>
        }
      >
        <Route path="/" element={<Navigate to="/queue" replace />} />
        <Route path="/discover" element={<DiscoverPage />} />
        <Route
          path="/discover/read"
          element={<ReaderPage key="discover-preview" mode="discover-preview" />}
        />
        <Route path="/feeds" element={<FeedsPage />} />
        <Route path="/feeds/:subscriptionId" element={<FeedsPage />} />
        <Route path="/queue" element={<LibraryListPage view="queue" />} />
        <Route path="/search" element={<SearchPage />} />
        <Route path="/all" element={<LibraryListPage view="all" />} />
        <Route path="/favorites" element={<LibraryListPage view="favorites" />} />
        <Route path="/highlights" element={<HighlightsPage />} />
        <Route path="/notebook" element={<Navigate to="/highlights" replace />} />
        <Route path="/archive" element={<LibraryListPage view="archive" />} />
        <Route path="/tag/:tag" element={<LibraryListPage view="tag" />} />
        <Route path="/source/:domain" element={<LibraryListPage view="source" />} />
        <Route path="/format/:format" element={<LibraryListPage view="format" />} />
        <Route path="/item/:id" element={<ReaderPage key="library" />} />
        <Route path="/article/:id" element={<ReaderPage key="library" />} />
      </Route>

      {isBillingOriginAvailable() && (
        <>
          <Route
            path="/membership"
            element={
              <RequireAuth>
                <MembershipPage
                  mode={window.location.origin === BILLING_ORIGINS.live ? 'live' : 'sandbox'}
                />
              </RequireAuth>
            }
          />
          <Route path="/plans" element={<Navigate to="/membership" replace />} />
          <Route path="/pricing" element={<Navigate to="/membership" replace />} />
        </>
      )}
      <Route path="*" element={<Navigate to="/queue" replace />} />
    </Routes>
  );
}

export default function App() {
  return (
    <ThemeProvider>
      <ReaderPodAuthProvider>
        <SidebarProvider>
          <ToastProvider>
            <BrowserRouter>
              <AppRoutes />
              <WebAnalyticsLanding />
            </BrowserRouter>
          </ToastProvider>
        </SidebarProvider>
      </ReaderPodAuthProvider>
    </ThemeProvider>
  );
}
