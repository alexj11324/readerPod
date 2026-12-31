// A genuine second build from independently copied sources proves that a public
// page from a previous shell release cannot join the new production artifact.
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import {sha} from './prepare-marketing.mjs';

const original=path.resolve(import.meta.dirname,'..');
const work=fs.mkdtempSync(path.join(os.tmpdir(),'readerpod-marketing-drift-'));
const run=(args)=>spawnSync('npm',args,{cwd:work,encoding:'utf8',maxBuffer:8*1024*1024});
const previous=JSON.parse(fs.readFileSync(path.join(original,'marketing/manifest.json'),'utf8'));
try{
 for(const name of ['workers','scripts','package.json','package-lock.json'])fs.cpSync(path.join(original,name),path.join(work,name),{recursive:true});
 fs.mkdirSync(path.join(work,'marketing'));
 for(const name of ['src','scripts','public','package.json','bun.lock','bunfig.toml','vite.config.ts','tsconfig.json','eslint.config.js'])fs.cpSync(path.join(original,'marketing',name),path.join(work,'marketing',name),{recursive:true});
 // The caller has already performed the official frozen installs. Reuse their
 // installed toolchain; only our independent source/output directories change.
 for(const sub of ['', 'marketing'])fs.symlinkSync(path.join(original,sub,'node_modules'),path.join(work,sub,'node_modules'),'dir');
 const layout=path.join(work,'marketing/src/layouts/Layout.tsx');
 const oldLayout=fs.readFileSync(layout,'utf8');
 const revised=oldLayout.replace('<html lang={lang}', '<html data-marketing-revision="mixed-build-proof" lang={lang}');
 assert.notEqual(revised,oldLayout);
 fs.writeFileSync(layout,revised);
 const build=run(['run','build:marketing']);assert.equal(build.status,0,build.stderr+build.stdout.slice(-3000));
 const current=JSON.parse(fs.readFileSync(path.join(work,'marketing/manifest.json'),'utf8'));
 assert.notEqual(previous.buildId,current.buildId);
 const changedHome=fs.readFileSync(path.join(work,'marketing/dist',current.pages['/']),'utf8');
 assert.ok(changedHome.includes('data-marketing-revision="mixed-build-proof"'));
 const route='/reading-lists';
 const oldPage=path.join(original,'marketing/dist',previous.pages[route]);
 const preserved=fs.readFileSync(oldPage);
 assert.equal(sha(preserved),previous.files[previous.pages[route]].sha256);
 fs.writeFileSync(path.join(work,'marketing/dist',current.pages[route]),preserved);
 const mixed=run(['run','check:marketing']);
 assert.notEqual(mixed.status,0);
 assert.match(mixed.stderr,/Mixed or nonstandard marketing shell \/reading-lists/);
 assert.equal(sha(fs.readFileSync(oldPage)),sha(preserved));
 console.log('PASS: actual revised home build rejects unchanged previous SEO page at /reading-lists; original artifact untouched.');
}finally{fs.rmSync(work,{recursive:true,force:true});}
