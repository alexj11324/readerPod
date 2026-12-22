import fs from 'node:fs';
import path from 'node:path';
import zlib from 'node:zlib';

const rootDir = path.resolve(import.meta.dirname, '..');
const lockfilePath = path.join(rootDir, 'package-lock.json');

const ALLOWED_PERMISSIONS = new Set([
  'activeTab',
  'scripting',
  'storage',
  'contextMenus',
  'alarms',
]);

const FORBIDDEN_PERMISSIONS = new Set([
  '<all_urls>',
  'cookies',
  'tabs',
  'webNavigation',
  'sidePanel',
  'webRequest',
  'webRequestBlocking',
  'debugger',
  'management',
  'history',
  'bookmarks',
]);

const MAX_GZIPPED_TOTAL_BYTES = 200 * 1024; // 200 KB

const TARGETS = [
  {
    id: 'production',
    dir: path.resolve(rootDir, '.output/chrome-mv3'),
    expectedName: 'ReaderPod',
    expectedHostPermissions: ['https://getreaderpod.app/v1/*'],
    expectedExternallyConnectable: ['https://app.getreaderpod.app/oauth/callback*'],
    forbiddenSubstringsInJs: [
      'readerpod-staging.orvilo-preview.workers.dev',
      'readerpod-web-staging.orvilo-preview.workers.dev',
      '*.workers.dev',
      'http://127.0.0.1',
      'http://localhost',
    ],
    requiredSubstringsInJs: [
      'https://getreaderpod.app/v1',
      'https://app.getreaderpod.app',
    ],
  },
  {
    id: 'staging',
    dir: path.resolve(rootDir, '.output/chrome-mv3-staging'),
    expectedName: 'ReaderPod Staging',
    expectedHostPermissions: ['https://readerpod-staging.orvilo-preview.workers.dev/v1/*'],
    expectedExternallyConnectable: [
      'https://readerpod-web-staging.orvilo-preview.workers.dev/oauth/callback*',
    ],
    forbiddenSubstringsInJs: [
      'https://getreaderpod.app/v1',
      'https://app.getreaderpod.app',
      '*.workers.dev',
      'http://127.0.0.1',
      'http://localhost',
    ],
    requiredSubstringsInJs: [
      'https://readerpod-staging.orvilo-preview.workers.dev/v1',
      'https://readerpod-web-staging.orvilo-preview.workers.dev',
    ],
  },
];

const errors = [];

function fail(targetId, code, message) {
  errors.push(`[${targetId}:${code}] ${message}`);
}

function walkFiles(dir) {
  const result = [];
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) {
      result.push(...walkFiles(full));
    } else if (entry.isFile()) {
      result.push(full);
    }
  }
  return result;
}

const evalPattern = /\beval\s*\(/;
const newFunctionPattern = /\bnew\s+Function\s*\(/;
const remoteScriptTagPattern = /<script[^>]+src\s*=\s*["']https?:\/\//i;
const importScriptsRemotePattern = /\bimportScripts\s*\(\s*["']https?:\/\//i;
const manualTokenUiPattern =
  /(?:paste\s+(?:your\s+)?(?:api\s+|extension\s+)?token|enter\s+(?:your\s+)?(?:api\s+|extension\s+)?token|manual\s+token|rp_ext_[a-z0-9*]*)/i;
const chromeOnlyCopyPattern =
  /(?:ReaderPod\s+for\s+Chrome|Chrome\s+PDF\s+Viewer|restricted\s+by\s+Chromium|Google\s+Chrome\s+only)/i;
const wildcardWorkersPattern = /\*\.workers\.dev/i;

const summaries = [];

for (const target of TARGETS) {
  const manifestPath = path.join(target.dir, 'manifest.json');
  if (!fs.existsSync(manifestPath)) {
    fail(
      target.id,
      'MANIFEST_MISSING',
      `Missing built manifest at ${manifestPath}. Run "npm run build && npm run build:staging" first.`,
    );
    continue;
  }

  const manifestRaw = fs.readFileSync(manifestPath, 'utf8');
  if (wildcardWorkersPattern.test(manifestRaw)) {
    fail(target.id, 'WILDCARD_WORKERS_DEV', 'Wildcard *.workers.dev is prohibited in manifest');
  }

  const manifest = JSON.parse(manifestRaw);

  // 1. Manifest version & name
  if (manifest.manifest_version !== 3) {
    fail(
      target.id,
      'MANIFEST_VERSION',
      `Expected manifest_version === 3, got ${manifest.manifest_version}`,
    );
  }
  if (manifest.name !== target.expectedName) {
    fail(
      target.id,
      'MANIFEST_NAME',
      `Expected manifest.name === "${target.expectedName}", got "${manifest.name}"`,
    );
  }

  // 2. Permissions allowlist + forbidden check
  const permissions = Array.isArray(manifest.permissions) ? manifest.permissions : [];
  for (const perm of permissions) {
    if (FORBIDDEN_PERMISSIONS.has(perm)) {
      fail(target.id, 'FORBIDDEN_PERMISSION', `Forbidden permission present in manifest: ${perm}`);
    }
    if (!ALLOWED_PERMISSIONS.has(perm)) {
      fail(target.id, 'UNEXPECTED_PERMISSION', `Non-allowlisted permission present: ${perm}`);
    }
  }
  for (const required of ALLOWED_PERMISSIONS) {
    if (!permissions.includes(required)) {
      fail(target.id, 'MISSING_PERMISSION', `Required permission missing: ${required}`);
    }
  }

  // 3. Strict isolated host_permissions
  const hostPermissions = Array.isArray(manifest.host_permissions) ? manifest.host_permissions : [];
  if (JSON.stringify(hostPermissions) !== JSON.stringify(target.expectedHostPermissions)) {
    fail(
      target.id,
      'HOST_PERMISSIONS',
      `Expected host_permissions === ${JSON.stringify(target.expectedHostPermissions)}, got ${JSON.stringify(hostPermissions)}`,
    );
  }
  for (const hp of hostPermissions) {
    if (hp === '<all_urls>' || hp.includes('*://*/*') || wildcardWorkersPattern.test(hp)) {
      fail(target.id, 'BROAD_HOST_PERMISSION', `Broad/wildcard host permission forbidden: ${hp}`);
    }
  }

  // 4. Optional host permissions
  const optionalHostPermissions = Array.isArray(manifest.optional_host_permissions)
    ? manifest.optional_host_permissions
    : [];
  const optSet = new Set(optionalHostPermissions);
  if (!optSet.has('https://*/*') || !optSet.has('http://*/*') || optSet.size !== 2) {
    fail(
      target.id,
      'OPTIONAL_HOST_PERMISSIONS',
      `optional_host_permissions must be ["https://*/*", "http://*/*"], got ${JSON.stringify(optionalHostPermissions)}`,
    );
  }

  // 5. Strict isolated externally_connectable
  const extMatches = manifest.externally_connectable?.matches ?? [];
  if (JSON.stringify(extMatches) !== JSON.stringify(target.expectedExternallyConnectable)) {
    fail(
      target.id,
      'EXTERNALLY_CONNECTABLE',
      `Expected externally_connectable.matches === ${JSON.stringify(target.expectedExternallyConnectable)}, got ${JSON.stringify(extMatches)}`,
    );
  }
  if (manifest.externally_connectable?.ids) {
    fail(target.id, 'EXTERNALLY_CONNECTABLE_IDS', 'externally_connectable.ids must not be set');
  }

  // 6. No static content_scripts or side_panel
  if (Array.isArray(manifest.content_scripts) && manifest.content_scripts.length > 0) {
    fail(
      target.id,
      'STATIC_CONTENT_SCRIPTS',
      `Static content_scripts must be empty (use dynamic scripting), found ${manifest.content_scripts.length}`,
    );
  }
  if (manifest.side_panel) {
    fail(target.id, 'FORBIDDEN_SIDE_PANEL', 'side_panel manifest entry is forbidden');
  }

  // 7. CSP compliance
  const cspPages = manifest.content_security_policy?.extension_pages ?? '';
  if (/unsafe-eval|unsafe-inline|https?:\/\//i.test(cspPages)) {
    fail(target.id, 'UNSAFE_CSP', `Forbidden directive in extension_pages CSP: ${cspPages}`);
  }

  // 8. Bundle security, environment isolation, copy neutrality, & size scan
  const files = walkFiles(target.dir);
  let totalRawBytes = 0;
  let totalGzipBytes = 0;
  let combinedJsText = '';

  for (const file of files) {
    const rel = path.relative(target.dir, file);
    const buf = fs.readFileSync(file);
    totalRawBytes += buf.byteLength;
    totalGzipBytes += zlib.gzipSync(buf, { level: 9 }).byteLength;

    if (/\.(?:js|mjs|cjs|html|css|json)$/i.test(file)) {
      const text = buf.toString('utf8');

      if (/\.(?:js|mjs|cjs)$/i.test(file)) {
        combinedJsText += '\n' + text;
        if (evalPattern.test(text)) {
          fail(target.id, 'FORBIDDEN_EVAL', `Found eval( in built bundle file ${rel}`);
        }
        if (newFunctionPattern.test(text)) {
          fail(target.id, 'FORBIDDEN_NEW_FUNCTION', `Found new Function( in built bundle file ${rel}`);
        }
        if (importScriptsRemotePattern.test(text)) {
          fail(target.id, 'REMOTE_SCRIPT', `Found remote importScripts( in ${rel}`);
        }
        for (const forbiddenSub of target.forbiddenSubstringsInJs) {
          if (text.includes(forbiddenSub)) {
            fail(
              target.id,
              'CROSS_ENV_LEAK',
              `Found forbidden cross-environment or wildcard URL "${forbiddenSub}" in ${rel}`,
            );
          }
        }
      }

      if (/\.html$/i.test(file) && remoteScriptTagPattern.test(text)) {
        fail(target.id, 'REMOTE_SCRIPT', `Found remote <script src> in ${rel}`);
      }

      if ((rel === 'highlighter.js' || rel === 'capture.js') && text.includes('@property')) {
        fail(target.id, 'SHADOW_DOM_TAILWIND_LEAK', `Found @property inside content script ${rel}`);
      }

      if (manualTokenUiPattern.test(text)) {
        fail(target.id, 'MANUAL_TOKEN_UI', `Found prohibited manual token input reference in ${rel}`);
      }

      if (chromeOnlyCopyPattern.test(text)) {
        fail(target.id, 'CHROME_ONLY_COPY', `Found Chrome-only user-facing copy in ${rel}`);
      }
    }
  }

  for (const reqSub of target.requiredSubstringsInJs) {
    if (!combinedJsText.includes(reqSub)) {
      fail(
        target.id,
        'MISSING_ENV_ENDPOINT',
        `Expected built bundle to contain environment endpoint "${reqSub}"`,
      );
    }
  }

  if (totalGzipBytes >= MAX_GZIPPED_TOTAL_BYTES) {
    fail(
      target.id,
      'BUNDLE_SIZE_BUDGET',
      `Gzipped bundle size ${(totalGzipBytes / 1024).toFixed(1)} KB exceeds 200 KB budget`,
    );
  }

  summaries.push(
    `${target.id}: ${files.length} files, ${(totalRawBytes / 1024).toFixed(1)} KB raw, ${(totalGzipBytes / 1024).toFixed(1)} KB gzipped < 200 KB`,
  );
}

// 9. Lockfile SPDX license compliance check (ZERO GPL/AGPL/LGPL/SSPL)
if (!fs.existsSync(lockfilePath)) {
  fail('lockfile', 'LOCKFILE_MISSING', 'package-lock.json is missing');
} else {
  const lockData = JSON.parse(fs.readFileSync(lockfilePath, 'utf8'));
  const copyleftRe =
    /\b(?:A?GPL(?:-[0-9.]+)?(?:-(?:only|or-later))?|GPLv[23]|AGPLv[23]|SSPL(?:-[0-9.]+)?|LGPL(?:-[0-9.]+)?(?:-(?:only|or-later))?|LGPLv[23](?:\.[0-9]+)?)\b|GNU\s+(?:Affero\s+|Lesser\s+)?General\s+Public\s+License/i;

  for (const [pkgPath, meta] of Object.entries(lockData.packages ?? {})) {
    if (!pkgPath) continue;
    const rawLicense = String(meta?.license ?? '').trim();
    if (!rawLicense) continue;

    const stripped = rawLicense.replace(/^\(+|\)+$/g, '').trim();
    const alternatives = stripped.split(/\s+OR\s+/);
    const hasPermissiveAlt = alternatives.some((alt) => !copyleftRe.test(alt));
    if (!hasPermissiveAlt) {
      fail('lockfile', 'PROHIBITED_LICENSE', `Package ${pkgPath} uses prohibited license: ${rawLicense}`);
    }
  }
}

if (errors.length > 0) {
  console.error('Manifest & bundle compliance check FAILED:');
  for (const err of errors) {
    console.error(`  - ${err}`);
  }
  process.exit(1);
}

console.log(
  `Manifest & bundle compliance check PASSED (${summaries.join(' | ')}; 0 prohibited licenses; 0 cross-env leaks; 0 Chrome-only copy).`,
);
