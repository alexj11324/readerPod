import { spawn } from "node:child_process";
import { startRssHubAdapter } from "./adapter.mjs";

const upstream = spawn("npm", ["run", "start"], {
  cwd: "/app",
  env: {
    ...process.env,
    NODE_ENV: "production",
    PORT: "1201",
    LISTEN_INADDR_ANY: "1",
  },
  stdio: "inherit",
});

const adapter = startRssHubAdapter(1200);
let shuttingDown = false;

function shutdown(code = 0) {
  if (shuttingDown) return;
  shuttingDown = true;
  adapter.close(() => {});
  if (!upstream.killed) upstream.kill("SIGTERM");
  setTimeout(() => process.exit(code), 250).unref();
}

process.on("SIGTERM", () => shutdown(0));
process.on("SIGINT", () => shutdown(0));
upstream.on("exit", (code) => shutdown(code ?? 1));
