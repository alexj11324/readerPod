import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {spawnSync} from 'node:child_process';

test('Worker secret guard excludes installed vendor examples but detects first-party source and deployed asset', () => {
  const root=fs.mkdtempSync(path.join(os.tmpdir(),'worker-guard-'));
  const script=path.resolve(import.meta.dirname,'../../../scripts/worker-hardcoded-secret-guard.sh');
  const run=()=>spawnSync('bash',[script,root],{encoding:'utf8'});
  const marker=['sk','live','synthetic'].join('_');
  try {
    fs.mkdirSync(path.join(root,'marketing','node_modules'),{recursive:true});
    fs.writeFileSync(path.join(root,'marketing','node_modules','example.js'),marker);
    assert.equal(run().status,0);
    const source=path.join(root,'marketing','source.js');
    fs.writeFileSync(source,marker);
    const blocked=run();assert.equal(blocked.status,1);assert.ok(!blocked.stdout.includes(marker));
    fs.unlinkSync(source);
    fs.mkdirSync(path.join(root,'marketing','dist'),{recursive:true});
    fs.writeFileSync(path.join(root,'marketing','dist','script.js'),marker);
    assert.equal(run().status,1);
  }finally{fs.rmSync(root,{recursive:true,force:true});}
});
