import { parseHTML } from "linkedom/worker";

/**
 * Minimal Workers-compatible DOMParser backed by `linkedom/worker`.
 *
 * `defuddle/full` bundles Turndown, whose module-initialization probe checks
 * `window.DOMParser` (and `globalThis.DOMParser` for temporary HTML documents).
 * Importing this module BEFORE `defuddle/full` guarantees Turndown initializes
 * natively inside Cloudflare Workers V8 isolates with zero Node built-ins.
 */
export class WorkerDOMParser {
  parseFromString(input: string, _type: DOMParserSupportedType = "text/html"): Document {
    const html =
      typeof input === "string" && input.length > 0
        ? input
        : "<!doctype html><html><body></body></html>";
    return parseHTML(html).document;
  }
}

export function ensureWorkerDomParser(): void {
  if (typeof globalThis.DOMParser === "undefined") {
    Object.defineProperty(globalThis, "DOMParser", {
      value: WorkerDOMParser,
      writable: true,
      configurable: true,
    });
  }

  if (typeof globalThis.window === "undefined") {
    Object.defineProperty(globalThis, "window", {
      value: globalThis,
      writable: true,
      configurable: true,
    });
  } else if (typeof globalThis.window.DOMParser === "undefined") {
    Object.defineProperty(globalThis.window, "DOMParser", {
      value: WorkerDOMParser,
      writable: true,
      configurable: true,
    });
  }
}

ensureWorkerDomParser();
