import { describe, expect, it } from 'vitest';
import { checkUrlRestrictions, normalizeUrl } from '../../lib/url';

describe('URL normalization', () => {
  it('strips tracking parameters while keeping semantic query params', () => {
    const input =
      'HTTPS://Example.COM:443/essays/craft?utm_source=twitter&utm_medium=social&fbclid=abc&gclid=xyz&mc_cid=12&mc_eid=34&ref=hn&ref_src=twsrc&page=2&lang=en';
    expect(normalizeUrl(input)).toBe(
      'https://example.com/essays/craft?page=2&lang=en',
    );
  });

  it('preserves YouTube v= video ID while stripping tracking noise', () => {
    const input =
      'https://www.youtube.com/watch?v=dQw4w9WgXcQ&si=abc123&feature=youtu.be&utm_source=share';
    expect(normalizeUrl(input)).toBe(
      'https://www.youtube.com/watch?v=dQw4w9WgXcQ',
    );
  });

  it('preserves meaningful SPA hashes and strips ordinary anchor fragments', () => {
    expect(normalizeUrl('https://docs.example.com/#/guides/intro?utm_campaign=x')).toBe(
      'https://docs.example.com/#/guides/intro',
    );
    expect(normalizeUrl('https://legacy.example.com/#!/posts/99')).toBe(
      'https://legacy.example.com/#!/posts/99',
    );
    expect(normalizeUrl('https://blog.example.com/article#comments')).toBe(
      'https://blog.example.com/article',
    );
  });
});

describe('Restricted URL pre-flight guard', () => {
  const blockedCases = [
    ['chrome://settings/extensions', 'browser_internal'],
    ['chrome-extension://abcdefg/popup.html', 'browser_internal'],
    ['edge://flags', 'browser_internal'],
    ['brave://rewards', 'browser_internal'],
    ['about:blank', 'browser_internal'],
    ['view-source:https://example.com', 'browser_internal'],
    ['https://chromewebstore.google.com/detail/readerpod/xyz', 'webstore'],
    ['https://chrome.google.com/webstore/category/extensions', 'webstore'],
    ['file:///tmp/example-notes.html', 'local_file'],
    ['chrome-extension://mhjfbmdgcfjbbpaeojofohoefgiehjai/paper.pdf', 'pdf_viewer'],
    ['https://arxiv.org/pdf/2401.12345.pdf', 'pdf_viewer'],
  ] as const;

  for (const [url, expectedReason] of blockedCases) {
    it(`cleanly blocks ${url}`, () => {
      const res = checkUrlRestrictions(url);
      expect(res.allowed).toBe(false);
      if (!res.allowed) {
        expect(res.reason).toBe(expectedReason);
        expect(res.message.length).toBeGreaterThan(10);
      }
    });
  }

  it('allows normal http(s) articles including paths mentioning pdf', () => {
    const res = checkUrlRestrictions(
      'https://stratechery.com/2026/why-pdfs-matter/?utm_source=newsletter',
    );
    expect(res.allowed).toBe(true);
    if (res.allowed) {
      expect(res.normalizedUrl).toBe('https://stratechery.com/2026/why-pdfs-matter/');
      expect(res.hostname).toBe('stratechery.com');
    }
  });
});
