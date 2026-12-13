// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { invitation } from "./invitation.js";
import { writeFileSync } from "node:fs";

const origin = process.argv[2];
if (!/^https:\/\/yank-sync\.[a-z0-9-]+\.workers\.dev$/.test(origin)) {
  throw new Error("Supply the Worker address, such as https://yank-sync.example.workers.dev");
}

// Keep the link on the operator's machine. Only its public digest goes to cf.
const { link, digest } = invitation(origin);
const name = "Yank-" + Date.now() + ".txt";
writeFileSync(name, link + "\n", {mode: 0o600, flag: "wx"});
console.error("Your single-use link is in " + name);
console.log(digest);
