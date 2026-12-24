import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { chromium, expect, test, type BrowserContext, type Worker } from '@playwright/test';
import { startMockReaderPodServer, type MockServerState } from './mock-server';

const MOCK_PORT = Number.parseInt(process.env.E2E_MOCK_PORT || '18923', 10);
const EXTENSION_DIR = path.resolve(
  process.env.EXTENSION_DIST_DIR || path.resolve(import.meta.dirname, '../../.output/chrome-mv3'),
);
const SCREENSHOT_DIR = process.env.E2E_SCREENSHOT_DIR || '';

async function saveScreenshotIfConfigured(
  target: { screenshot: (opts: { path: string; animations?: 'disabled' | 'allow' }) => Promise<Buffer> },
  filename: string,
): Promise<void> {
  if (!SCREENSHOT_DIR) return;
  fs.mkdirSync(SCREENSHOT_DIR, { recursive: true });
  await target.screenshot({ path: path.join(SCREENSHOT_DIR, filename), animations: 'disabled' });
}

test.describe('ReaderPod Chromium MV3 Extension E2E', () => {
  let mockServer: MockServerState;
  let context: BrowserContext;
  let userDataDir: string;
  let serviceWorker: Worker;
  let extensionId: string;

  test.beforeAll(async () => {
    mockServer = await startMockReaderPodServer(MOCK_PORT);
    userDataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'readerpod-mv3-e2e-'));

    context = await chromium.launchPersistentContext(userDataDir, {
      channel: 'chromium',
      headless: true,
      deviceScaleFactor: 2,
      viewport: { width: 1280, height: 840 },
      args: [
        `--disable-extensions-except=${EXTENSION_DIR}`,
        `--load-extension=${EXTENSION_DIR}`,
      ],
    });

    serviceWorker =
      context.serviceWorkers()[0] ?? (await context.waitForEvent('serviceworker'));
    extensionId = new URL(serviceWorker.url()).host;
    expect(extensionId).toMatch(/^[a-p]{32}$/);
  });

  test.afterAll(async () => {
    await context?.close();
    await mockServer?.close();
    if (userDataDir) {
      fs.rmSync(userDataDir, { recursive: true, force: true });
    }
  });

  test('completes pure OAuth PKCE sign-in, minimal 2-state Queue save popover, authorized_dom capture, CSS.highlights auto-restore, and Options sign-out', async () => {
    // -------------------------------------------------------------------------
    // 1. Signed-Out Popup + Pure OAuth 2.0 + PKCE (S256) Handoff
    // -------------------------------------------------------------------------
    const signInPopup = await context.newPage();
    await signInPopup.setViewportSize({ width: 228, height: 180 });
    await signInPopup.goto(`chrome-extension://${extensionId}/popup.html`);

    await expect(signInPopup.getByTestId('popup-signed-out')).toBeVisible();
    await expect(signInPopup.getByTestId('oauth-signin-btn')).toHaveText(/Sign in with ReaderPod/);

    // Assert ZERO manual token paste input and ZERO raw OAuth/PKCE jargon in signed-out popup
    expect(await signInPopup.locator('input, textarea').count()).toBe(0);
    const signedOutText = await signInPopup.getByTestId('popup-signed-out').innerText();
    expect(signedOutText).not.toMatch(/OAuth|PKCE|127\.0\.0\.1/i);

    await saveScreenshotIfConfigured(signInPopup.locator('body'), 'ext-v4-signin.png');

    // Click Sign in with ReaderPod -> launches /oauth/authorize tab
    const authorizePagePromise = context.waitForEvent('page');
    await signInPopup.getByTestId('oauth-signin-btn').click();
    const authorizePage = await authorizePagePromise;
    await authorizePage.waitForLoadState('domcontentloaded');

    const authUrl = new URL(authorizePage.url());
    expect(authUrl.pathname).toBe('/oauth/authorize');
    expect(authUrl.searchParams.get('client_id')).toBe('readerpod-chromium');
    expect(authUrl.searchParams.get('response_type')).toBe('code');
    expect(authUrl.searchParams.get('code_challenge_method')).toBe('S256');
    expect(authUrl.searchParams.get('code_challenge')).toBeTruthy();
    expect(authUrl.searchParams.get('state')).toBeTruthy();
    expect(authUrl.searchParams.get('extension_id')).toBe(extensionId);
    expect(authUrl.searchParams.get('redirect_uri')).toBe(`${mockServer.baseUrl}/oauth/callback`);

    // Mismatched state callback is strictly rejected (fail-closed)
    const forgedCallbackPage = await context.newPage();
    await forgedCallbackPage.goto(
      `${mockServer.baseUrl}/oauth/callback?code=rp_code_forged&state=tampered_state&extension_id=${extensionId}`,
    );
    await forgedCallbackPage.waitForFunction(() =>
      (document.getElementById('oauth-status')?.textContent ?? '').startsWith('FAILED:state_mismatch'),
    );
    await forgedCallbackPage.close();
    expect(mockServer.tokenExchanges.length).toBe(0);

    // Launch a fresh OAuth sign-in and approve
    await authorizePage.close();
    const freshAuthPagePromise = context.waitForEvent('page');
    await signInPopup.getByTestId('oauth-signin-btn').click();
    const freshAuthPage = await freshAuthPagePromise;
    await freshAuthPage.waitForLoadState('domcontentloaded');

    await freshAuthPage.click('#approve-oauth');
    await freshAuthPage.waitForFunction(
      () => document.getElementById('oauth-status')?.textContent === 'CONNECTED',
    );
    expect(mockServer.tokenExchanges.length).toBe(1);
    expect(mockServer.tokenExchanges[0]?.grant_type).toBe('authorization_code');
    expect(mockServer.tokenExchanges[0]?.client_id).toBe('readerpod-chromium');

    await freshAuthPage.close();
    await signInPopup.close();

    // -------------------------------------------------------------------------
    // 2. Minimal 2-State Queue Popover: "Added to Queue" vs "Couldn't add to Queue"
    // -------------------------------------------------------------------------
    const articlePage = await context.newPage();
    await articlePage.setViewportSize({ width: 1200, height: 820 });
    await articlePage.goto(
      `${mockServer.baseUrl}/articles/calm-software?utm_source=hn&fbclid=tracking123`,
    );
    await articlePage.waitForSelector('#essay-article');

    const articleTabId = await serviceWorker.evaluate(async (urlPrefix: string) => {
      const tabs = await chrome.tabs.query({});
      const match = tabs.find((t) => t.url?.startsWith(urlPrefix));
      return match?.id ?? null;
    }, `${mockServer.baseUrl}/articles/calm-software`);
    expect(articleTabId).not.toBeNull();

    // 2a. Failure state when backend rejects import -> "Can't save this page" (ZERO technical leak!)
    mockServer.setNextImportError(422, 'This URL cannot be archived.');
    const failedPopup = await context.newPage();
    await failedPopup.setViewportSize({ width: 228, height: 160 });
    await failedPopup.goto(
      `chrome-extension://${extensionId}/popup.html?targetTabId=${articleTabId}`,
    );
    await expect(failedPopup.getByTestId('popup-failed')).toBeVisible();
    await expect(failedPopup.getByTestId('save-status-banner')).toHaveText('Can’t save this page');
    const failedText = await failedPopup.getByTestId('popup-failed').innerText();
    expect(failedText).not.toMatch(/127\.0\.0\.1|URL|archived|422/i);
    await saveScreenshotIfConfigured(failedPopup.locator('body'), 'ext-v4-failed.png');
    await failedPopup.close();

    // 2b. Success state -> instant auto-save to Queue ("Saved to Queue") with ZERO extra UI or IP/URL leak
    const savedPopup = await context.newPage();
    await savedPopup.setViewportSize({ width: 228, height: 160 });
    await savedPopup.goto(
      `chrome-extension://${extensionId}/popup.html?targetTabId=${articleTabId}`,
    );

    await expect(savedPopup.getByTestId('popup-saved')).toBeVisible();
    await expect(savedPopup.getByTestId('save-status-banner')).toHaveText('Saved to Queue');

    // Pure minimal confirmation popover guard: height <= 150px, ZERO buttons/inputs, ZERO raw host/IP
    const compactBox = await savedPopup.getByTestId('popup-saved').boundingBox();
    expect(compactBox).not.toBeNull();
    expect(compactBox!.height).toBeLessThanOrEqual(150);
    expect(await savedPopup.locator('button, input, textarea').count()).toBe(0);
    const savedText = await savedPopup.getByTestId('popup-saved').innerText();
    expect(savedText).not.toMatch(/127\.0\.0\.1|http|URL|Staging/i);

    // Verify URL normalization stripped tracking params and Idempotency-Key was sent
    expect(mockServer.importCalls.length).toBe(1);
    const firstImport = mockServer.importCalls[0]!;
    expect(firstImport.body.url).toBe(`${mockServer.baseUrl}/articles/calm-software`);
    expect(firstImport.body.capture_mode).toBe('url_only');
    expect(firstImport.idempotencyKey).toMatch(/^ext_/);

    await saveScreenshotIfConfigured(savedPopup.locator('body'), 'ext-v4-saved.png');
    await savedPopup.close();

    // 2c. Re-opening popup on already-saved page -> "Already in Queue" (idempotent HTTP 200 deduplicated)
    const revisitPopup = await context.newPage();
    await revisitPopup.setViewportSize({ width: 228, height: 160 });
    await revisitPopup.goto(
      `chrome-extension://${extensionId}/popup.html?targetTabId=${articleTabId}`,
    );
    await expect(revisitPopup.getByTestId('popup-saved')).toBeVisible();
    await expect(revisitPopup.getByTestId('save-status-banner')).toHaveText('Already in Queue');
    expect(mockServer.importCalls.at(-1)?.status).toBe(200);
    await revisitPopup.close();

    // 2d. Restricted URL (chrome-extension://) -> "Can't save this page"
    const restrictedPopup = await context.newPage();
    await restrictedPopup.setViewportSize({ width: 228, height: 160 });
    await restrictedPopup.goto(`chrome-extension://${extensionId}/popup.html`);
    await expect(restrictedPopup.getByTestId('popup-restricted-url')).toBeVisible();
    await expect(restrictedPopup.getByTestId('save-status-banner')).toHaveText(
      'Can’t save this page',
    );
    await restrictedPopup.close();

    // -------------------------------------------------------------------------
    // 2e. Private Authorized DOM Capture (authorized_dom) + Shadow DOM / XSS Sanitization
    // -------------------------------------------------------------------------
    const liveDomBeforeCapture = await articlePage.evaluate(
      () => document.getElementById('essay-article')?.innerHTML ?? '',
    );

    const optionsPage = await context.newPage();
    await optionsPage.setViewportSize({ width: 1024, height: 760 });
    await optionsPage.goto(`chrome-extension://${extensionId}/options.html`);
    await expect(optionsPage.getByTestId('options-page')).toBeVisible();
    await expect(optionsPage.getByTestId('options-account-email')).toHaveText(
      'alex@getreaderpod.app',
    );
    await expect(optionsPage.getByTestId('signout-btn')).toBeVisible();
    await expect(optionsPage.getByTestId('auto-restore-toggle')).toHaveAttribute(
      'aria-checked',
      'false',
    );

    const domCaptureResponse = await optionsPage.evaluate(
      async ({ tabId, url, title }) =>
        await new Promise<{ res?: { ok: boolean; visibilityZone?: string } }>((resolve) => {
          chrome.runtime.sendMessage(
            {
              id: 901,
              type: 'captureAuthorizedDom',
              data: { tabId, url, title },
              timestamp: Date.now(),
            },
            resolve,
          );
        }),
      {
        tabId: articleTabId!,
        url: `${mockServer.baseUrl}/articles/calm-software`,
        title: 'Why Calm Software Outlasts Noisy Tools',
      },
    );
    expect(domCaptureResponse?.res?.ok).toBe(true);
    expect(domCaptureResponse?.res?.visibilityZone).toBe('private');

    const savedItem = mockServer.itemsByUrl.get(`${mockServer.baseUrl}/articles/calm-software`)!;
    expect(savedItem.visibility_zone).toBe('private');
    expect(savedItem.dom_html).toBeTruthy();
    expect(savedItem.dom_html!).toContain('Shadow DOM callout paragraph preserved privately.');
    expect(savedItem.dom_html!).toContain(`${mockServer.baseUrl}/media/calm-diagram.svg`);
    expect(savedItem.dom_html!).not.toContain('HIDDEN_BANNER_SHOULD_NOT_BE_CAPTURED');
    expect(savedItem.dom_html!).not.toContain('<script');
    expect(savedItem.dom_html!).not.toContain('__unsafeScriptMarker');
    expect(Buffer.byteLength(savedItem.dom_html!, 'utf8')).toBeLessThanOrEqual(2 * 1024 * 1024);

    // Live article DOM was NEVER mutated by authorized_dom capture
    const liveDomAfterCapture = await articlePage.evaluate(
      () => document.getElementById('essay-article')?.innerHTML ?? '',
    );
    expect(liveDomAfterCapture).toBe(liveDomBeforeCapture);

    // Enable auto-restore highlights on revisit via the Options page switch
    await optionsPage.getByTestId('auto-restore-toggle').click();
    await expect(optionsPage.getByTestId('auto-restore-toggle')).toHaveAttribute(
      'aria-checked',
      'true',
    );
    await saveScreenshotIfConfigured(optionsPage, 'ext-v4-options.png');

    // -------------------------------------------------------------------------
    // 3. Direct Open-Web CSS.highlights Highlighting + Shadow DOM Popover + Revisit Auto-Restore + Delete
    // -------------------------------------------------------------------------
    await articlePage.bringToFront();

    // Inject the open-web highlighter content script on the article tab (mirrors context-menu / shortcut activation)
    await serviceWorker.evaluate(async (tabId: number) => {
      await chrome.scripting.executeScript({
        target: { tabId },
        files: ['highlighter.js'],
      });
    }, articleTabId!);

    // Create Highlight #1 (will have a note attached) on paragraph 2
    await articlePage.evaluate(() => {
      const p = document.getElementById('para-2')!;
      const textNode = p.firstChild as Text;
      const content = textNode.nodeValue ?? '';
      const target = 'Zero DOM mutation via the native CSS Custom Highlight API';
      const idx = content.indexOf(target);
      const range = document.createRange();
      range.setStart(textNode, idx);
      range.setEnd(textNode, idx + target.length);
      const sel = window.getSelection()!;
      sel.removeAllRanges();
      sel.addRange(range);
    });

    await serviceWorker.evaluate(async (tabId: number) => {
      await chrome.tabs.sendMessage(tabId, {
        type: 'READERPOD_HIGHLIGHT_SELECTION',
        openNote: false,
      });
    }, articleTabId!);

    await expect.poll(() => mockServer.highlightsById.size).toBe(1);

    // Create Highlight #2 (stays plain yellow) on paragraph 3
    await articlePage.evaluate(() => {
      const p = document.getElementById('para-3')!;
      const textNode = p.firstChild as Text;
      const content = textNode.nodeValue ?? '';
      const target = 'Resilient W3C text quote selectors anchor passages by exact text';
      const idx = content.indexOf(target);
      const range = document.createRange();
      range.setStart(textNode, idx);
      range.setEnd(textNode, idx + target.length);
      const sel = window.getSelection()!;
      sel.removeAllRanges();
      sel.addRange(range);
    });

    await serviceWorker.evaluate(async (tabId: number) => {
      await chrome.tabs.sendMessage(tabId, {
        type: 'READERPOD_HIGHLIGHT_SELECTION',
        openNote: false,
      });
    }, articleTabId!);

    await expect.poll(() => mockServer.highlightsById.size).toBe(2);

    // Assert ZERO DOM mutation on the article AND 4-color CSS.highlights populated
    const highlightStateBeforeNote = await articlePage.evaluate(() => ({
      markCount: document.querySelectorAll('#essay-article mark').length,
      yellowPlain: CSS.highlights.get('readerpod-highlight-yellow')?.size ?? 0,
      yellowNoted: CSS.highlights.get('readerpod-highlight-yellow-noted')?.size ?? 0,
    }));
    expect(highlightStateBeforeNote).toEqual({
      markCount: 0,
      yellowPlain: 2,
      yellowNoted: 0,
    });

    // Hit-test click directly on Highlight #1 -> opens Shadow DOM Note & 4-Color Popover
    const hl1Point = await articlePage.evaluate(() => {
      const p = document.getElementById('para-2')!;
      const textNode = p.firstChild as Text;
      const idx = (textNode.nodeValue ?? '').indexOf('CSS Custom Highlight API');
      const range = document.createRange();
      range.setStart(textNode, idx);
      range.setEnd(textNode, idx + 12);
      const rect = range.getClientRects()[0]!;
      return { x: rect.left + rect.width / 2, y: rect.top + rect.height / 2 };
    });

    await articlePage.mouse.click(hl1Point.x, hl1Point.y);

    const popover = articlePage.getByTestId('readerpod-highlight-popover');
    await expect(popover).toBeVisible();

    // Switch Highlight #1 to Blue via the 4-color picker dot in the Shadow DOM popover
    await articlePage.getByTestId('readerpod-color-btn-blue').click();
    await expect
      .poll(() =>
        articlePage.evaluate(() => ({
          yellowPlain: CSS.highlights.get('readerpod-highlight-yellow')?.size ?? 0,
          bluePlain: CSS.highlights.get('readerpod-highlight-blue')?.size ?? 0,
        })),
      )
      .toEqual({ yellowPlain: 1, bluePlain: 1 });

    // Attach a note -> upgrades Highlight #1 to blue + dotted underline
    await articlePage
      .getByTestId('readerpod-highlight-note-input')
      .fill('Zero DOM mutation keeps React & Next.js hydration intact.');
    await articlePage.getByTestId('readerpod-highlight-save-note-btn').click();
    await expect(popover).toBeHidden();

    await expect
      .poll(() =>
        articlePage.evaluate(() => ({
          yellowPlain: CSS.highlights.get('readerpod-highlight-yellow')?.size ?? 0,
          blueNoted: CSS.highlights.get('readerpod-highlight-blue-noted')?.size ?? 0,
        })),
      )
      .toEqual({ yellowPlain: 1, blueNoted: 1 });

    // Re-click Highlight #1 for live screenshot
    await articlePage.mouse.click(hl1Point.x, hl1Point.y);
    await expect(popover).toBeVisible();
    await saveScreenshotIfConfigured(articlePage, 'ext-live-highlights-popover.png');

    // Reload article page (true revisit!) -> dynamic auto-restore repaints BOTH highlights with 0 <mark> DOM nodes
    await articlePage.reload({ waitUntil: 'networkidle' });
    await expect
      .poll(() =>
        articlePage.evaluate(() => ({
          markCount: document.querySelectorAll('#essay-article mark').length,
          yellowPlain: CSS.highlights.get('readerpod-highlight-yellow')?.size ?? 0,
          blueNoted: CSS.highlights.get('readerpod-highlight-blue-noted')?.size ?? 0,
        })),
      )
      .toEqual({ markCount: 0, yellowPlain: 1, blueNoted: 1 });

    // Click restored Highlight #1 and Delete it -> removed from server AND CSS.highlights
    const restoredPoint = await articlePage.evaluate(() => {
      const p = document.getElementById('para-2')!;
      const textNode = p.firstChild as Text;
      const idx = (textNode.nodeValue ?? '').indexOf('CSS Custom Highlight API');
      const range = document.createRange();
      range.setStart(textNode, idx);
      range.setEnd(textNode, idx + 12);
      const rect = range.getClientRects()[0]!;
      return { x: rect.left + rect.width / 2, y: rect.top + rect.height / 2 };
    });

    await articlePage.mouse.click(restoredPoint.x, restoredPoint.y);
    await expect(popover).toBeVisible();
    await articlePage.getByTestId('readerpod-highlight-delete-btn').click();
    await expect.poll(() => mockServer.highlightsById.size).toBe(1);
    await expect
      .poll(() =>
        articlePage.evaluate(() => ({
          yellowPlain: CSS.highlights.get('readerpod-highlight-yellow')?.size ?? 0,
          blueNoted: CSS.highlights.get('readerpod-highlight-blue-noted')?.size ?? 0,
        })),
      )
      .toEqual({ yellowPlain: 1, blueNoted: 0 });

    // -------------------------------------------------------------------------
    // 4. Sign Out & Server OAuth Token Revocation via Options Page
    // -------------------------------------------------------------------------
    await optionsPage.bringToFront();
    await optionsPage.getByTestId('signout-btn').click();
    await expect(optionsPage.getByTestId('options-signin-btn')).toBeVisible();
    expect(mockServer.revokeCount).toBe(1);
    await optionsPage.close();

    // Confirm toolbar popup returns cleanly to pure OAuth Sign-In view after sign-out
    const postSignOutPopup = await context.newPage();
    await postSignOutPopup.setViewportSize({ width: 228, height: 180 });
    await postSignOutPopup.goto(`chrome-extension://${extensionId}/popup.html`);
    await expect(postSignOutPopup.getByTestId('popup-signed-out')).toBeVisible();
    await postSignOutPopup.close();
  });
});
