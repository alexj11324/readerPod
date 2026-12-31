import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { parseHTML } from 'linkedom';
import { ALL_SEO_PAGES } from '../workers/seo-pages.ts';
import { getLegalPage } from '../workers/legal-pages.ts';
import { APP_STORE_URL, WEB_APP_URL, SEO_SITE_ORIGIN, SHARE_IMAGE_URL, ORGANIZATION_SAME_AS, buildOrganizationSchema, buildWebSiteSchema, buildSoftwareApplicationSchema, buildSeoPageJsonLd, formatDocumentTitle, toCanonicalSeoUrl } from '../workers/seo-page-layout.ts';
import { HOMEPAGE_ALTERNATES } from '../workers/seo-meta.ts';
const root=path.resolve(import.meta.dirname,'..');
const marketing=path.join(root,'marketing');
export const sha=b=>crypto.createHash('sha256').update(b).digest('hex');
export function walk(dir){return fs.readdirSync(dir,{withFileTypes:true}).flatMap(d=>d.isDirectory()?walk(path.join(dir,d.name)):[path.join(dir,d.name)]);}
// One build identity for every page and byte of content/styles. No platform files or runtime secrets.
export function marketingBuildId(){
 const files=[path.join(root,'package.json'),path.join(root,'package-lock.json'),path.join(root,'workers/__tests__/ts-loader.mjs'),...walk(path.join(marketing,'src')),...walk(path.join(marketing,'public')),...walk(path.join(marketing,'scripts')),...['vite.config.ts','package.json','bun.lock','bunfig.toml','eslint.config.js','tsconfig.json'].map(x=>path.join(marketing,x)),...['seo-pages.ts','seo-pages-en.ts','seo-pages-zh.ts','seo-home-zh-content.ts','seo-reading-lists.ts','seo-types.ts','seo-page-layout.ts','seo-meta.ts','legal-pages.ts'].map(x=>path.join(root,'workers',x)),...['prepare-marketing.mjs','verify-marketing.mjs'].map(x=>path.join(root,'scripts',x))];
 return sha(files.sort().map(f=>`${path.relative(root,f)}\0${sha(fs.readFileSync(f))}`).join('\n'));
}
const tags=new Set('p h2 h3 h4 ul ol li strong em a code table thead tbody tr th td blockquote time br'.split(' '));
export function assertEditorialBody(body){
 if(typeof body!=='string'||/<\/?(?:html|head|body|main|header|footer|nav|script|style|iframe|object|form|link|meta)\b/i.test(body)||/<!/i.test(body)) throw new Error('Editorial records may not define a document, shell, style or active content');
 const {document}=parseHTML(`<html><body><div id="editorial">${body}</div></body></html>`);const region=document.querySelector('#editorial');
 if(!region||document.body.children.length!==1)throw new Error('Editorial fragment escaped its container');
 for(const el of region.querySelectorAll('*')){
  const tag=el.localName;if(!tags.has(tag))throw new Error(`Forbidden editorial element ${tag}`);
  for(const a of el.attributes){const valid=(tag==='a'&&a.name==='href'&&(/^(https:\/\/|mailto:|#|\/(?!\/))/i.test(a.value)))||(tag==='a'&&a.name==='rel'&&/^(noopener noreferrer|noreferrer noopener)$/.test(a.value))||(tag==='time'&&a.name==='datetime'&&/^\d{4}-\d{2}-\d{2}$/.test(a.value))||(tag==='p'&&a.name==='class'&&a.value==='muted');if(!valid)throw new Error(`Forbidden editorial attribute ${tag}.${a.name}`)}
 }
}
export function marketingData(){
 const buildId=marketingBuildId(); const seen=new Set();
 for(const name of ["seo-page-layout.ts","seo-meta.ts","seo-pages.ts","legal-pages.ts"]){const owner=fs.readFileSync(path.join(root,"workers",name),"utf8");if(/<!doctype html>|<html[\s>]|<style[\s>]|<header[\s>]|<footer[\s>]/i.test(owner))throw Error(`Alternate marketing shell forbidden: ${name}`);}
 const pages=ALL_SEO_PAGES.map(page=>{
  if(!/^\/[a-z0-9-]+(?:\/[a-z0-9-]+)*$/.test(page.path)||seen.has(page.path))throw new Error('Invalid/duplicate public editorial route');seen.add(page.path);assertEditorialBody(page.bodyHtml);
  const related=(page.relatedPaths??[]).map(p=>{const x=ALL_SEO_PAGES.find(y=>y.path===p);if(!x)throw new Error(`Unknown related page ${p}`);return {path:x.path,title:x.h1,description:x.metaDescription}});
  return {...page,route:page.path,kind:page.path==='/zh'?'home':'editorial',canonical:toCanonicalSeoUrl(page.path),absoluteTitle:formatDocumentTitle(page.title),description:page.metaDescription,graph:buildSeoPageJsonLd(page),related};
 });
 const legal=[];
 for(const [actual,flags] of [['/privacy',[false]],['/terms',[false,true]],['/support',[false,true]]])for(const listed of flags){
  const p=getLegalPage(actual,listed);if(!p)throw new Error('Missing legal content');assertEditorialBody(p.bodyHtml);
  const canonical=SEO_SITE_ORIGIN+p.path, title=p.title+' — ReaderPod';
  legal.push({...p,route:`/_marketing_internal/${p.path.slice(1)}-${listed?'on':'off'}`,kind:'legal',lang:'en',canonical,absoluteTitle:title,graph:{'@context':'https://schema.org','@type':p.path==='/support'?'ContactPage':'WebPage',url:canonical,name:title,description:p.description,inLanguage:'en',publisher:{'@type':'Organization',name:'ReaderPod',url:SEO_SITE_ORIGIN+'/',sameAs:ORGANIZATION_SAME_AS},isPartOf:{'@type':'WebSite',name:'ReaderPod',url:SEO_SITE_ORIGIN+'/'}}});
 }
 return {buildId,home:{route:'/',lang:'en',canonical:SEO_SITE_ORIGIN+'/',alternates:HOMEPAGE_ALTERNATES,graph:{'@context':'https://schema.org','@graph':[buildOrganizationSchema(),buildWebSiteSchema(),buildSoftwareApplicationSchema()]},footerLinks:pages.map(p=>({href:p.path,label:p.title}))},appStore:APP_STORE_URL,webApp:WEB_APP_URL,shareImage:SHARE_IMAGE_URL,pages:[...pages,...legal]};
}
if(process.argv[1]===new URL(import.meta.url).pathname){fs.mkdirSync(path.join(marketing,'.generated'),{recursive:true});fs.writeFileSync(path.join(marketing,'.generated/content.json'),JSON.stringify(marketingData()));}
