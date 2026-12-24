import crypto from 'node:crypto';
import http from 'node:http';

export interface MockHighlightRecord {
  id: string;
  library_item_id: string;
  article_id: string;
  quoted_text: string;
  prefix_context: string;
  suffix_context: string;
  note_body: string;
  color: string;
  source_context: 'web' | 'reader';
  web_selector: Record<string, unknown> | null;
  created_at: string;
  updated_at: string;
}

export interface MockItemRecord {
  library_item_id: string;
  article_id: string;
  normalized_url: string;
  page_title: string;
  visibility_zone: 'public' | 'private';
  state: 'queue' | 'archive';
  tags: string[];
  note: string;
  dom_html: string | null;
}

export interface MockServerState {
  port: number;
  baseUrl: string;
  expectedToken: string;
  authCodes: Map<string, { codeChallenge: string; redirectUri: string; clientId: string; used: boolean }>;
  itemsByUrl: Map<string, MockItemRecord>;
  highlightsById: Map<string, MockHighlightRecord>;
  importCalls: Array<{
    idempotencyKey: string;
    body: Record<string, unknown>;
    status: number;
  }>;
  itemPatchCalls: Array<{
    itemId: string;
    body: Record<string, unknown>;
  }>;
  tokenExchanges: Array<Record<string, unknown>>;
  revokeCount: number;
  setNextPatchError: (status: number, message: string) => void;
  setNextImportError: (status: number, message: string) => void;
  close: () => Promise<void>;
}

function sha256Base64Url(input: string): string {
  return crypto
    .createHash('sha256')
    .update(input, 'utf8')
    .digest('base64')
    .replace(/\+/g, '-')
    .replace(/\//g, '_')
    .replace(/=+$/g, '');
}

function normalizeSimpleUrl(raw: string): string {
  const u = new URL(raw);
  for (const key of Array.from(u.searchParams.keys())) {
    if (key.startsWith('utm_') || key === 'fbclid' || key === 'ref') {
      u.searchParams.delete(key);
    }
  }
  u.hash = '';
  return u.toString();
}

function readJsonBody(req: http.IncomingMessage): Promise<Record<string, unknown>> {
  return new Promise((resolve, reject) => {
    const chunks: Buffer[] = [];
    req.on('data', (c: Buffer) => chunks.push(c));
    req.on('end', () => {
      const raw = Buffer.concat(chunks).toString('utf8');
      if (!raw) {
        resolve({});
        return;
      }
      try {
        resolve(JSON.parse(raw) as Record<string, unknown>);
      } catch (err) {
        reject(err);
      }
    });
    req.on('error', reject);
  });
}

function sendJson(res: http.ServerResponse, status: number, payload: unknown): void {
  const body = JSON.stringify(payload);
  res.writeHead(status, {
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': 'private, no-store',
    'Access-Control-Allow-Origin': '*',
    'Access-Control-Allow-Headers': 'Authorization, Content-Type, Idempotency-Key',
    'Access-Control-Allow-Methods': 'GET, POST, PATCH, DELETE, OPTIONS',
  });
  res.end(body);
}

const ARTICLE_HTML = `<!doctype html>
<html lang="en">
  <head>
    <meta charset="utf-8" />
    <title>Why Calm Software Outlasts Noisy Tools — The Craft Journal</title>
    <meta property="og:title" content="Why Calm Software Outlasts Noisy Tools" />
    <meta name="author" content="Elena Vance" />
    <meta property="article:published_time" content="2026-12-18T09:30:00Z" />
    <style>
      body {
        margin: 0;
        padding: 48px 24px 96px;
        background: #fafaf9;
        color: #1c1917;
        font-family: Georgia, "Iowan Old Style", "Palatino Linotype", serif;
        line-height: 1.75;
      }
      article {
        max-width: 680px;
        margin: 0 auto;
        background: #ffffff;
        padding: 48px 56px;
        border-radius: 16px;
        border: 1px solid #e7e5e4;
        box-shadow: 0 2px 12px rgba(28, 25, 23, 0.04);
      }
      .kicker {
        font-family: -apple-system, BlinkMacSystemFont, sans-serif;
        font-size: 12px;
        font-weight: 600;
        text-transform: uppercase;
        letter-spacing: 0.08em;
        color: #78716c;
        margin-bottom: 12px;
      }
      h1 {
        font-size: 34px;
        line-height: 1.2;
        margin: 0 0 14px;
        letter-spacing: -0.02em;
      }
      .byline {
        font-family: -apple-system, BlinkMacSystemFont, sans-serif;
        font-size: 13px;
        color: #78716c;
        margin-bottom: 32px;
        padding-bottom: 20px;
        border-bottom: 1px solid #e7e5e4;
      }
      p {
        font-size: 18px;
        margin: 0 0 22px;
      }
      .hidden-paywall-chrome {
        display: none;
      }
      figure {
        margin: 48px 0 28px;
      }
      #lazy-diagram {
        display: block;
        width: 100%;
        height: 4px;
        opacity: 0;
      }
      figcaption {
        font-family: -apple-system, BlinkMacSystemFont, sans-serif;
        font-size: 12px;
        color: #78716c;
        margin-top: 8px;
      }
    </style>
  </head>
  <body>
    <article id="essay-article">
      <div class="kicker">The Craft Journal · Editorial Essay</div>
      <h1>Why Calm Software Outlasts Noisy Tools</h1>
      <div class="byline">By Elena Vance · December 18, 2026 · 6 min read</div>

      <p id="para-1">
        Great reading tools disappear behind the text. When software interrupts every selection with flashing popups or mutates the document tree underneath a modern web application, it quietly erodes trust.
      </p>

      <p id="para-2">
        Zero DOM mutation via the native CSS Custom Highlight API preserves every host framework while keeping annotations crisp, responsive, and effortlessly synced across web and mobile libraries.
      </p>

      <p id="para-3">
        Resilient W3C text quote selectors anchor passages by exact text and surrounding context, allowing readers to revisit an essay weeks later and find their notes intact.
      </p>

      <div class="hidden-paywall-chrome">HIDDEN_BANNER_SHOULD_NOT_BE_CAPTURED</div>
      <figure>
        <img
          id="lazy-diagram"
          src="data:image/gif;base64,R0lGODlhAQABAAAAACw="
          data-src="/media/calm-diagram.svg"
          alt="Calm software architecture diagram"
          width="480"
          height="120"
        />
        <figcaption>Figure 1: Separation of host page DOM and highlight overlay.</figcaption>
      </figure>

      <readerpod-shadow-callout id="shadow-callout">
        <span slot="heading">Subscriber Note</span>
      </readerpod-shadow-callout>
    </article>

    <script>
      window.__unsafeScriptMarker = true;
      const callout = document.getElementById('shadow-callout');
      if (callout && !callout.shadowRoot) {
        const sr = callout.attachShadow({ mode: 'open' });
        sr.innerHTML = '<div style="margin-top:20px;padding:14px 18px;border:1px solid #d6d3d1;background:#f5f5f4;border-radius:8px;font-family:-apple-system,sans-serif;font-size:14px;"><strong><slot name="heading"></slot>:</strong> Shadow DOM callout paragraph preserved privately.</div>';
      }
    </script>
  </body>
</html>`;

export async function startMockReaderPodServer(port = 18923): Promise<MockServerState> {
  const expectedToken = 'rp_ext_e2e_mock_bearer_token_2026';
  const authCodes = new Map<
    string,
    { codeChallenge: string; redirectUri: string; clientId: string; used: boolean }
  >();
  const itemsByUrl = new Map<string, MockItemRecord>();
  const highlightsById = new Map<string, MockHighlightRecord>();
  const importCalls: MockServerState['importCalls'] = [];
  const itemPatchCalls: MockServerState['itemPatchCalls'] = [];
  const tokenExchanges: Array<Record<string, unknown>> = [];
  let revokeCount = 0;
  let nextPatchError: { status: number; message: string } | null = null;
  let nextImportError: { status: number; message: string } | null = null;
  let seq = 1;

  const requireAuth = (req: http.IncomingMessage, res: http.ServerResponse): boolean => {
    const auth = req.headers.authorization ?? '';
    if (auth !== `Bearer ${expectedToken}`) {
      sendJson(res, 401, { error_code: 'unauthorized', message: 'Invalid or expired token.' });
      return false;
    }
    return true;
  };

  const server = http.createServer(async (req, res) => {
    const reqUrl = new URL(req.url ?? '/', `http://127.0.0.1:${port}`);
    const pathname = reqUrl.pathname;

    if (req.method === 'OPTIONS') {
      res.writeHead(204, {
        'Access-Control-Allow-Origin': '*',
        'Access-Control-Allow-Headers': 'Authorization, Content-Type, Idempotency-Key',
        'Access-Control-Allow-Methods': 'GET, POST, PATCH, DELETE, OPTIONS',
      });
      res.end();
      return;
    }

    // 1. Realistic article fixture page
    if (req.method === 'GET' && pathname === '/articles/calm-software') {
      res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
      res.end(ARTICLE_HTML);
      return;
    }

    if (req.method === 'GET' && pathname === '/media/calm-diagram.svg') {
      res.writeHead(200, { 'Content-Type': 'image/svg+xml' });
      res.end(
        '<svg xmlns="http://www.w3.org/2000/svg" width="480" height="120"><rect width="480" height="120" rx="10" fill="#f5f5f4"/><text x="24" y="66" font-family="sans-serif" font-size="14" fill="#57534e">Calm Architecture Diagram</text></svg>',
      );
      return;
    }

    // 2. Mock OAuth /oauth/authorize consent page
    if (req.method === 'GET' && pathname === '/oauth/authorize') {
      const clientId = reqUrl.searchParams.get('client_id') ?? '';
      const codeChallenge = reqUrl.searchParams.get('code_challenge') ?? '';
      const state = reqUrl.searchParams.get('state') ?? '';
      const redirectUri = reqUrl.searchParams.get('redirect_uri') ?? '';
      const extensionId = reqUrl.searchParams.get('extension_id') ?? '';
      const code = `rp_code_e2e_${seq++}`;

      authCodes.set(code, {
        codeChallenge,
        redirectUri,
        clientId,
        used: false,
      });

      const defaultCallback = `http://127.0.0.1:${port}/oauth/callback`;
      let callbackUrl: URL;
      try {
        const candidate = new URL(redirectUri || defaultCallback);
        callbackUrl =
          candidate.origin === `http://127.0.0.1:${port}` && candidate.pathname === '/oauth/callback'
            ? candidate
            : new URL(defaultCallback);
      } catch {
        callbackUrl = new URL(defaultCallback);
      }
      callbackUrl.searchParams.set('code', code);
      callbackUrl.searchParams.set('state', state);
      callbackUrl.searchParams.set('extension_id', extensionId);

      const escapeHtml = (val: string): string =>
        val
          .replace(/&/g, '&amp;')
          .replace(/</g, '&lt;')
          .replace(/>/g, '&gt;')
          .replace(/"/g, '&quot;')
          .replace(/'/g, '&#39;');

      res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
      res.end(`<!doctype html>
      <html>
        <head><title>Authorize ReaderPod Browser Extension</title></head>
        <body style="font-family:-apple-system,sans-serif;padding:40px;">
          <h1>Authorize ReaderPod Browser Extension</h1>
          <p id="client-info">Client: ${escapeHtml(clientId)}</p>
          <a id="approve-oauth" href="${escapeHtml(callbackUrl.toString())}">Authorize</a>
        </body>
      </html>`);
      return;
    }

    // 3. Mock OAuth /oauth/callback handoff page (reads query params client-side, zero reflection)
    if (req.method === 'GET' && pathname === '/oauth/callback') {
      res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
      res.end(`<!doctype html>
      <html>
        <head><title>ReaderPod OAuth Callback</title></head>
        <body style="font-family:-apple-system,sans-serif;padding:40px;">
          <div id="oauth-status">Connecting…</div>
          <script>
            (function() {
              const params = new URLSearchParams(window.location.search);
              const extId = params.get('extension_id') || '';
              const code = params.get('code') || '';
              const state = params.get('state') || '';
              const statusEl = document.getElementById('oauth-status');
              if (!window.chrome || !chrome.runtime || !chrome.runtime.sendMessage) {
                statusEl.textContent = 'NO_EXTENSION_RUNTIME';
                return;
              }
              chrome.runtime.sendMessage(
                extId,
                { type: 'READERPOD_OAUTH_CALLBACK', code, state },
                function(resp) {
                  if (chrome.runtime.lastError) {
                    statusEl.textContent = 'ERR:' + chrome.runtime.lastError.message;
                    return;
                  }
                  statusEl.textContent = resp && resp.ok ? 'CONNECTED' : 'FAILED:' + (resp && resp.error || 'unknown');
                }
              );
            })();
          </script>
        </body>
      </html>`);
      return;
    }

    // 4. POST /v1/extended/extensions/oauth/token (PKCE S256 verification!)
    if (req.method === 'POST' && pathname === '/v1/extended/extensions/oauth/token') {
      const body = await readJsonBody(req);
      tokenExchanges.push(body);
      const code = String(body.code ?? '');
      const verifier = String(body.code_verifier ?? '');
      const clientId = String(body.client_id ?? '');
      const redirectUri = String(body.redirect_uri ?? '');

      const record = authCodes.get(code);
      if (
        !record ||
        record.used ||
        body.grant_type !== 'authorization_code' ||
        record.clientId !== clientId ||
        record.redirectUri !== redirectUri ||
        sha256Base64Url(verifier) !== record.codeChallenge
      ) {
        sendJson(res, 400, { error_code: 'invalid_grant', message: 'PKCE verification failed.' });
        return;
      }

      record.used = true;
      sendJson(res, 200, {
        access_token: expectedToken,
        token_type: 'Bearer',
        scopes: ['import:write', 'highlights:read', 'highlights:write'],
        token_info: {
          id: '11111111-1111-4111-8111-111111111111',
          browser: 'chrome',
          label: 'ReaderPod Browser Extension',
          scopes: ['import:write', 'highlights:read', 'highlights:write'],
          created_at: new Date().toISOString(),
        },
        user: { email: 'alex@getreaderpod.app' },
      });
      return;
    }

    // 5. POST /v1/extended/extensions/oauth/revoke
    if (req.method === 'POST' && pathname === '/v1/extended/extensions/oauth/revoke') {
      if (!requireAuth(req, res)) return;
      revokeCount += 1;
      res.writeHead(204);
      res.end();
      return;
    }

    // 6. POST /v1/extended/extensions/imports
    if (req.method === 'POST' && pathname === '/v1/extended/extensions/imports') {
      if (!requireAuth(req, res)) return;
      if (nextImportError) {
        const err = nextImportError;
        nextImportError = null;
        sendJson(res, err.status, { error_code: 'import_rejected', message: err.message });
        return;
      }
      const idemKey = String(req.headers['idempotency-key'] ?? '');
      if (idemKey.length < 8) {
        sendJson(res, 400, { error_code: 'invalid_idempotency_key', message: 'Missing key' });
        return;
      }
      const body = await readJsonBody(req);
      const normUrl = normalizeSimpleUrl(String(body.url ?? ''));
      const captureMode = String(body.capture_mode ?? 'url_only');

      const existing = itemsByUrl.get(normUrl);
      const deduplicated = Boolean(existing);
      const item: MockItemRecord = existing ?? {
        library_item_id: `22222222-2222-4222-8222-${String(seq++).padStart(12, '0')}`,
        article_id: `33333333-3333-4333-8333-${String(seq++).padStart(12, '0')}`,
        normalized_url: normUrl,
        page_title: String(body.page_title ?? 'Untitled'),
        visibility_zone: captureMode === 'authorized_dom' ? 'private' : 'public',
        state: 'queue',
        tags: [],
        note: '',
        dom_html: null,
      };

      if (captureMode === 'authorized_dom') {
        item.visibility_zone = 'private';
        item.dom_html = String(body.dom_html ?? '');
      }
      // Match real Django additive re-save semantics on POST /imports
      if (Array.isArray(body.tags) && body.tags.length > 0) {
        item.tags = Array.from(new Set([...item.tags, ...body.tags.map(String)]));
      }
      if (typeof body.note === 'string' && body.note.length > 0) {
        item.note = body.note;
      }
      if (body.state === 'queue' || body.state === 'archive') {
        item.state = body.state;
      }
      itemsByUrl.set(normUrl, item);

      const status = deduplicated ? 200 : 201;
      importCalls.push({ idempotencyKey: idemKey, body, status });

      sendJson(res, status, {
        library_item_id: item.library_item_id,
        article_id: item.article_id,
        import_status: 'ready',
        visibility_zone: item.visibility_zone,
        state: item.state,
        deduplicated,
      });
      return;
    }

    // 6b. PATCH /v1/extended/extensions/items/:id (explicit replacement of tags/note/state)
    const itemPatchMatch = pathname.match(/^\/v1\/extended\/extensions\/items\/([^/]+)$/);
    if (itemPatchMatch && req.method === 'PATCH') {
      if (!requireAuth(req, res)) return;
      const itemId = decodeURIComponent(itemPatchMatch[1]!);
      const target = Array.from(itemsByUrl.values()).find(
        (rec) => rec.library_item_id === itemId,
      );
      if (!target) {
        sendJson(res, 404, { error_code: 'not_found', message: 'Library item not found.' });
        return;
      }
      const body = await readJsonBody(req);
      if (nextPatchError) {
        const err = nextPatchError;
        nextPatchError = null;
        sendJson(res, err.status, { error_code: 'validation_error', message: err.message });
        return;
      }
      itemPatchCalls.push({ itemId, body });

      if (Object.prototype.hasOwnProperty.call(body, 'tags') && Array.isArray(body.tags)) {
        target.tags = body.tags.map(String);
      }
      if (Object.prototype.hasOwnProperty.call(body, 'note') && typeof body.note === 'string') {
        target.note = body.note;
      }
      if (body.state === 'queue' || body.state === 'archive') {
        target.state = body.state;
      }

      sendJson(res, 200, {
        library_item_id: target.library_item_id,
        article_id: target.article_id,
        state: target.state,
        tags: target.tags,
        note: target.note,
        updated_at: new Date().toISOString(),
      });
      return;
    }

    // 7. GET /v1/extended/extensions/lookup
    if (req.method === 'GET' && pathname === '/v1/extended/extensions/lookup') {
      if (!requireAuth(req, res)) return;
      const rawUrl = reqUrl.searchParams.get('url') ?? '';
      const normUrl = normalizeSimpleUrl(rawUrl);
      const item = itemsByUrl.get(normUrl);
      const highlights = Array.from(highlightsById.values()).filter(
        (h) => item && h.library_item_id === item.library_item_id,
      );
      sendJson(res, 200, {
        saved: Boolean(item),
        normalized_url: normUrl,
        library_item_id: item?.library_item_id ?? null,
        article_id: item?.article_id ?? null,
        state: item?.state ?? null,
        tags: item?.tags ?? [],
        note: item?.note ?? '',
        highlights,
      });
      return;
    }

    // 8. POST /v1/extended/extensions/highlights
    if (req.method === 'POST' && pathname === '/v1/extended/extensions/highlights') {
      if (!requireAuth(req, res)) return;
      const body = await readJsonBody(req);
      const normUrl = normalizeSimpleUrl(String(body.url ?? ''));
      let item = itemsByUrl.get(normUrl);
      if (!item) {
        item = {
          library_item_id: `22222222-2222-4222-8222-${String(seq++).padStart(12, '0')}`,
          article_id: `33333333-3333-4333-8333-${String(seq++).padStart(12, '0')}`,
          normalized_url: normUrl,
          page_title: String(body.page_title ?? 'Untitled'),
          visibility_zone: 'public',
          state: 'queue',
          tags: [],
          note: '',
          dom_html: null,
        };
        itemsByUrl.set(normUrl, item);
      }

      const id = `44444444-4444-4444-8444-${String(seq++).padStart(12, '0')}`;
      const nowIso = new Date().toISOString();
      const highlight: MockHighlightRecord = {
        id,
        library_item_id: item.library_item_id,
        article_id: item.article_id,
        quoted_text: String(body.quoted_text ?? ''),
        prefix_context: String(body.prefix_context ?? ''),
        suffix_context: String(body.suffix_context ?? ''),
        note_body: String(body.note_body ?? ''),
        color: String(body.color ?? 'yellow'),
        source_context: 'web',
        web_selector:
          body.web_selector && typeof body.web_selector === 'object'
            ? (body.web_selector as Record<string, unknown>)
            : null,
        created_at: nowIso,
        updated_at: nowIso,
      };
      highlightsById.set(id, highlight);

      sendJson(res, 201, {
        highlight,
        library_item_id: item.library_item_id,
        article_id: item.article_id,
      });
      return;
    }

    // 9. PATCH / DELETE /v1/extended/extensions/highlights/:id
    const hlMatch = pathname.match(/^\/v1\/extended\/extensions\/highlights\/([^/]+)$/);
    if (hlMatch && (req.method === 'PATCH' || req.method === 'DELETE')) {
      if (!requireAuth(req, res)) return;
      const id = decodeURIComponent(hlMatch[1]!);
      const existing = highlightsById.get(id);
      if (!existing) {
        sendJson(res, 404, { error_code: 'not_found', message: 'Highlight not found' });
        return;
      }

      if (req.method === 'DELETE') {
        highlightsById.delete(id);
        res.writeHead(204, {
          'Access-Control-Allow-Origin': '*',
        });
        res.end();
        return;
      }

      const body = await readJsonBody(req);
      if (typeof body.note_body === 'string') {
        existing.note_body = body.note_body;
      }
      if (typeof body.color === 'string') {
        existing.color = body.color;
      }
      existing.updated_at = new Date().toISOString();
      highlightsById.set(id, existing);
      sendJson(res, 200, { highlight: existing });
      return;
    }

    sendJson(res, 404, { error_code: 'not_found', message: `Unknown path: ${pathname}` });
  });

  await new Promise<void>((resolve, reject) => {
    server.once('error', reject);
    server.listen(port, '127.0.0.1', () => resolve());
  });

  return {
    port,
    baseUrl: `http://127.0.0.1:${port}`,
    expectedToken,
    authCodes,
    itemsByUrl,
    highlightsById,
    importCalls,
    itemPatchCalls,
    tokenExchanges,
    get revokeCount() {
      return revokeCount;
    },
    setNextPatchError(status: number, message: string) {
      nextPatchError = { status, message };
    },
    setNextImportError(status: number, message: string) {
      nextImportError = { status, message };
    },
    close: () =>
      new Promise<void>((resolve, reject) => {
        server.close((err) => (err ? reject(err) : resolve()));
      }),
  };
}
