import { BrandMark } from '../components/BrandMark';
import { ReaderPodSignInBox } from '../lib/auth';

export function SignInPage({ redirectUrl = '/queue' }: { redirectUrl?: string }) {
  return (
    <div className="flex min-h-screen flex-col items-center justify-center bg-[var(--bg-canvas)] px-4 py-12">
      <div className="mb-6">
        <BrandMark />
      </div>
      <div className="w-full max-w-[400px]">
        <div className="mb-5 text-center">
          <h1 className="font-editorial text-2xl font-semibold tracking-[-0.02em] text-[var(--text-primary)]">
            Your calm reading library
          </h1>
          <p className="mt-1.5 text-xs text-[var(--text-muted)]">
            Sign in to read your Queue, Feeds, and Highlights across iPhone, iPad, and Web.
          </p>
        </div>
        <ReaderPodSignInBox redirectUrl={redirectUrl} />
      </div>
    </div>
  );
}
