import test from 'node:test';import assert from 'node:assert/strict';import fs from 'node:fs';import path from 'node:path';import os from 'node:os';import {parseHTML} from 'linkedom';
import {computeManifest} from '../../scripts/verify-marketing.mjs';import {marketingData,assertEditorialBody} from '../../scripts/prepare-marketing.mjs';
import manifest from '../../marketing/manifest.json' with {type:'json'};import {ALL_SEO_PAGES} from '../seo-pages.ts';import {handlePloySiteProxy} from './marketing-artifact.mjs';
const dist=path.resolve(import.meta.dirname,'../../marketing/dist');
const origin='https://getreaderpod.app';const noFetch=()=>{throw Error('marketing must not make an upstream request');};
test('single official marketing build verifies exact source manifest and rejects mixed or hand-authored shell',()=>{
 assert.deepEqual(computeManifest(),manifest);
 const copy=fs.mkdtempSync(path.join(os.tmpdir(),'marketing-drift-'));try{fs.cpSync(dist,copy,{recursive:true});const f=path.join(copy,manifest.pages['/reading-lists']);const original=fs.readFileSync(f,'utf8');fs.writeFileSync(f,original.replace(manifest.buildId,'old-build-mismatch'));assert.throws(()=>computeManifest(marketingData(),copy),/Mixed or nonstandard/);
 fs.writeFileSync(f,original.replace('</head>','<style>body{background:red}</style></head>'));assert.throws(()=>computeManifest(marketingData(),copy),/Unexpected inline global style/);
 fs.writeFileSync(f,original);const headers=path.join(copy,'_headers');const oldHeaders=fs.readFileSync(headers);fs.writeFileSync(headers,oldHeaders.toString().replace('/_marketing_assets/','/_astro/'));assert.throws(()=>computeManifest(marketingData(),copy),/Stale marketing deployment control/);fs.writeFileSync(headers,oldHeaders);fs.mkdirSync(path.join(copy,'unregistered'));fs.writeFileSync(path.join(copy,'unregistered/index.html'),original);assert.throws(()=>computeManifest(marketingData(),copy),/Unregistered marketing HTML/);
 }finally{fs.rmSync(copy,{recursive:true,force:true});}
 for(const b of ['<header>another shell</header>','<style>body{}</style>','<p class="other">x</p>','<p onclick="x()">x</p>','<script>x()</script>'])assert.throws(()=>assertEditorialBody(b));
 assert.doesNotThrow(()=>assertEditorialBody('<h2>Topic</h2><table><tbody><tr><td>Value</td></tr></tbody></table><p><a href="https://example.test/">Source</a></p>'));
});
test('every actual public marketing route serves the same shell and preserves exact metadata, no upstream fetch',async()=>{
 const all=['/',...ALL_SEO_PAGES.map(p=>p.path),'/privacy','/terms','/support'];
 for(const route of all){const res=await handlePloySiteProxy(new Request(origin+route),undefined,noFetch);assert.equal(res.status,200,route);const {document:d}=parseHTML(await res.text());assert.equal(d.querySelectorAll('header.site-nav').length,1,route);assert.equal(d.querySelectorAll('footer.site-footer').length,1,route);assert.equal(d.querySelectorAll('#readerpod-web-bar').length,0);const zh=d.documentElement.getAttribute('lang')==='zh-Hans';if(zh){const footer=d.querySelector('footer.site-footer');const logo=footer.querySelector('a.site-footer__logo');assert.equal(logo.getAttribute('href'),'/zh');assert.equal(logo.getAttribute('aria-label'),'ReaderPod 首页');for(const href of ['/reading-lists','/privacy','/terms','/support'])assert.match(footer.querySelector('a[href="'+href+'"]').textContent,/英文/);}const languageHref=d.documentElement.getAttribute('data-marketing-language-href');const counterpart=ALL_SEO_PAGES.find(p=>p.path===route)?.alternates?.find(a=>a.hreflang===(zh?'en':'zh-Hans'));assert.equal(languageHref,counterpart?new URL(counterpart.href,origin).pathname:(zh?'/':'/zh'));const inlineSwitch=d.querySelector('a.lang-switch');if(inlineSwitch){assert.equal(new URL(inlineSwitch.getAttribute('href'),origin).pathname,languageHref);assert.equal(inlineSwitch.textContent,zh?(counterpart?'English':'English homepage'):(counterpart?'中文':'中文首页'));}for(const nav of d.querySelectorAll('header.site-nav nav')){for(const href of [...(zh?['/zh/save-articles-iphone','/zh/pocket-alternative']:['/guides','/alternatives/pocket']),languageHref])assert.ok(nav.querySelector('a[href="'+href+'"]'),route+' '+href);assert.ok(nav.querySelector('a[href^="https://app.getreaderpod.app"]'),route);const languageLink=nav.querySelector('a[lang="'+(zh?'en':'zh-Hans')+'"]');assert.equal(languageLink.textContent,zh?(counterpart?'English':'English homepage'):(counterpart||route==='/'?'中文':'中文首页'));if(zh)for(const href of ['/zh','/zh/bilingual-reading','/zh/listen-to-articles','/zh/rss-newsletter-reader-iphone'])assert.ok(nav.querySelector('a[href="'+href+'"]'));}assert.equal(d.documentElement.getAttribute('data-marketing-build'),manifest.buildId);assert.equal(d.querySelector('link[rel="canonical"]').getAttribute('href'),origin+route);assert.equal(d.querySelectorAll('script[type="application/ld+json"]').length,1,route);assert.equal(d.querySelectorAll('h1').length,1,route);if(route==='/')for(const selector of ['meta[name="description"]','meta[property="og:description"]','meta[name="twitter:description"]'])assert.match(d.querySelector(selector).getAttribute('content'),/eligible trials and paid plans/);const head=await handlePloySiteProxy(new Request(origin+route,{method:'HEAD'}),undefined,noFetch);assert.equal(head.status,200);assert.equal(await head.text(),'');
 assert.equal((route==='/')===Array.from(d.querySelectorAll('script')).some(s=>s.textContent.includes('__ployAnalyticsInstalled')),true,route);
 }
 for(const [route,listed] of [['/terms',false],['/terms',true],['/support',false],['/support',true]]){const res=await handlePloySiteProxy(new Request(origin+route),undefined,noFetch,undefined,listed);const {document:d}=parseHTML(await res.text());assert.equal(!!d.querySelector('a[href="/membership"]'),listed);assert.equal(d.querySelector('link[rel="canonical"]').getAttribute('href'),origin+route);}
});

test('Chinese homepage is a real localized home island, not an unrelated editorial shell', async()=>{
 const read=async route=>{const response=await handlePloySiteProxy(new Request(origin+route),undefined,noFetch);assert.equal(response.status,200,route);return parseHTML(await response.text()).document;};
 const en=await read('/'),zh=await read('/zh');
 for(const [d,lang] of [[en,'en'],[zh,'zh-Hans']]){
  assert.equal(d.documentElement.getAttribute('lang'),lang);
  assert.equal(d.documentElement.getAttribute('data-marketing-home'),'true');
  assert.equal(d.querySelectorAll('[data-marketing-island="HomePage"]').length,1);
  assert.equal(d.querySelectorAll('main.home').length,1);
  assert.equal(d.querySelectorAll('main.guide').length,0);
  assert.equal(d.querySelectorAll('main img[src="/download-on-the-app-store.svg"]').length,1);
  for(const id of ['features','how-it-works','plans','faq'])assert.ok(d.querySelector('#'+id),lang+' '+id);
  assert.equal(d.querySelectorAll('#features h3').length,4);
  assert.equal(d.querySelectorAll('#how-it-works button[aria-pressed]').length,6);
  assert.equal(d.querySelectorAll('#plans h3').length,3);
  assert.equal(d.querySelectorAll('#faq details').length,7);
  assert.ok(d.querySelector('.closing a[href="mailto:support@getreaderpod.app"]'));
  const peers=[...d.querySelectorAll('link[rel="alternate"]')].map(x=>[x.getAttribute('hreflang')??x.getAttribute('hrefLang'),x.getAttribute('href')]);
  assert.deepEqual(peers,[['en',origin+'/'],['zh-Hans',origin+'/zh'],['x-default',origin+'/']]);
 }
 assert.match(en.querySelector('h1').textContent,/Your read-it-later library/);
 assert.match(en.querySelector('#faq').textContent,/Questions\? Answers\./);
 assert.match(en.querySelector('#plans').textContent,/\$9\.99/);
 const content=zh.querySelector('main').textContent;
 assert.match(zh.querySelector('h1').textContent,/iPhone 与 iPad 的\s*稍后阅读书库/);
 assert.equal(zh.querySelectorAll('h1 br').length,1);assert.equal(en.querySelectorAll('h1 br').length,0);
 assert.match(content,/登录 ReaderPod 账号/);
 assert.match(content,/在 Discover 内的阅读、收藏和反馈/);
 assert.match(content,/联网生成译文并下载正文和译文后，可离线阅读/);
 assert.match(content,/联网时可在当前文章中向 Folio/);
 assert.match(content,/按账号隔离，不进入公开 Discover 推荐/);
 assert.match(content,/符合条件的试用及付费方案可使用 AI 语音朗读/);
 assert.match(content,/无需绑定支付卡，到期自动结束，不会自动扣费/);
 assert.match(content,/不含 AI 语音、电子报转发、Gmail 同步或 Discover 精选/);
 const plans=[...zh.querySelectorAll('#plans section')].map(x=>x.textContent);
 assert.equal(plans.length,3);
 for(const [text,terms] of [[plans[0],['$0','50 个','15 篇','30 次','每天 5 次']], [plans[1],['$9.99','$83.99','500 个','150 篇','200 次','无限量 Standard','不限次 MCP']], [plans[2],['$19.99','$143.99','2,000 个','500 篇','600 次','5 小时 Frontier','自动切换为无限量 Standard']]])for(const term of terms)assert.ok(text.includes(term),term);
 assert.match(content,/每日及每月共享 AI 用量限制/);
 assert.match(content,/Standard AI 语音不消耗该共享额度/);
 assert.match(zh.querySelector('main img[src="/download-on-the-app-store.svg"]').getAttribute('alt'),/英文官方徽标/);
 assert.match(content,/英文界面与示例书库截图/);
 for(const im of zh.querySelectorAll('main img[src^="/screens/"]'))assert.match(im.getAttribute('alt'),/英文/);
 const guidePaths=['/zh/save-articles-iphone','/zh/bilingual-reading','/zh/listen-to-articles','/zh/rss-newsletter-reader-iphone','/zh/pocket-alternative'];
 assert.deepEqual([...zh.querySelectorAll('#guides a')].map(a=>a.getAttribute('href')),guidePaths);
 for(const href of ['/privacy','/terms','/support'])assert.match(zh.querySelector('main a[href="'+href+'"]').textContent,/英文/);
 assert.match(zh.querySelector('meta[property="og:image:alt"]').getAttribute('content'),/英文示例界面/);
 const graph=JSON.parse(zh.querySelector('script[type="application/ld+json"]').textContent)['@graph'];
 assert.ok(graph.some(n=>n['@type']==='WebPage'&&n.url===origin+'/zh'&&n.inLanguage==='zh-Hans'));
 assert.ok(graph.some(n=>n['@type']==='SoftwareApplication'));
 assert.ok(graph.every(n=>n['@type']!=='FAQPage'),'no hidden FAQ schema');
 assert.equal([...zh.querySelectorAll('script')].some(s=>s.textContent.includes('__ployAnalyticsInstalled')),false);
 const slash=await handlePloySiteProxy(new Request(origin+'/zh/'),undefined,noFetch);
 assert.equal(slash.status,308);assert.equal(slash.headers.get('location'),origin+'/zh');
 const query=await read('/zh?ref=example');
 assert.equal(query.querySelector('link[rel="canonical"]').getAttribute('href'),origin+'/zh');
});
