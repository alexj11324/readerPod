#!/usr/bin/env node
/**
 * Live Playwright verification & Desktop (1440x900) + Narrow (430x900) screenshot capture
 * for the ReaderPod Web App.
 *
 * Defaults OUTPUT_DIR to os.tmpdir()/readerpod-web-screenshots (override via SCREENSHOT_OUTPUT_DIR).
 */
import http from 'node:http';
import os from 'node:os';
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { chromium } from 'playwright-core';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const WEB_DIR = path.resolve(__dirname, '..');
const OUTPUT_DIR =
  process.env.SCREENSHOT_OUTPUT_DIR ||
  path.join(os.tmpdir(), 'readerpod-web-screenshots');

const CHROME_PATH =
  process.env.CHROME_EXECUTABLE_PATH ||
  '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome';

fs.mkdirSync(OUTPUT_DIR, { recursive: true });

const ITEM_EN_ID = '11111111-1111-4111-8111-111111111111';
const ART_EN_ID = 'aaaa1111-1111-4111-8111-111111111111';

const ITEM_ZH_ID = '22222222-2222-4222-8222-222222222222';
const ART_ZH_ID = 'bbbb2222-2222-4222-8222-222222222222';

const ITEM_3_ID = '33333333-3333-4333-8333-333333333333';
const ART_3_ID = 'cccc3333-3333-4333-8333-333333333333';

const ITEM_4_ID = '44444444-4444-4444-8444-444444444444';
const ART_4_ID = 'dddd4444-4444-4444-8444-444444444444';

const ITEM_5_ID = '55555555-5555-4555-8555-555555555555';
const ART_5_ID = 'eeee5555-5555-4555-8555-555555555555';

const ITEM_FEED_ID = '66666666-6666-4666-8666-666666666666';
const ART_FEED_ID = 'ffff6666-6666-4666-8666-666666666666';

const initialItems = [
  {
    id: ITEM_EN_ID,
    article_id: ART_EN_ID,
    state: 'queue',
    queue_order: 1000,
    is_pinned: true,
    is_favorite: true,
    tags: ['essays', 'reading'],
    note: 'Revisit the link between clear writing and clear thinking.',
    progress_locator_id: 'blk_v1_0002_en',
    progress_ratio: 0.34,
    is_completed: false,
    read_revision: 3,
    saved_via: 'browser_extension',
    import_status: 'ready',
    saved_at: '2026-12-22T09:15:00Z',
    article: {
      id: ART_EN_ID,
      source_type: 'web',
      canonical_url: 'https://paulgraham.com/read.html',
      source_domain: 'paulgraham.com',
      title: 'The Need to Read',
      authors: ['Paul Graham'],
      published_at: '2022-11-01T00:00:00Z',
      detected_language: 'en',
      access_state: 'public_full',
      fallback_reason: null,
      word_count: 1580,
      duration_seconds: null,
      content_version: 1,
    },
  },
  {
    id: ITEM_ZH_ID,
    article_id: ART_ZH_ID,
    state: 'queue',
    queue_order: 2000,
    is_pinned: false,
    is_favorite: true,
    tags: ['design', 'knowledge'],
    note: '',
    progress_locator_id: null,
    progress_ratio: 0.12,
    is_completed: false,
    read_revision: 1,
    saved_via: 'browser_extension',
    import_status: 'ready',
    saved_at: '2026-12-21T16:40:00Z',
    article: {
      id: ART_ZH_ID,
      source_type: 'web',
      canonical_url: 'https://sspai.com/post/calm-reading-library',
      source_domain: 'sspai.com',
      title: '深度阅读的数字秩序：在信息洪流中重建个人知识库',
      authors: ['林致远'],
      published_at: '2026-11-18T00:00:00Z',
      detected_language: 'zh-Hans',
      access_state: 'public_full',
      fallback_reason: null,
      word_count: 2700,
      duration_seconds: null,
      content_version: 1,
    },
  },
  {
    id: ITEM_3_ID,
    article_id: ART_3_ID,
    state: 'queue',
    queue_order: 3000,
    is_pinned: false,
    is_favorite: false,
    tags: ['software', 'craft'],
    note: '',
    progress_locator_id: null,
    progress_ratio: 0,
    is_completed: false,
    read_revision: 1,
    saved_via: 'manual',
    import_status: 'ready',
    saved_at: '2026-12-20T18:10:00Z',
    article: {
      id: ART_3_ID,
      source_type: 'web',
      canonical_url: 'https://craigmod.com/essays/fast_software/',
      source_domain: 'craigmod.com',
      title: 'Fast Software, the Best Software',
      authors: ['Craig Mod'],
      published_at: '2019-06-12T00:00:00Z',
      detected_language: 'en',
      access_state: 'public_full',
      fallback_reason: null,
      word_count: 2925,
      duration_seconds: null,
      content_version: 1,
    },
  },
  {
    id: ITEM_4_ID,
    article_id: ART_4_ID,
    state: 'queue',
    queue_order: 4000,
    is_pinned: false,
    is_favorite: false,
    tags: ['essays', 'craft'],
    note: '',
    progress_locator_id: null,
    progress_ratio: 0,
    is_completed: false,
    read_revision: 1,
    saved_via: 'share_extension',
    import_status: 'ready',
    saved_at: '2026-12-19T14:22:00Z',
    article: {
      id: ART_4_ID,
      source_type: 'web',
      canonical_url: 'https://www.robinsloan.com/notes/home-cooked-app/',
      source_domain: 'robinsloan.com',
      title: 'An App Can Be a Home-Cooked Meal',
      authors: ['Robin Sloan'],
      published_at: '2020-05-03T00:00:00Z',
      detected_language: 'en',
      access_state: 'public_full',
      fallback_reason: null,
      word_count: 2025,
      duration_seconds: null,
      content_version: 1,
    },
  },
  {
    id: ITEM_5_ID,
    article_id: ART_5_ID,
    state: 'queue',
    queue_order: 5000,
    is_pinned: false,
    is_favorite: false,
    tags: ['systems', 'design'],
    note: 'Foundational paper on local-first ownership, offline resilience, and user-controlled sync.',
    progress_locator_id: null,
    progress_ratio: 1,
    is_completed: true,
    read_revision: 2,
    saved_via: 'manual',
    import_status: 'ready',
    saved_at: '2026-12-18T08:00:00Z',
    article: {
      id: ART_5_ID,
      source_type: 'web',
      canonical_url: 'https://www.inkandswitch.com/local-first/',
      source_domain: 'inkandswitch.com',
      title: 'Local-First Software: You Own Your Data, in spite of the Cloud',
      authors: ['Martin Kleppmann', 'Adam Wiggins'],
      published_at: '2019-04-01T00:00:00Z',
      detected_language: 'en',
      access_state: 'public_full',
      fallback_reason: null,
      word_count: 5400,
      duration_seconds: null,
      content_version: 1,
    },
  },
  {
    id: ITEM_FEED_ID,
    article_id: ART_FEED_ID,
    state: 'inbox',
    queue_order: 1000,
    is_pinned: false,
    is_favorite: false,
    tags: ['design'],
    note: '',
    progress_locator_id: null,
    progress_ratio: 0,
    is_completed: false,
    read_revision: 1,
    saved_via: 'rss',
    import_status: 'ready',
    saved_at: '2026-12-22T07:30:00Z',
    article: {
      id: ART_FEED_ID,
      source_type: 'web',
      canonical_url: 'https://daringfireball.net/2026/12/reading_craft',
      source_domain: 'daringfireball.net',
      title: 'Typography as Quiet Architecture on Modern Displays',
      authors: ['John Gruber'],
      published_at: '2026-12-21T00:00:00Z',
      detected_language: 'en',
      access_state: 'public_full',
      fallback_reason: null,
      word_count: 1350,
      duration_seconds: null,
      content_version: 1,
    },
  },
];

const contentByItemId = {
  [ITEM_EN_ID]: {
    schema_version: 1,
    article_id: ART_EN_ID,
    content_version: 1,
    detected_language: 'en',
    content_format: 'markdown_v1',
    blocks: [
      {
        locator_id: 'blk_v1_0000_en',
        position: 0,
        block_type: 'paragraph',
        level: null,
        plain_text:
          'In the 1960s, Richard Overton noticed that most students arrived at university unable to distinguish reading for coverage from reading for understanding. You can skim twenty summaries in an afternoon and retain almost nothing, whereas one carefully read essay can rearrange the furniture of your mind for a decade.',
        rich_spans: [
          { start: 101, end: 121, kind: 'italic', href: null },
          { start: 127, end: 152, kind: 'bold', href: null },
        ],
      },
      {
        locator_id: 'blk_v1_0001_en',
        position: 1,
        block_type: 'paragraph',
        level: null,
        plain_text:
          'Why is it so important to read well? Because good writing is not merely transcription of preexisting thoughts. Good writing is a way of thinking carefully, testing each claim against resistance until only durable ideas remain standing.',
        rich_spans: [],
      },
      {
        locator_id: 'blk_v1_0002_en',
        position: 2,
        block_type: 'heading',
        level: 2,
        plain_text: 'Writing and Thinking Are Tightly Coupled',
        rich_spans: [],
      },
      {
        locator_id: 'blk_v1_0003_en',
        position: 3,
        block_type: 'paragraph',
        level: null,
        plain_text:
          'If you want to think clearly, you have to learn to write clearly, and if you want to write clearly, you have to read generously. Reading exposes you to the cadence of sharp arguments, the economy of precise verbs, and the patience required to build an explanation from first principles.',
        rich_spans: [],
      },
      {
        locator_id: 'blk_v1_0004_en',
        position: 4,
        block_type: 'blockquote',
        level: null,
        plain_text:
          'A calm reading environment does not compete with the text; it steps back so the author and reader can meet without noise.',
        rich_spans: [],
      },
      {
        locator_id: 'blk_v1_0005_en',
        position: 5,
        block_type: 'paragraph',
        level: null,
        plain_text:
          'Notice how tools shape habits. When every paragraph is surrounded by algorithmic sidebars, notification badges, and autoplay banners, your attention fragments into three-second loops. Moving an essay into a quiet personal library restores the tempo of deliberate thought.',
        rich_spans: [],
      },
      {
        locator_id: 'blk_v1_0006_en',
        position: 6,
        block_type: 'heading',
        level: 2,
        plain_text: 'Marginalia Turns Reading Into Dialogue',
        rich_spans: [],
      },
      {
        locator_id: 'blk_v1_0007_en',
        position: 7,
        block_type: 'paragraph',
        level: null,
        plain_text:
          'Great readers rarely leave pages pristine. They underline a surprising turn of phrase, pause to scribble a counterexample in the margin, and connect a fresh insight to something they read two years earlier. Over time, those small highlights compound into an index of your own curiosity.',
        rich_spans: [],
      },
    ],
  },
  [ITEM_ZH_ID]: {
    schema_version: 1,
    article_id: ART_ZH_ID,
    content_version: 1,
    detected_language: 'zh-Hans',
    content_format: 'markdown_v1',
    blocks: [
      {
        locator_id: 'blk_v1_0000_zh',
        position: 0,
        block_type: 'paragraph',
        level: null,
        plain_text:
          '信息获取的成本已经趋近于零，但真正稀缺的资源是连续而不被打断的专注时间。当我们每天在社交信息流与订阅推送之间疲于奔命时，阅读往往退化为浅层的标题浏览。',
        rich_spans: [],
      },
      {
        locator_id: 'blk_v1_0001_zh',
        position: 1,
        block_type: 'heading',
        level: 2,
        plain_text: '把“收藏夹”变成可复用的个人图书馆',
        rich_spans: [],
      },
      {
        locator_id: 'blk_v1_0002_zh',
        position: 2,
        block_type: 'paragraph',
        level: null,
        plain_text:
          '好的稍后阅读工具并不只是把网页存下来，而是帮助读者完成“发现 — 沉浸阅读 — 划线批注 — 长期检索”的完整闭环。中文排版 🚀 核心原则在于克制的留白、清晰的行距与准确的字体层级。',
        rich_spans: [{ start: 63, end: 67, kind: 'bold', href: null }],
      },
      {
        locator_id: 'blk_v1_0003_zh',
        position: 3,
        block_type: 'blockquote',
        level: null,
        plain_text:
          '每一次克制的划线与旁注，都是在给未来的自己留下一枚能够迅速回到思考现场的坐标。',
        rich_spans: [],
      },
      {
        locator_id: 'blk_v1_0004_zh',
        position: 4,
        block_type: 'paragraph',
        level: null,
        plain_text:
          '无论是在网页端、浏览器扩展中，还是在 iPhone 与 iPad 上，统一的 UTF-16 锚点协议保证了每一条高亮与笔记都能精确还原，不会因为跨端同步而错位或丢失。',
        rich_spans: [],
      },
    ],
  },
};

const annotationsStore = [
  {
    id: 'ann-en-plain',
    library_item_id: ITEM_EN_ID,
    article_id: ART_EN_ID,
    content_version: 1,
    kind: 'highlight',
    start_locator_id: 'blk_v1_0001_en',
    end_locator_id: 'blk_v1_0001_en',
    start_offset: 111,
    end_offset: 234,
    quoted_text:
      'Good writing is a way of thinking carefully, testing each claim against resistance until only durable ideas remain standing.',
    note_body: '',
    color: 'yellow',
    view_language: 'en',
    view_mode: 'original',
    prefix_context: 'merely transcription of preexisting thoughts. ',
    suffix_context: '',
    track: 'original',
    presentation_style: 'highlight',
    source_context: 'reader',
    web_selector: {
      type: 'TextQuoteSelector',
      exact:
        'Good writing is a way of thinking carefully, testing each claim against resistance until only durable ideas remain standing.',
    },
    created_at: '2026-12-22T09:20:00Z',
    updated_at: '2026-12-22T09:20:00Z',
  },
  {
    id: 'ann-en-noted',
    library_item_id: ITEM_EN_ID,
    article_id: ART_EN_ID,
    content_version: 1,
    kind: 'highlight',
    start_locator_id: 'blk_v1_0003_en',
    end_locator_id: 'blk_v1_0003_en',
    start_offset: 0,
    end_offset: 127,
    quoted_text:
      'If you want to think clearly, you have to learn to write clearly, and if you want to write clearly, you have to read generously.',
    note_body:
      'Echoes Leslie Lamport: if you are thinking without writing, you only think you are thinking.',
    color: 'blue',
    view_language: 'en',
    view_mode: 'original',
    prefix_context: '',
    suffix_context: ' Reading exposes you to the cadence of sharp arguments,',
    track: 'original',
    presentation_style: 'highlight',
    source_context: 'reader',
    web_selector: {
      type: 'TextQuoteSelector',
      exact:
        'If you want to think clearly, you have to learn to write clearly, and if you want to write clearly, you have to read generously.',
    },
    created_at: '2026-12-22T09:24:00Z',
    updated_at: '2026-12-22T09:24:00Z',
  },
  {
    id: 'ann-en-underline',
    library_item_id: ITEM_EN_ID,
    article_id: ART_EN_ID,
    content_version: 1,
    kind: 'highlight',
    start_locator_id: 'blk_v1_0003_en',
    end_locator_id: 'blk_v1_0003_en',
    start_offset: 185,
    end_offset: 285,
    quoted_text:
      'the economy of precise verbs, and the patience required to build an explanation from first principles',
    note_body: '',
    color: 'pink',
    view_language: 'en',
    view_mode: 'original',
    prefix_context: 'cadence of sharp arguments, ',
    suffix_context: '.',
    track: 'original',
    presentation_style: 'underline',
    source_context: 'reader',
    web_selector: {
      type: 'TextQuoteSelector',
      exact:
        'the economy of precise verbs, and the patience required to build an explanation from first principles',
    },
    created_at: '2026-12-22T09:26:00Z',
    updated_at: '2026-12-22T09:26:00Z',
  },
  {
    id: 'ann-en-openweb',
    library_item_id: ITEM_EN_ID,
    article_id: ART_EN_ID,
    content_version: 1,
    kind: 'highlight',
    start_locator_id: '',
    end_locator_id: '',
    start_offset: 0,
    end_offset: 0,
    quoted_text:
      'You can’t think well without writing well, and you can’t write well without reading well.',
    note_body: 'Clipped directly from paulgraham.com via the ReaderPod Browser Extension.',
    color: 'green',
    view_language: 'en',
    view_mode: 'original',
    prefix_context: '',
    suffix_context: '',
    track: 'original',
    presentation_style: 'highlight',
    source_context: 'web',
    web_selector: {
      type: 'TextQuoteSelector',
      exact:
        'You can’t think well without writing well, and you can’t write well without reading well.',
      page_url: 'https://paulgraham.com/read.html',
    },
    created_at: '2026-12-22T09:30:00Z',
    updated_at: '2026-12-22T09:30:00Z',
  },
  {
    id: 'ann-zh-noted',
    library_item_id: ITEM_ZH_ID,
    article_id: ART_ZH_ID,
    content_version: 1,
    kind: 'highlight',
    start_locator_id: 'blk_v1_0002_zh',
    end_locator_id: 'blk_v1_0002_zh',
    start_offset: 55,
    end_offset: 86,
    quoted_text: '中文排版 🚀 核心原则在于克制的留白、清晰的行距与准确的字体层级。',
    note_body: 'ReaderPod Web 与 iOS 共享完全一致的 UTF-16 偏移锚点。',
    color: 'yellow',
    view_language: 'zh-Hans',
    view_mode: 'original',
    prefix_context: '的完整闭环。',
    suffix_context: '',
    track: 'original',
    presentation_style: 'highlight',
    source_context: 'reader',
    web_selector: {
      type: 'TextQuoteSelector',
      exact: '中文排版 🚀 核心原则在于克制的留白、清晰的行距与准确的字体层级。',
    },
    created_at: '2026-12-21T17:10:00Z',
    updated_at: '2026-12-21T17:10:00Z',
  },
];

function startMockApiServer() {
  return new Promise((resolve) => {
    const server = http.createServer(async (req, res) => {
      const url = new URL(req.url || '/', 'http://127.0.0.1');
      const pathname = url.pathname;
      const method = req.method || 'GET';

      const readBody = async () => {
        const chunks = [];
        for await (const chunk of req) chunks.push(chunk);
        const raw = Buffer.concat(chunks).toString('utf8');
        return raw ? JSON.parse(raw) : {};
      };

      const sendJson = (status, data) => {
        res.writeHead(status, { 'Content-Type': 'application/json; charset=utf-8' });
        res.end(JSON.stringify(data));
      };

      if (pathname === '/v1/library/tags' && method === 'GET') {
        const counts = new Map();
        for (const it of initialItems) {
          for (const t of it.tags) counts.set(t, (counts.get(t) || 0) + 1);
        }
        return sendJson(200, {
          tags: Array.from(counts.entries())
            .map(([name, count]) => ({ name, count }))
            .sort((a, b) => b.count - a.count || a.name.localeCompare(b.name)),
        });
      }

      if (pathname === '/v1/library/items' && method === 'GET') {
        let filtered = [...initialItems];
        const state = url.searchParams.get('state');
        const fav = url.searchParams.get('favorite');
        const tag = url.searchParams.get('tag');
        const q = url.searchParams.get('q');
        if (state) filtered = filtered.filter((i) => i.state === state);
        if (fav === 'true') filtered = filtered.filter((i) => i.is_favorite);
        if (tag) filtered = filtered.filter((i) => i.tags.includes(tag));
        if (q) {
          const ql = q.toLowerCase();
          filtered = filtered.filter(
            (i) =>
              i.article.title.toLowerCase().includes(ql) ||
              i.article.source_domain.toLowerCase().includes(ql) ||
              i.article.authors.some((a) => a.toLowerCase().includes(ql)),
          );
        }
        return sendJson(200, { items: filtered, next_cursor: null });
      }

      if (pathname === '/v1/library/imports' && method === 'POST') {
        const body = await readBody();
        const newId = '77777777-7777-4777-8777-777777777777';
        const parsed = new URL(body.url);
        const created = {
          id: newId,
          article_id: '7777aaaa-7777-4777-8777-777777777777',
          state: 'queue',
          queue_order: 500,
          is_pinned: false,
          is_favorite: false,
          tags: body.tags || [],
          note: body.note || '',
          progress_locator_id: null,
          progress_ratio: 0,
          is_completed: false,
          read_revision: 1,
          saved_via: body.saved_via || 'manual',
          import_status: 'ready',
          saved_at: new Date().toISOString(),
          article: {
            id: '7777aaaa-7777-4777-8777-777777777777',
            source_type: 'web',
            canonical_url: body.url,
            source_domain: parsed.hostname,
            title: `Saved Article (${parsed.hostname})`,
            authors: [],
            published_at: new Date().toISOString(),
            detected_language: 'en',
            access_state: 'public_full',
            fallback_reason: null,
            word_count: 1100,
            duration_seconds: null,
            content_version: 1,
          },
        };
        initialItems.unshift(created);
        return sendJson(201, { deduplicated: false, import_job_id: null, library_item: created });
      }

      const itemContentMatch = pathname.match(/^\/v1\/library\/items\/([^/]+)\/content$/);
      if (itemContentMatch && method === 'GET') {
        const id = decodeURIComponent(itemContentMatch[1]);
        const content = contentByItemId[id];
        if (!content) return sendJson(404, { code: 'not_found', message: 'Content not found' });
        return sendJson(200, content);
      }

      const itemMatch = pathname.match(/^\/v1\/library\/items\/([^/]+)$/);
      if (itemMatch) {
        const id = decodeURIComponent(itemMatch[1]);
        const idx = initialItems.findIndex((i) => i.id === id);
        if (idx === -1) return sendJson(404, { code: 'not_found', message: 'Item not found' });
        if (method === 'GET') return sendJson(200, initialItems[idx]);
        if (method === 'PATCH') {
          const patch = await readBody();
          initialItems[idx] = { ...initialItems[idx], ...patch };
          return sendJson(200, initialItems[idx]);
        }
        if (method === 'DELETE') {
          initialItems.splice(idx, 1);
          res.writeHead(204);
          return res.end();
        }
      }

      const annListMatch = pathname.match(
        /^\/v1\/reader-audio\/library\/items\/([^/]+)\/annotations$/,
      );
      if (annListMatch) {
        const itemId = decodeURIComponent(annListMatch[1]);
        if (method === 'GET') {
          return sendJson(200, {
            items: annotationsStore.filter((a) => a.library_item_id === itemId),
          });
        }
        if (method === 'POST') {
          const body = await readBody();
          const item = initialItems.find((i) => i.id === itemId);
          const now = new Date().toISOString();
          const created = {
            ...body,
            library_item_id: itemId,
            article_id: item ? item.article_id : ART_EN_ID,
            note_body: body.note_body || '',
            created_at: now,
            updated_at: now,
          };
          annotationsStore.push(created);
          return sendJson(201, created);
        }
      }

      const annItemMatch = pathname.match(
        /^\/v1\/reader-audio\/library\/items\/([^/]+)\/annotations\/([^/]+)$/,
      );
      if (annItemMatch) {
        const annId = decodeURIComponent(annItemMatch[2]);
        const idx = annotationsStore.findIndex((a) => a.id === annId);
        if (idx === -1) return sendJson(404, { code: 'not_found', message: 'Not found' });
        if (method === 'PATCH') {
          const patch = await readBody();
          annotationsStore[idx] = {
            ...annotationsStore[idx],
            ...patch,
            updated_at: new Date().toISOString(),
          };
          return sendJson(200, annotationsStore[idx]);
        }
        if (method === 'DELETE') {
          annotationsStore.splice(idx, 1);
          res.writeHead(204);
          return res.end();
        }
      }

      if (pathname === '/v1/reader-audio/notebook/annotations' && method === 'GET') {
        const q = (url.searchParams.get('q') || '').trim().toLowerCase();
        const entries = annotationsStore
          .map((ann) => {
            const item = initialItems.find((i) => i.id === ann.library_item_id);
            return {
              annotation: ann,
              article_title: item ? item.article.title : 'Saved Article',
              source_domain: item ? item.article.source_domain : 'getreaderpod.app',
              article_domain: item ? item.article.source_domain : 'getreaderpod.app',
              article_url: item ? item.article.canonical_url : null,
              tags: item ? item.tags : [],
            };
          })
          .filter(
            (e) =>
              !q ||
              e.article_title.toLowerCase().includes(q) ||
              e.annotation.quoted_text.toLowerCase().includes(q) ||
              e.annotation.note_body.toLowerCase().includes(q),
          );
        return sendJson(200, { items: entries, next_cursor: null });
      }

      if (pathname === '/v1/feeds/subscriptions' && method === 'GET') {
        return sendJson(200, {
          subscriptions: [
            {
              id: 'sub-1',
              feed_url: 'https://daringfireball.net/feeds/main',
              title: 'Daring Fireball',
              status: 'active',
            },
            {
              id: 'sub-2',
              feed_url: 'https://sspai.com/feed',
              title: '少数派',
              status: 'active',
            },
          ],
        });
      }

      if (pathname === '/v1/discover/feed' && method === 'GET') {
        return sendJson(200, {
          personalization_state: 'personalized',
          generated_at: new Date().toISOString(),
          sections: [
            {
              section_key: 'top_picks',
              title: 'Editorial Picks',
              subtitle: 'Timeless essays on craft, reading, and software.',
              layout: 'carousel_standard',
              has_more: false,
              cards: [
                {
                  catalog_item_id: 'cat-1',
                  article_id: ART_3_ID,
                  canonical_url: 'https://craigmod.com/essays/fast_software/',
                  title: 'Fast Software, the Best Software',
                  summary:
                    'Why sub-50ms responsiveness transforms tools from obligations into extensions of thought.',
                  authors: [{ name: 'Craig Mod', slug: 'craig-mod' }],
                  source_name: 'Craig Mod',
                  source_domain: 'craigmod.com',
                  detected_language: 'en',
                  topics: ['software', 'craft'],
                  reading_time_minutes: 13,
                  content_kind: 'article',
                  reason: {
                    reason_type: 'editorial_pick',
                    label: 'Editorial Pick',
                    is_external_signal: false,
                  },
                  is_saved: true,
                },
              ],
            },
          ],
        });
      }

      if (pathname === '/v1/extended/extensions/oauth/authorize' && method === 'POST') {
        const body = await readBody();
        return sendJson(201, {
          code: 'rp_code_verified_pkce_sample_0123456789',
          expires_in: 120,
          scopes: body.scopes || ['import:write', 'highlights:read', 'highlights:write'],
        });
      }

      return sendJson(404, {
        code: 'not_found',
        message: `Unhandled mock route: ${method} ${pathname}`,
      });
    });

    server.listen(0, '127.0.0.1', () => {
      const addr = server.address();
      resolve({ server, port: addr.port });
    });
  });
}

function startViteServer(apiPort, vitePort) {
  return new Promise((resolve, reject) => {
    const child = spawn(
      'npx',
      ['vite', '--host', '127.0.0.1', '--port', String(vitePort), '--strictPort'],
      {
        cwd: WEB_DIR,
        env: {
          ...process.env,
          VITE_LOCAL_DEV_AUTH: 'true',
          VITE_API_PROXY_TARGET: `http://127.0.0.1:${apiPort}`,
        },
        stdio: ['ignore', 'pipe', 'pipe'],
      },
    );

    let output = '';
    const onData = (chunk) => {
      output += chunk.toString();
      if (output.includes(`http://127.0.0.1:${vitePort}`)) {
        resolve(child);
      }
    };
    child.stdout.on('data', onData);
    child.stderr.on('data', onData);
    child.on('exit', (code) => {
      reject(new Error(`Vite exited prematurely with code ${code}: ${output}`));
    });
    setTimeout(() => reject(new Error(`Timed out waiting for Vite: ${output}`)), 20_000);
  });
}

async function run() {
  const { server: apiServer, port: apiPort } = await startMockApiServer();
  const vitePort = 5179;
  const baseUrl = `http://127.0.0.1:${vitePort}`;
  const viteProc = await startViteServer(apiPort, vitePort);

  const consoleErrors = [];
  const pageErrors = [];
  const failedRequests = [];
  const savedScreenshots = [];

  let browser;
  try {
    browser = await chromium.launch({
      executablePath: CHROME_PATH,
      headless: true,
    });

    const context = await browser.newContext({
      viewport: { width: 1440, height: 900 },
      deviceScaleFactor: 2,
    });
    const page = await context.newPage();

    page.on('console', (msg) => {
      if (msg.type() === 'error') consoleErrors.push(msg.text());
    });
    page.on('pageerror', (err) => pageErrors.push(err.message));
    page.on('response', (res) => {
      if (res.status() >= 400 && res.url().startsWith(baseUrl)) {
        failedRequests.push(`${res.status()} ${res.url()}`);
      }
    });

    const snap = async (filename) => {
      const fullPath = path.join(OUTPUT_DIR, filename);
      await page.screenshot({ path: fullPath, fullPage: false });
      savedScreenshots.push(fullPath);
      console.log(`Captured: ${fullPath}`);
    };

    // --- DESKTOP 1440x900 ---

    // 1. Queue (Light) — Save from your browser tip + Unread|Read + grouped card
    await page.goto(`${baseUrl}/queue`, { waitUntil: 'networkidle' });
    await page.waitForSelector(`[data-testid="article-row-${ITEM_EN_ID}"]`);
    await page.waitForSelector('[data-testid="browser-save-tip"]');
    await page.click('[data-testid="theme-toggle-light"]');
    await page.waitForTimeout(250);
    await snap('queue-light.png');

    // 2. Queue (Dark)
    await page.click('[data-testid="theme-toggle-dark"]');
    await page.waitForTimeout(250);
    await snap('queue-dark.png');

    // 3. Search Library Directory (Dark)
    await page.click('[data-testid="nav-search"]');
    await page.waitForSelector('[data-testid="search-library-directory"]');
    await page.waitForTimeout(250);
    await snap('search-directory-dark.png');

    // 4. Search Library Directory (Light)
    await page.click('[data-testid="theme-toggle-light"]');
    await page.waitForTimeout(250);
    await snap('search-directory-light.png');

    // 5. Editorial Reader — Selection Pill (multi-color adaptive ReaderPod pill)
    await page.goto(`${baseUrl}/item/${ITEM_EN_ID}`, { waitUntil: 'networkidle' });
    await page.waitForSelector('[data-locator-id="blk_v1_0005_en"]');
    await page.evaluate(() => {
      const container = document.querySelector('[data-locator-id="blk_v1_0005_en"]');
      container?.scrollIntoView({ behavior: 'instant', block: 'center' });
    });
    await page.waitForTimeout(120);
    await page.evaluate(() => {
      const block = document.querySelector(
        '[data-locator-id="blk_v1_0005_en"] [data-block-text="true"]',
      );
      const textNode = block.firstChild;
      const text = textNode.textContent || '';
      const target =
        'Moving an essay into a quiet personal library restores the tempo of deliberate thought.';
      const start = text.indexOf(target);
      const end = start + target.length;
      const range = document.createRange();
      range.setStart(textNode, start);
      range.setEnd(textNode, end);
      const sel = window.getSelection();
      sel.removeAllRanges();
      sel.addRange(range);
      document.dispatchEvent(new MouseEvent('mouseup', { bubbles: true }));
    });
    await page.waitForSelector('[data-testid="selection-toolbar"]');
    await page.waitForTimeout(200);
    await snap('reader-selection-popover.png');

    // Click Green highlight dot in multi-color selection pill
    await page.click('[data-testid="selection-action-highlight-green"]');
    await page.waitForTimeout(2600);

    // 6. Editorial Reader + 4-color + dotted-note + explicit underline + docked Notebook card (Light)
    await page.evaluate(() => window.scrollTo(0, 0));
    await page.click('[data-testid="reader-top-notebook-toggle"]');
    await page.waitForSelector('[data-testid="notebook-drawer"]');
    await page.waitForTimeout(250);
    await snap('reader-highlights-notebook-light.png');

    const states = await page.evaluate(() => ({
      plain: document
        .querySelector('[data-highlight-id="ann-en-plain"]')
        ?.getAttribute('data-highlight-noted'),
      noted: document
        .querySelector('[data-highlight-id="ann-en-noted"]')
        ?.getAttribute('data-highlight-noted'),
      underlineStyle: document
        .querySelector('[data-highlight-id="ann-en-underline"]')
        ?.getAttribute('data-highlight-style'),
      totalMarks: document.querySelectorAll('mark[data-highlight-id]').length,
    }));
    console.log('Verified ADR-0047 highlight states:', states);
    if (
      states.plain !== 'false' ||
      states.noted !== 'true' ||
      states.underlineStyle !== 'underline' ||
      states.totalMarks < 4
    ) {
      throw new Error(`Highlight state assertion failed: ${JSON.stringify(states)}`);
    }

    // 7. Editorial Reader + docked Notebook card (Dark)
    await page.evaluate(() => {
      localStorage.setItem('readerpod.theme', 'dark');
      document.documentElement.classList.add('dark');
    });
    await page.waitForTimeout(250);
    await snap('reader-highlights-notebook-dark.png');

    // Back to Light
    await page.evaluate(() => {
      localStorage.setItem('readerpod.theme', 'light');
      document.documentElement.classList.remove('dark');
    });

    // 8. Chinese (zh-Hans) Editorial Reader + CJK UTF-16 Highlight + Docked Notebook
    await page.goto(`${baseUrl}/item/${ITEM_ZH_ID}?notebook=1`, { waitUntil: 'networkidle' });
    await page.waitForSelector('[data-highlight-id="ann-zh-noted"]');
    await page.waitForTimeout(250);
    await snap('reader-cjk-zh-hans.png');

    // 9. Global Highlights Index (includes Article Note-only item ITEM_5_ID + Article Note first!)
    await page.goto(`${baseUrl}/highlights`, { waitUntil: 'networkidle' });
    await page.waitForSelector(`[data-testid="highlights-article-note-${ITEM_5_ID}"]`);
    await page.waitForSelector('[data-testid="highlight-open-web-badge-ann-en-openweb"]');
    await page.waitForTimeout(250);
    await snap('highlights-index-light.png');

    // 10. Browser-neutral Pure OAuth 2.0 Consent Page
    const oauthQuery = new URLSearchParams({
      client_id: 'readerpod-chromium',
      response_type: 'code',
      code_challenge: 'E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM',
      code_challenge_method: 'S256',
      state: 'rp_state_verify_0123456789abcdef',
      scope: 'import:write highlights:read highlights:write',
      redirect_uri: `${baseUrl}/oauth/callback`,
      extension_id: 'abcdefghijklmnopabcdefghijklmnop',
    });
    await page.goto(`${baseUrl}/oauth/authorize?${oauthQuery.toString()}`, {
      waitUntil: 'networkidle',
    });
    await page.waitForSelector('[data-testid="oauth-consent-card"]');
    const consentText = await page.locator('[data-testid="oauth-consent-card"]').innerText();
    if (/for Chrome/i.test(consentText)) {
      throw new Error(`Expected browser-neutral OAuth copy, found Chrome-specific copy: ${consentText}`);
    }
    const manualInputs = await page.locator('input, textarea').count();
    if (manualInputs !== 0) {
      throw new Error(`Expected ZERO manual token inputs on /oauth/authorize, found ${manualInputs}`);
    }
    await page.waitForTimeout(250);
    await snap('oauth-authorize-light.png');

    // Verify full OAuth Authorize -> Callback handoff
    await page.addInitScript(() => {
      window.__oauthDelivered = null;
      window.chrome = {
        runtime: {
          sendMessage(extId, msg, cb) {
            window.__oauthDelivered = { extId, msg };
            cb({ ok: true });
          },
        },
      };
    });
    await page.click('[data-testid="oauth-authorize-button"]');
    await page.waitForSelector('[data-testid="oauth-callback-connected"]');
    const delivered = await page.evaluate(() => window.__oauthDelivered);
    if (
      !delivered ||
      delivered.extId !== 'abcdefghijklmnopabcdefghijklmnop' ||
      delivered.msg?.type !== 'READERPOD_OAUTH_CALLBACK' ||
      !delivered.msg?.code
    ) {
      throw new Error(`OAuth callback handoff failed: ${JSON.stringify(delivered)}`);
    }

    // --- NARROW 430x900 (Responsive Browser-Native Layout) ---
    await page.setViewportSize({ width: 430, height: 900 });

    // 11. Narrow Queue (Light)
    await page.goto(`${baseUrl}/queue`, { waitUntil: 'networkidle' });
    await page.waitForSelector(`[data-testid="article-row-${ITEM_EN_ID}"]`);
    await page.waitForTimeout(250);
    await snap('narrow-queue-light.png');

    // 12. Narrow Search Directory (Light)
    await page.goto(`${baseUrl}/search`, { waitUntil: 'networkidle' });
    await page.waitForSelector('[data-testid="search-library-directory"]');
    await page.waitForTimeout(250);
    await snap('narrow-search-light.png');

    // 13. Narrow Reader (Light)
    await page.goto(`${baseUrl}/item/${ITEM_EN_ID}`, { waitUntil: 'networkidle' });
    await page.waitForSelector('[data-testid="editorial-article"]');
    await page.waitForTimeout(250);
    await snap('narrow-reader-light.png');

    if (consoleErrors.length > 0 || pageErrors.length > 0 || failedRequests.length > 0) {
      throw new Error(
        `Runtime errors detected:\nconsoleErrors=${JSON.stringify(consoleErrors)}\npageErrors=${JSON.stringify(pageErrors)}\nfailedRequests=${JSON.stringify(failedRequests)}`,
      );
    }

    console.log(
      `ALL PLAYWRIGHT CHECKS PASSED (${savedScreenshots.length} screenshots captured, 0 errors).`,
    );
  } finally {
    if (browser) await browser.close();
    viteProc.kill('SIGTERM');
    apiServer.close();
  }
}

run().catch((err) => {
  console.error(err);
  process.exit(1);
});
