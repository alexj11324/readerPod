import { defineConfig } from 'wxt';
import preact from '@preact/preset-vite';
import tailwindcss from '@tailwindcss/vite';

const isStagingMode = process.env.WXT_STAGING_MODE === '1';
const isTestOrDevMode =
  process.env.WXT_TEST_MODE === '1' ||
  process.env.NODE_ENV === 'development';

if (isStagingMode && isTestOrDevMode) {
  throw new Error(
    'Conflicting build modes: WXT_STAGING_MODE=1 cannot be combined with WXT_TEST_MODE=1 or development mode.',
  );
}

const PROD_API_BASE_URL = 'https://getreaderpod.app/v1';
const PROD_WEB_APP_ORIGIN = 'https://app.getreaderpod.app';
const STAGING_API_BASE_URL = 'https://readerpod-staging.orvilo-preview.workers.dev/v1';
const STAGING_WEB_APP_ORIGIN = 'https://readerpod-web-staging.orvilo-preview.workers.dev';

const customOutDir = process.env.WXT_OUT_DIR || '.output';
const outDirTemplate = isStagingMode ? 'chrome-mv3-staging' : 'chrome-mv3';

export default defineConfig({
  outDir: customOutDir,
  outDirTemplate,
  targetBrowsers: ['chrome'],
  manifestVersion: 3,
  imports: false,
  vite: ({ mode }) => {
    const isLocalTest = isTestOrDevMode || mode === 'development';
    const buildEnv = isStagingMode ? 'staging' : isLocalTest ? 'test' : 'production';
    const defaultApiBaseUrl = isStagingMode ? STAGING_API_BASE_URL : PROD_API_BASE_URL;
    const defaultWebAppOrigin = isStagingMode ? STAGING_WEB_APP_ORIGIN : PROD_WEB_APP_ORIGIN;

    return {
      plugins: [preact(), tailwindcss()],
      define: {
        __READERPOD_TEST_MODE__: JSON.stringify(isLocalTest && !isStagingMode),
        __READERPOD_ENV__: JSON.stringify(buildEnv),
        __READERPOD_DEFAULT_API_BASE_URL__: JSON.stringify(defaultApiBaseUrl),
        __READERPOD_DEFAULT_WEB_APP_ORIGIN__: JSON.stringify(defaultWebAppOrigin),
      },
      build: {
        target: 'chrome120',
        sourcemap: false,
      },
    };
  },
  manifest: ({ mode }) => {
    const allowLocalhost = !isStagingMode && (isTestOrDevMode || mode === 'development');

    const hostPermissions = isStagingMode
      ? [`${STAGING_API_BASE_URL}/*`]
      : allowLocalhost
        ? [`${PROD_API_BASE_URL}/*`, 'http://127.0.0.1/*', 'http://localhost/*']
        : [`${PROD_API_BASE_URL}/*`];

    const externallyConnectableMatches = isStagingMode
      ? [`${STAGING_WEB_APP_ORIGIN}/oauth/callback*`]
      : allowLocalhost
        ? [
            `${PROD_WEB_APP_ORIGIN}/oauth/callback*`,
            'http://localhost:*/oauth/callback*',
            'http://127.0.0.1:*/oauth/callback*',
          ]
        : [`${PROD_WEB_APP_ORIGIN}/oauth/callback*`];

    const extensionName = isStagingMode ? 'ReaderPod Staging' : 'ReaderPod';

    return {
      name: extensionName,
      short_name: extensionName,
      description:
        'Save from your browser with one click, capture authorized page content privately, and highlight the open web with zero DOM mutation.',
      minimum_chrome_version: '114',
      icons: {
        16: 'icons/icon-16.png',
        32: 'icons/icon-32.png',
        48: 'icons/icon-48.png',
        128: 'icons/icon-128.png',
      },
      action: {
        default_title: isStagingMode ? 'Save to ReaderPod Staging' : 'Save to ReaderPod',
        default_icon: {
          16: 'icons/icon-16.png',
          32: 'icons/icon-32.png',
          48: 'icons/icon-48.png',
          128: 'icons/icon-128.png',
        },
      },
      permissions: ['activeTab', 'scripting', 'storage', 'contextMenus', 'alarms'],
      host_permissions: hostPermissions,
      optional_host_permissions: ['https://*/*', 'http://*/*'],
      externally_connectable: {
        matches: externallyConnectableMatches,
      },
      commands: {
        'save-page': {
          suggested_key: {
            default: 'Alt+Shift+S',
            mac: 'Alt+Shift+S',
          },
          description: 'Save current page to ReaderPod',
        },
        'highlight-selection': {
          suggested_key: {
            default: 'Alt+Shift+H',
            mac: 'Alt+Shift+H',
          },
          description: 'Highlight selected text to ReaderPod',
        },
      },
      content_security_policy: {
        extension_pages: "script-src 'self'; object-src 'self'",
      },
    };
  },
});
