import { describe, expect, it, vi } from 'vitest';
import { render, screen } from '@testing-library/react';
import { ThemeProvider } from '../lib/theme';
import { SignInPage } from '../pages/SignInPage';

let mockMode: 'clerk' | 'local-dev' | 'unconfigured' = 'local-dev';

vi.mock('../lib/auth', () => ({
  useReaderPodAuth: () => ({
    mode: mockMode,
    isLoaded: true,
    isSignedIn: false,
    user: null,
    getToken: async () => null,
    signOut: async () => {},
    devSignIn: () => {},
  }),
  ReaderPodSignInBox: ({
    redirectUrl,
    presentation,
  }: {
    redirectUrl?: string;
    presentation?: string;
  }) => (
    <div
      data-testid="mock-signin-box"
      data-redirect={redirectUrl}
      data-presentation={presentation}
    />
  ),
}));

describe('SignInPage', () => {
  it('renders a single heading for local-dev library sign-in and passes page presentation', () => {
    mockMode = 'local-dev';
    render(
      <ThemeProvider>
        <SignInPage redirectUrl="/queue" />
      </ThemeProvider>,
    );

    expect(screen.getByRole('heading', { level: 1, name: 'Sign in to ReaderPod' })).toBeInTheDocument();
    expect(screen.queryByTestId('signin-membership-context')).not.toBeInTheDocument();
    const box = screen.getByTestId('mock-signin-box');
    expect(box).toHaveAttribute('data-redirect', '/queue');
    expect(box).toHaveAttribute('data-presentation', 'page');
    expect(screen.getByRole('link', { name: 'Terms' })).toHaveAttribute(
      'href',
      'https://getreaderpod.app/terms',
    );
    expect(screen.getByRole('link', { name: 'Privacy' })).toHaveAttribute(
      'href',
      'https://getreaderpod.app/privacy',
    );
  });

  it('shows membership context and avoids duplicate h1 when Clerk owns the step heading', () => {
    mockMode = 'clerk';
    render(
      <ThemeProvider>
        <SignInPage redirectUrl="/membership" />
      </ThemeProvider>,
    );

    expect(screen.getByTestId('signin-membership-context')).toHaveTextContent(
      /Sign in to view live plans and manage membership/i,
    );
    expect(screen.queryByRole('heading', { level: 1 })).not.toBeInTheDocument();
    expect(screen.getByTestId('mock-signin-box')).toHaveAttribute('data-redirect', '/membership');
  });
});
