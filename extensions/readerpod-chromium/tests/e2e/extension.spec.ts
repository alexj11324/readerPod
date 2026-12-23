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
  target: { screenshot: (opts: { path: string }) => Promise<Buffer> },
  filename: string,
): Promise<void> {
  if (!SCREENSHOT_DIR) return;
  fs.mkdirSync(SCREENSHOT_DIR, { recursive: true });
  await target.screenshot({ path: path.join(SCREENSHOT_DIR, filename) });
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

  test('completes full OAuth PKCE sign-in, auto-save + authorized_dom capture, and CSS.highlights open-web lifecycle', async () => {
    // -------------------------------------------------------------------------
    // 1. Signed-Out Popup + Pure OAuth 2.0 + PKCE (S256) Handoff
    // -------------------------------------------------------------------------
    const signInPopup = await context.newPage();
    await signInPopup.setViewportSize({ width: 344, height: 320 });
    await signInPopup.goto(`chrome-extension://${extensionId}/popup.html`);

    await expect(signInPopup.getByTestId('popup-signed-out')).toBeVisible();
    await expect(signInPopup.getByTestId('oauth-signin-btn')).toHaveText(/Sign in with ReaderPod/);

    // Assert ZERO manual token paste input and ZERO raw OAuth/PKCE jargon in signed-out popup!
    expect(await signInPopup.locator('input, textarea').count()).toBe(0);
    const signedOutText = await signInPopup.getByTestId('popup-signed-out').innerText();
    expect(signedOutText).not.toMatch(/OAuth|PKCE|127\.0\.0\.1/i);

    await saveScreenshotIfConfigured(signInPopup.locator('body'), 'ext-popup-signin.png');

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

    // First test that a mismatched state callback is strictly rejected (fail-closed)
    const forgedCallbackPage = await context.newPage();
    await forgedCallbackPage.goto(
      `${mockServer.baseUrl}/oauth/callback?code=rp_code_forged&state=tampered_state&extension_id=${extensionId}`,
    );
    await forgedCallbackPage.waitForFunction(() =>
      (document.getElementById('oauth-status')?.textContent ?? '').startsWith('FAILED:state_mismatch'),
    );
    await forgedCallbackPage.close();
    expect(mockServer.tokenExchanges.length).toBe(0);

    // Since state_mismatch deleted the single-use session, launch a fresh OAuth sign-in
    await authorizePage.close();
    const freshAuthPagePromise = context.waitForEvent('page');
    await signInPopup.getByTestId('oauth-signin-btn').click();
    const freshAuthPage = await freshAuthPagePromise;
    await freshAuthPage.waitForLoadState('domcontentloaded');

    // Click Approve -> redirects to /oauth/callback -> sends externally_connectable message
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
    // 2. Open Realistic Article Page -> Auto-Save Popup + Tags/Note + authorized_dom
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

    // Open Popup targeting the live article tab -> triggers instant auto-save!
    const savedPopup = await context.newPage();
    await savedPopup.setViewportSize({ width: 344, height: 480 });
    await savedPopup.goto(
      `chrome-extension://${extensionId}/popup.html?targetTabId=${articleTabId}`,
    );

    await expect(savedPopup.getByTestId('popup-saved')).toBeVisible();
    await expect(savedPopup.getByTestId('save-status-banner')).toHaveText(/Saved to ReaderPod/);

    // Sculptural single-surface height regression guard: default saved height must stay <= 360px
    const compactBox = await savedPopup.getByTestId('popup-saved').boundingBox();
    expect(compactBox).not.toBeNull();
    expect(compactBox!.height).toBeLessThanOrEqual(360);

    // Native sculptural craft guards: zero raw shortcuts, zero byte counts, all 5 action circles visible
    const mainSavedText = await savedPopup.getByTestId('popup-saved').innerText();
    expect(mainSavedText).not.toMatch(/Alt\+Shift|KB\b/i);
    await expect(savedPopup.getByTestId('expand-tags-btn')).toBeVisible();
    await expect(savedPopup.getByTestId('expand-note-btn')).toBeVisible();
    await expect(savedPopup.getByTestId('highlighter-mode-toggle')).toBeVisible();
    await expect(savedPopup.getByTestId('capture-dom-btn')).toBeVisible();
    await expect(savedPopup.getByTestId('archive-toggle-btn')).toBeVisible();
    await expect(savedPopup.getByTestId('tag-input')).toBeHidden();
    await expect(savedPopup.getByTestId('note-textarea')).toBeHidden();

    // Verify URL normalization stripped tracking params and Idempotency-Key was sent
    expect(mockServer.importCalls.length).toBeGreaterThanOrEqual(1);
    const firstImport = mockServer.importCalls[0]!;
    expect(firstImport.body.url).toBe(`${mockServer.baseUrl}/articles/calm-software`);
    expect(firstImport.body.capture_mode).toBe('url_only');
    expect(firstImport.idempotencyKey).toMatch(/^ext_/);

    // Verify "Read Now" CTA pill points to /item/<library_item_id>
    await expect(savedPopup.getByTestId('open-in-readerpod-link')).toHaveText('Read Now');
    const openLinkHref = await savedPopup
      .getByTestId('open-in-readerpod-link')
      .getAttribute('href');
    expect(openLinkHref).toMatch(new RegExp(`^${mockServer.baseUrl}/item/22222222-`));

    // Dedicated Tag sub-view & Note sub-view — must use PATCH /items/:id (NOT POST /imports!)
    const importCountBeforeMetaEdits = mockServer.importCalls.length;
    await savedPopup.getByTestId('expand-tags-btn').click();
    await expect(savedPopup.getByTestId('popup-tags-view')).toBeVisible();
    await savedPopup.getByTestId('tag-input').fill('craft');
    await savedPopup.getByTestId('tag-input').press('Enter');
    await savedPopup.getByTestId('tag-input').fill('reading');
    await savedPopup.getByTestId('tag-input').press('Enter');
    await expect(savedPopup.getByTestId('tag-chip')).toHaveCount(2);
    await savedPopup.getByTestId('tags-done-btn').click();
    await expect(savedPopup.getByTestId('popup-saved')).toBeVisible();
    await expect(savedPopup.getByTestId('tag-chip')).toHaveCount(2);

    await savedPopup.getByTestId('expand-note-btn').click();
    await expect(savedPopup.getByTestId('popup-note-view')).toBeVisible();
    await savedPopup
      .getByTestId('note-textarea')
      .fill('Essential reading on zero-DOM-mutation highlighting.');
    await savedPopup.getByTestId('save-note-btn').click();
    await expect(savedPopup.getByTestId('popup-saved')).toBeVisible();
    await expect(savedPopup.getByTestId('note-preview-btn')).toContainText(
      'Essential reading on zero-DOM-mutation highlighting.',
    );
    expect(mockServer.importCalls.length).toBe(importCountBeforeMetaEdits);
    expect(mockServer.itemPatchCalls.length).toBeGreaterThanOrEqual(3);

    // Trigger explicit "Full Page" capture (authorized_dom) — zero raw byte count shown
    const liveDomBeforeCapture = await articlePage.evaluate(
      () => document.getElementById('essay-article')?.innerHTML ?? '',
    );

    await savedPopup.getByTestId('capture-dom-btn').click();
    await expect(savedPopup.getByTestId('save-status-banner')).toHaveText(/Saved Privately/);
    await expect(savedPopup.getByTestId('capture-dom-btn')).toHaveAttribute('aria-pressed', 'true');
    expect(await savedPopup.getByTestId('popup-saved').innerText()).not.toMatch(/\d+(?:\.\d+)?\s*(?:KB|B)\b/);

    const savedItem = mockServer.itemsByUrl.get(`${mockServer.baseUrl}/articles/calm-software`)!;
    expect(savedItem.visibility_zone).toBe('private');
    expect(savedItem.tags).toEqual(['craft', 'reading']);
    expect(savedItem.note).toBe('Essential reading on zero-DOM-mutation highlighting.');
    expect(savedItem.dom_html).toBeTruthy();
    expect(savedItem.dom_html!).toContain('Shadow DOM callout paragraph preserved privately.');
    expect(savedItem.dom_html!).toContain(`${mockServer.baseUrl}/media/calm-diagram.svg`);
    expect(savedItem.dom_html!).not.toContain('HIDDEN_BANNER_SHOULD_NOT_BE_CAPTURED');
    expect(savedItem.dom_html!).not.toContain('<script');
    expect(savedItem.dom_html!).not.toContain('__unsafeScriptMarker');
    expect(Buffer.byteLength(savedItem.dom_html!, 'utf8')).toBeLessThanOrEqual(2 * 1024 * 1024);

    // Live article DOM was NEVER mutated by authorized_dom capture!
    const liveDomAfterCapture = await articlePage.evaluate(
      () => document.getElementById('essay-article')?.innerHTML ?? '',
    );
    expect(liveDomAfterCapture).toBe(liveDomBeforeCapture);

    // Toggle Archive circle on and back off via PATCH /items/:id
    await savedPopup.getByTestId('archive-toggle-btn').click();
    await expect(savedPopup.getByTestId('save-status-banner')).toHaveText(/Archived/);
    await expect(savedPopup.getByTestId('archive-toggle-btn')).toHaveAttribute('aria-pressed', 'true');
    await savedPopup.getByTestId('archive-toggle-btn').click();
    await expect(savedPopup.getByTestId('save-status-banner')).toHaveText(/Saved Privately/);
    await expect(savedPopup.getByTestId('archive-toggle-btn')).toHaveAttribute('aria-pressed', 'false');

    // Enable Highlighter Mode directly via the circular Highlight button
    await savedPopup.getByTestId('highlighter-mode-toggle').click();
    await expect(savedPopup.getByTestId('highlighter-mode-toggle')).toHaveAttribute(
      'aria-checked',
      'true',
    );

    await saveScreenshotIfConfigured(savedPopup.locator('body'), 'ext-popup-saved.png');

    // Open inset-grouped Preferences sub-view -> verify email, zero <kbd> table, toggle auto-restore, return
    await savedPopup.getByTestId('popup-settings-btn').click();
    await expect(savedPopup.getByTestId('popup-settings-view')).toBeVisible();
    await expect(savedPopup.getByTestId('connected-email')).toHaveText('alex@getreaderpod.app');
    expect(await savedPopup.locator('kbd').count()).toBe(0);

    await savedPopup.getByTestId('auto-restore-toggle').click();
    await expect(savedPopup.getByTestId('auto-restore-toggle')).toHaveAttribute(
      'aria-checked',
      'true',
    );

    await savedPopup.getByTestId('popup-settings-back-btn').click();
    await expect(savedPopup.getByTestId('popup-saved')).toBeVisible();

    // Error-path regressions: failed PATCH inside Note & Tags sub-views must render visible role="alert"
    // errors without closing the sub-view, mutating persisted state, or prematurely flashing "Tags saved"!
    mockServer.setNextPatchError(422, 'Note exceeds maximum allowed length.');
    await savedPopup.getByTestId('note-preview-btn').click();
    await expect(savedPopup.getByTestId('popup-note-view')).toBeVisible();
    await savedPopup.getByTestId('note-textarea').fill('Trigger validation error on note save.');
    await savedPopup.getByTestId('save-note-btn').click();
    await expect(savedPopup.getByTestId('popup-note-view')).toBeVisible();
    await expect(savedPopup.getByTestId('note-error-alert')).toHaveText(
      'Note exceeds maximum allowed length.',
    );
    await savedPopup.getByTestId('subview-back-btn').click();
    await expect(savedPopup.getByTestId('popup-saved')).toBeVisible();
    await expect(savedPopup.getByTestId('note-preview-btn')).toContainText(
      'Essential reading on zero-DOM-mutation highlighting.',
    );

    mockServer.setNextPatchError(422, 'Tag limit reached for this item.');
    await savedPopup.getByTestId('expand-tags-btn').click();
    await expect(savedPopup.getByTestId('popup-tags-view')).toBeVisible();
    await savedPopup.getByTestId('tag-input').fill('overflow-tag');
    await savedPopup.getByTestId('tags-done-btn').click();
    await expect(savedPopup.getByTestId('popup-tags-view')).toBeVisible();
    await expect(savedPopup.getByTestId('tags-error-alert')).toHaveText(
      'Tag limit reached for this item.',
    );
    await expect(savedPopup.getByTestId('tag-chip')).toHaveCount(2);
    await expect(savedPopup.getByTestId('status-whisper')).toHaveCount(0);
    await savedPopup.getByTestId('subview-back-btn').click();
    await expect(savedPopup.getByTestId('popup-saved')).toBeVisible();
    await expect(savedPopup.getByTestId('status-whisper')).toHaveCount(0);

    // Regression: removing tags all the way down to [] and clearing note to "" on a
    // Zone C authorized_dom item MUST use PATCH /items/:id, never re-trigger POST /imports,
    // and persist cleanly across popup reload / GET /lookup!
    const importCountAfterDomCapture = mockServer.importCalls.length;
    const patchCountBeforeClear = mockServer.itemPatchCalls.length;

    await savedPopup.getByRole('button', { name: 'Remove tag craft' }).click();
    await savedPopup.getByRole('button', { name: 'Remove tag reading' }).click();
    await expect(savedPopup.getByTestId('tag-chip')).toHaveCount(0);

    await savedPopup.getByTestId('note-preview-btn').click();
    await expect(savedPopup.getByTestId('popup-note-view')).toBeVisible();
    await savedPopup.getByTestId('note-textarea').fill('');
    await savedPopup.getByTestId('save-note-btn').click();
    await expect(savedPopup.getByTestId('popup-saved')).toBeVisible();
    await expect(savedPopup.getByTestId('note-preview-btn')).toBeHidden();

    // Verify ZERO POST /imports fired on metadata edits to Zone C item!
    expect(mockServer.importCalls.length).toBe(importCountAfterDomCapture);
    expect(mockServer.itemPatchCalls.length).toBeGreaterThanOrEqual(patchCountBeforeClear + 3);
    expect(savedItem.tags).toEqual([]);
    expect(savedItem.note).toBe('');
    expect(savedItem.visibility_zone).toBe('private');

    // Re-open popup to verify empty tags [] & empty note "" persist across lookup
    const clearedRevisitPopup = await context.newPage();
    await clearedRevisitPopup.setViewportSize({ width: 344, height: 420 });
    await clearedRevisitPopup.goto(
      `chrome-extension://${extensionId}/popup.html?targetTabId=${articleTabId}`,
    );
    await expect(clearedRevisitPopup.getByTestId('save-status-banner')).toHaveText(/Saved Privately/);
    await expect(clearedRevisitPopup.getByTestId('tag-chip')).toHaveCount(0);
    await expect(clearedRevisitPopup.getByTestId('note-preview-btn')).toBeHidden();
    await expect(clearedRevisitPopup.getByTestId('expand-tags-btn')).toBeVisible();
    await expect(clearedRevisitPopup.getByTestId('expand-note-btn')).toBeVisible();
    await clearedRevisitPopup.getByTestId('expand-note-btn').click();
    await expect(clearedRevisitPopup.getByTestId('note-textarea')).toHaveValue('');
    await clearedRevisitPopup.close();
    await savedPopup.close();

    // -------------------------------------------------------------------------
    // 3. Direct Open-Web CSS.highlights Highlighting + Shadow DOM Popover + Revisit + Delete
    // -------------------------------------------------------------------------
    await articlePage.bringToFront();

    // Create Highlight #1 (will have a note attached) on paragraph 2 via real extension command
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

    // Assert ZERO DOM mutation on the article AND 4-color CSS.highlights populated!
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

    // Hit-test click directly on Highlight #1 -> opens Shadow DOM Note & 4-Color Popover!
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

    // Playwright pierces open Shadow DOM automatically!
    const popover = articlePage.getByTestId('readerpod-highlight-popover');
    await expect(popover).toBeVisible();

    // Switch Highlight #1 to Blue via the 4-color picker dot in the Shadow DOM popover!
    await articlePage.getByTestId('readerpod-color-btn-blue').click();
    await expect
      .poll(() =>
        articlePage.evaluate(() => ({
          yellowPlain: CSS.highlights.get('readerpod-highlight-yellow')?.size ?? 0,
          bluePlain: CSS.highlights.get('readerpod-highlight-blue')?.size ?? 0,
        })),
      )
      .toEqual({ yellowPlain: 1, bluePlain: 1 });

    // Attach a note -> upgrades Highlight #1 to blue + dotted underline (`readerpod-highlight-blue-noted`)!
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

    // Re-click Highlight #1 so screenshot shows BOTH plain yellow + blue dotted-note highlight + 4-color Shadow DOM Popover!
    await articlePage.mouse.click(hl1Point.x, hl1Point.y);
    await expect(popover).toBeVisible();
    await saveScreenshotIfConfigured(articlePage, 'ext-live-highlights-popover.png');

    // Reload page (true revisit!) -> dynamic auto-restore content script repaints BOTH highlights automatically!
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

    // Click restored Highlight #1 and Delete it -> removed from server AND CSS.highlights!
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
    await expect(articlePage.getByTestId('readerpod-highlight-popover')).toBeVisible();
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

    // Verify restricted URL guard renders friendly UI without crashing
    // (opening popup directly without targetTabId inspects its own chrome-extension:// tab URL!)
    const restrictedPopup = await context.newPage();
    await restrictedPopup.setViewportSize({ width: 344, height: 320 });
    await restrictedPopup.goto(`chrome-extension://${extensionId}/popup.html`);
    await expect(restrictedPopup.getByTestId('popup-restricted-url')).toBeVisible();

    // Sign out -> revokes token on server and returns to pure OAuth Sign-In view
    await restrictedPopup.getByTestId('signout-btn').click();
    await expect(restrictedPopup.getByTestId('popup-signed-out')).toBeVisible();
    expect(mockServer.revokeCount).toBe(1);
    await restrictedPopup.close();
  });
});
