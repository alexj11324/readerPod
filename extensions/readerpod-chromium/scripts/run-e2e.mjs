import { spawnSync } from 'node:child_process';
import path from 'node:path';

const rootDir = path.resolve(import.meta.dirname, '..');
const mockPort = process.env.E2E_MOCK_PORT || '18923';
const e2eOutDir = '.output-e2e';

const buildEnv = {
  ...process.env,
  WXT_TEST_MODE: '1',
  WXT_OUT_DIR: e2eOutDir,
  VITE_API_BASE_URL: `http://127.0.0.1:${mockPort}/v1`,
  VITE_WEB_APP_ORIGIN: `http://127.0.0.1:${mockPort}`,
};

console.log(`[e2e] Building test-mode MV3 extension into ${e2eOutDir}/chrome-mv3 (mock port ${mockPort})...`);
const buildRes = spawnSync('npx', ['--no-install', 'wxt', 'build', '-b', 'chrome', '--mv3'], {
  cwd: rootDir,
  env: buildEnv,
  stdio: 'inherit',
});

if (buildRes.status !== 0) {
  process.exit(buildRes.status ?? 1);
}

console.log('[e2e] Running Playwright real Chromium MV3 E2E suite...');
const testRes = spawnSync('npx', ['--no-install', 'playwright', 'test'], {
  cwd: rootDir,
  env: {
    ...process.env,
    E2E_MOCK_PORT: mockPort,
    EXTENSION_DIST_DIR: path.resolve(rootDir, e2eOutDir, 'chrome-mv3'),
  },
  stdio: 'inherit',
});

process.exit(testRes.status ?? 1);
