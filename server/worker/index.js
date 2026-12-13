// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { DurableObject } from "cloudflare:workers";
import { memfs } from "memfs";
import "./wasm_exec.js";
import module from "./yank.wasm";

const MiB = 1024 * 1024;
const maxInput = 3 * MiB;
const chunkSize = MiB;
const root = "/yank";

// The Go port uses Node's callback filesystem. Complete each call synchronously
// so a request cannot yield between changing the in-memory tree and committing it.
function goFilesystem(fs, dirty) {
  const handles = new Map();
  const bridge = { constants: fs.constants, writeSync: globalThis.fs.writeSync };
  const methods = ["open", "close", "stat", "fstat", "lstat", "readdir", "mkdir", "rmdir",
    "read", "write", "unlink", "rename", "fsync", "truncate", "ftruncate", "chmod"];
  for (const name of methods) {
    bridge[name] = (...args) => {
      const done = args.pop();
      const [path, target] = args;
      let value;
      try {
        value = fs[name + "Sync"](...args);
        if (name === "open") {
          handles.set(value, path);
          if (target & (fs.constants.O_CREAT | fs.constants.O_TRUNC)) dirty.add(path);
        } else if (name === "close") {
          handles.delete(path);
        } else if (name === "write" || name === "ftruncate") {
          dirty.add(handles.get(path));
        } else if (name === "rename") {
          dirty.add(path);
          dirty.add(target);
        } else if (["mkdir", "rmdir", "unlink", "truncate"].includes(name)) {
          dirty.add(path);
        }
      } catch (error) {
        done(error);
        return;
      }
      done(null, value);
    };
  }
  return bridge;
}

// Store only modified paths. A directory rename moves its complete subtree.
// Each chunk is smaller than SQLite's row limit, even for multi-MiB files.
class Volume {
  fs = memfs().fs;
  dirty = new Set();

  constructor(storage, digest) {
    this.storage = storage;
    this.sql = storage.sql;
    this.sql.exec("CREATE TABLE IF NOT EXISTS files (path TEXT, part INTEGER, data BLOB, PRIMARY KEY(path, part))");
    for (const {path, data} of this.sql.exec("SELECT path, data FROM files ORDER BY path, part")) {
      if (data === null) this.fs.mkdirSync(path, {recursive: true, mode: 0o700});
      else this.fs.appendFileSync(path, new Uint8Array(data), {mode: 0o600});
    }
    if (digest && !/^[a-f0-9]{64}$/.test(digest)) throw new Error("Invalid invite digest");
    if (digest && !storage.kv.get("issued:" + digest)) {
      storage.transactionSync(() => {
        const dir = root + "/enrol-invites";
        this.fs.mkdirSync(dir, {recursive: true, mode: 0o700});
        const expires = new Date(Date.now() + 86400000).toISOString();
        this.fs.writeFileSync(dir + "/" + digest, JSON.stringify({expires}), {mode: 0o600});
        this.save(root);
        storage.kv.put("issued:" + digest, true);
      });
    }
  }

  save(path) {
    if (this.fs.statSync(path).isDirectory()) {
      this.sql.exec("INSERT OR REPLACE INTO files VALUES (?, 0, NULL)", path);
      for (const item of this.fs.readdirSync(path)) this.save(path + "/" + item);
    } else {
      const bytes = this.fs.readFileSync(path);
      for (let offset = 0; offset < Math.max(1, bytes.length); offset += chunkSize) {
        this.sql.exec("INSERT OR REPLACE INTO files VALUES (?, ?, ?)", path,
          offset / chunkSize, bytes.subarray(offset, offset + chunkSize));
      }
    }
  }

  flush() {
    if (!this.dirty.size) return;
    this.storage.transactionSync(() => {
      for (const path of this.dirty) {
        this.sql.exec("DELETE FROM files WHERE path = ? OR (path >= ? AND path < ?)", path, path + "/", path + "0");
        if (this.fs.existsSync(path)) this.save(path);
      }
    });
    this.dirty.clear();
  }
}

export class Yank extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    this.volume = new Volume(ctx.storage, env.INVITE_DIGEST);
  }

  start(origin) {
    globalThis.fs = goFilesystem(this.volume.fs, this.volume.dirty);
    const go = new globalThis.Go();
    go.env = { YANK_SYNC_PUBLIC_ADDRESS: origin };
    globalThis.yankServe = undefined;
    go.run(new WebAssembly.Instance(module, go.importObject)).catch(() => this.ctx.abort("Sync runtime stopped"));
    if (!globalThis.yankServe) throw new Error("Sync runtime did not start");
    this.serve = globalThis.yankServe;
    this.volume.flush();
  }

  async fetch(request) {
    const bytes = await request.bytes();
    const origin = new URL(request.url).origin;
    if (!this.serve) {
      this.start(origin);
      this.origin = origin;
    }
    if (this.origin !== origin) return new Response(null, {status: 421});
    try {
      const result = await new Promise(resolve => this.serve(request.method, request.url,
        request.headers.get("cf-connecting-ip") ?? "127.0.0.1",
        JSON.stringify(Object.fromEntries(request.headers)), bytes, resolve));
      this.volume.flush();
      if (!result) return new Response(null, {status: 400});
      const [status, headers, body] = result;
      return new Response(status === 204 || status === 304 || request.method === "HEAD" ? null : body, {status, headers});
    } catch {
      // Discard the volatile view after a failed commit. Never acknowledge a lost write.
      this.ctx.abort("Sync request could not commit");
    }
  }
}

export default {
  async fetch(request, env, ctx) {
    const url = new URL(request.url);
    const local = url.hostname === "localhost" || url.hostname === "127.0.0.1";
    if (!local && (url.protocol !== "https:" || !/^yank-sync\.[a-z0-9-]+\.workers\.dev$/.test(url.hostname))) {
      return new Response(null, {status: 421});
    }
    if (!url.pathname.startsWith("/v1/")) return new Response(null, {status: 404});
    if (request.body) {
      const reader = request.body.getReader();
      const chunks = [];
      let size = 0;
      for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        size += value.length;
        if (size > maxInput) {
          await reader.cancel();
          return new Response(null, {status: 413});
        }
        chunks.push(value);
      }
      request = new Request(request, {body: new Blob(chunks)});
    }
    return ctx.exports.Yank.getByName("sync").fetch(request);
  }
};
