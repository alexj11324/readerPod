import { defineUnlistedScript } from 'wxt/utils/define-unlisted-script';
import { captureSanitizedDom } from '../lib/dom-capture';
import type { DomCaptureResult } from '../lib/types';

declare global {
  interface Window {
    __readerpodCaptureSanitizedDom?: () => DomCaptureResult;
  }
}

export default defineUnlistedScript(() => {
  window.__readerpodCaptureSanitizedDom = () => captureSanitizedDom(document);
});
