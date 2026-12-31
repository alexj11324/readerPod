// Test adapter reads the exact public build, never another HTML renderer.
import fs from 'node:fs';
import path from 'node:path';
import { marketingPageKey } from '../marketing-assets.ts';
import { findSeoPage,ALL_SEO_PAGES } from '../seo-pages.ts';
import { handlePloySiteProxy as productionSite } from '../ploy-proxy.ts';
import manifest from '../../marketing/manifest.json' with {type:'json'};
const dist=path.resolve(import.meta.dirname,'../../marketing/dist');
const responseFor=(key)=>{if(!key||!Object.hasOwn(manifest.files,key))return null;return new Response(fs.readFileSync(path.join(dist,key)),{headers:{'content-type':key.endsWith('.html')?'text/html; charset=utf-8':key.endsWith('.css')?'text/css':'application/octet-stream','cache-control':'public, max-age=300'}});};
export const artifactBinding={async fetch(request){return responseFor(new URL(request.url).pathname)??new Response(null,{status:404});}};
export function handlePloySiteProxy(request,origin,fetchImpl,pages=ALL_SEO_PAGES,flag=false,binding=artifactBinding){return productionSite(request,origin,fetchImpl,pages,flag,binding);}
export function readSeoPage(pathname,pages=ALL_SEO_PAGES){if(!findSeoPage(pathname,pages))return null;return responseFor(marketingPageKey(pathname.replace(/\/+$/,''),false));}
export function readPublicPage(pathname,flag=false){let p=pathname.replace(/\/+$/,'')||'/';if(!['/','/privacy','/terms','/support'].includes(p))return null;return responseFor(marketingPageKey(p,flag));}
export function readHome(){return fs.readFileSync(path.join(dist,manifest.pages['/']),'utf8');}
