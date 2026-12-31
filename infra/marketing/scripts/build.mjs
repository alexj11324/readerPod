import {build} from 'vite';
import fs from 'node:fs';
import path from 'node:path';
import {pathToFileURL} from 'node:url';

const root=path.resolve(import.meta.dirname,'..');
const output=path.join(root,'dist');
const server=path.join(root,'.generated','server');
await build({root,build:{outDir:output,emptyOutDir:true,manifest:true,rollupOptions:{input:path.join(root,'src/entry-client.tsx')}}});
const manifest=JSON.parse(fs.readFileSync(path.join(output,'.vite/manifest.json'),'utf8'));
const client=manifest['src/entry-client.tsx'];
const styles=Object.values(manifest).filter(entry=>entry.file.endsWith('.css'));
if(!client||styles.length!==1)throw Error('Missing shared marketing CSS/client');
const css='/'+styles[0].file,js='/'+client.file;
fs.rmSync(path.join(output,'.vite'),{recursive:true,force:true});
await build({root,publicDir:false,ssr:{noExternal:true},build:{ssr:path.join(root,'src/entry-server.tsx'),outDir:server,emptyOutDir:true,target:'node22',rollupOptions:{output:{entryFileNames:'render.mjs'}}}});
const {renderPages}=await import(pathToFileURL(path.join(server,'render.mjs')).href);
for(const {route,html} of renderPages(css,js)){
 const file=path.join(output,route==='/'?'index.html':route==='/404.html'?'404.html':route+'/index.html');
 fs.mkdirSync(path.dirname(file),{recursive:true});
 fs.writeFileSync(file,html);
}
