// Pinned Wrangler's real local Workerd static asset binding. No production
// environment, services, secrets, or externally reachable listener.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import {createHash} from 'node:crypto';
import {createRequire} from 'node:module';
const tools=createRequire(fs.realpathSync(process.argv[2]));
const {Miniflare,convertV4MiniflareOptions}=tools('miniflare');
const {build}=tools('esbuild');
const root=path.resolve(import.meta.dirname,'..');
const config=JSON.parse(fs.readFileSync(path.join(root,'wrangler.jsonc'),'utf8'));
const manifest=JSON.parse(fs.readFileSync(path.join(root,'marketing/manifest.json'),'utf8'));
const src=`
import {handlePloySiteProxy} from './workers/ploy-proxy.ts';
import {ALL_SEO_PAGES} from './workers/seo-pages.ts';
export default {fetch(request,env){
 const u=new URL(request.url);
 const canonical=new Request('https://getreaderpod.app'+u.pathname+u.search,{method:request.method});
 return handlePloySiteProxy(canonical,undefined,()=>{throw Error('offline_fixture');},ALL_SEO_PAGES,u.searchParams.get('fixture-checkout')==='on',env.MARKETING_ASSETS);
}};
`;
const {outputFiles}=await build({stdin:{contents:src,resolveDir:root},bundle:true,write:false,format:'esm',target:'es2022',conditions:['workerd','worker','browser']});
const mf=new Miniflare(convertV4MiniflareOptions({cf:false,host:'127.0.0.1',port:0,modules:true,script:outputFiles[0].text,compatibilityDate:config.compatibility_date,compatibilityFlags:config.compatibility_flags,
 assets:{directory:path.join(root,config.assets.directory),binding:config.assets.binding,run_worker_first:config.assets.run_worker_first,routerConfig:{has_user_worker:true},assetConfig:{html_handling:config.assets.html_handling,not_found_handling:config.assets.not_found_handling}},
 outboundService(){throw Error('offline_fixture');}
}));
const request=(route,method='GET')=>mf.dispatchFetch('http://127.0.0.1'+route,{method,redirect:'manual'});
const hash=b=>createHash('sha256').update(b).digest('hex');
try{
 let pages=0;
 for(const [route,key] of Object.entries(manifest.pages)){
  if(route.startsWith('/_marketing_internal/'))continue;
  const r=await request(route);assert.equal(r.status,200,route+' '+(r.status===200?'':(await r.clone().text()).slice(0,600)));assert.equal(hash(Buffer.from(await r.arrayBuffer())),manifest.files[key].sha256,route);
  const h=await request(route,'HEAD');assert.equal(h.status,200,route);assert.equal(await h.text(),'',route);pages++;
 }
 for(const [route,variant] of [['/privacy','privacy-off'],['/terms','terms-off'],['/terms?fixture-checkout=on','terms-on'],['/support','support-off'],['/support?fixture-checkout=on','support-on']]){
  const key=manifest.pages['/_marketing_internal/'+variant];const r=await request(route);assert.equal(r.status,200,route);assert.equal(hash(Buffer.from(await r.arrayBuffer())),manifest.files[key].sha256,route);pages++;
 }
 for(const route of ['/_marketing_internal/terms-on/index.html','/index.html','/unknown-marketing-route']){
  const r=await request(route);assert.equal(r.status,404,route);assert.equal(hash(Buffer.from(await r.arrayBuffer())),manifest.files[manifest.notFound].sha256,route);
 }
 const assets=manifest.assets.filter(a=>a.startsWith('/_marketing_assets/')&&/\.(?:js|css)$/.test(a));
 for(const key of assets){const r=await request(key);assert.equal(r.status,200,key);assert.match(r.headers.get('content-type')??'',key.endsWith('.css')?/text\/css/:/javascript/);assert.equal(hash(Buffer.from(await r.arrayBuffer())),manifest.files[key].sha256,key);}
 console.log(JSON.stringify({pages,assets:assets.length,head:'pass',unknownAndInternal404:3,buildId:manifest.buildId,config:config.assets}));
}finally{await mf.dispose();}
