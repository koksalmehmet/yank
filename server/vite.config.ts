import { execFileSync } from "node:child_process";
import { copyFileSync } from "node:fs";
import { join } from "node:path";
import { cloudflare } from "@cloudflare/vite-plugin";
import { defineConfig } from "vite";

// The Deploy button runs cf build from a clean copy of server/. Compile before
// Vite resolves the worker's imports and use the matching Go runtime.
const goroot = execFileSync("go", ["env", "GOROOT"], { encoding: "utf8" }).trim();
execFileSync("go", ["build", "-mod=readonly", "-trimpath", "-ldflags=-s -w",
  "-o", "worker/yank.wasm", "./worker"], {
  env: { ...process.env, GOOS: "js", GOARCH: "wasm", CGO_ENABLED: "0" },
  stdio: "inherit",
});
copyFileSync(join(goroot, "lib/wasm/wasm_exec.js"), "worker/wasm_exec.js");

export default defineConfig({
  plugins: [cloudflare()],
  // Rebuilding the Go files during a reload must not trigger another reload.
  server: { watch: { ignored: ["**/worker/yank.wasm", "**/worker/wasm_exec.js"] } },
});
