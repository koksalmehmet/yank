import { bindings, defineConfig, exports } from "cf/config";
import * as entrypoint from "./worker/index.js" with { type: "cf-worker" };

export default defineConfig({
  worker: {
    name: "yank-sync",
    compatibilityDate: "2026-12-08",
    compatibilityFlags: ["nodejs_compat"],
    entrypoint,
    exports: { Yank: exports.durableObject({ storage: "sqlite" }) },
    env: {
      INVITE_DIGEST: bindings.text(process.env.YANK_INVITE_DIGEST ?? ""),
      YANK_SETUP: bindings.kv(),
    },
  },
});
