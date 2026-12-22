import fs from "node:fs";
import path from "node:path";
import { registerHooks } from "node:module";
import { fileURLToPath, pathToFileURL } from "node:url";

const CLOUDFLARE_CONTAINERS_STUB = `
export class Container {
  constructor(ctx, env) {
    this.ctx = ctx;
    this.env = env;
    this.envVars = {};
  }
}
export function getContainer(namespace, instanceName = "default") {
  if (namespace && typeof namespace.__getContainer === "function") {
    return namespace.__getContainer(instanceName);
  }
  if (namespace && typeof namespace.__fetch === "function") {
    return { fetch: namespace.__fetch.bind(namespace) };
  }
  if (
    namespace &&
    typeof namespace.idFromName === "function" &&
    typeof namespace.get === "function"
  ) {
    return namespace.get(namespace.idFromName(instanceName));
  }
  return {
    async fetch() {
      return new Response(JSON.stringify({ code: "CONTAINER_STUB" }), {
        status: 503,
        headers: { "Content-Type": "application/json" },
      });
    },
  };
}
`;

const CLOUDFLARE_WORKERS_STUB = `
export class DurableObject {
  constructor(ctx, env) {
    this.ctx = ctx;
    this.env = env;
  }
}
export class WorkflowEntrypoint {
  constructor(ctx, env) {
    this.ctx = ctx;
    this.env = env;
  }
}
`;

registerHooks({
  resolve(specifier, context, nextResolve) {
    if (specifier === "@cloudflare/containers") {
      return { url: "virtual://cloudflare-containers", shortCircuit: true };
    }
    if (specifier === "cloudflare:workers") {
      return { url: "virtual://cloudflare-workers", shortCircuit: true };
    }
    try {
      return nextResolve(specifier, context);
    } catch (err) {
      const parentIsNodeModules = context.parentURL?.includes("/node_modules/") ?? false;
      if (!parentIsNodeModules && specifier.startsWith(".")) {
        const parentDir = context.parentURL ? path.dirname(fileURLToPath(context.parentURL)) : process.cwd();
        const candidateTs = path.resolve(parentDir, `${specifier}.ts`);
        if (fs.existsSync(candidateTs)) {
          return { url: pathToFileURL(candidateTs).href, shortCircuit: true };
        }
        const candidateIndexTs = path.resolve(parentDir, specifier, "index.ts");
        if (fs.existsSync(candidateIndexTs)) {
          return { url: pathToFileURL(candidateIndexTs).href, shortCircuit: true };
        }
      }
      throw err;
    }
  },
  load(url, context, nextLoad) {
    if (url === "virtual://cloudflare-containers") {
      return {
        format: "module",
        source: CLOUDFLARE_CONTAINERS_STUB,
        shortCircuit: true,
      };
    }
    if (url === "virtual://cloudflare-workers") {
      return {
        format: "module",
        source: CLOUDFLARE_WORKERS_STUB,
        shortCircuit: true,
      };
    }
    if (url.endsWith(".wasm")) {
      const filePath = JSON.stringify(fileURLToPath(url));
      return {
        format: "module",
        source: `import fs from "node:fs";\nexport default new WebAssembly.Module(fs.readFileSync(${filePath}));\n`,
        shortCircuit: true,
      };
    }
    if (url.endsWith(".ts")) {
      return {
        format: "module-typescript",
        source: fs.readFileSync(fileURLToPath(url)),
        shortCircuit: true,
      };
    }
    return nextLoad(url, context);
  },
});
