// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { createHash, randomBytes } from "node:crypto";
import { writeFileSync } from "node:fs";

const origin = process.argv[2];
if (!/^https:\/\/yank-sync\.[a-z0-9-]+\.workers\.dev$/.test(origin)) {
  throw new Error("Supply the Worker address, such as https://yank-sync.example.workers.dev");
}

// Keep the link on the operator's machine. Only its public digest goes to cf.
const token = randomBytes(24).toString("base64url");
const payload = Buffer.from(JSON.stringify({ v: 1, t: token })).toString("base64url");
const name = "Yank-" + Date.now() + ".txt";
writeFileSync(name, origin + "/invite#" + payload + "\n", {mode: 0o600, flag: "wx"});
console.error("Your single-use link is in " + name);
console.log(createHash("sha256").update(token).digest("hex"));
