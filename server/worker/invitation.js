// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Buffer } from "node:buffer";
import { createHash, randomBytes } from "node:crypto";

export function invitation(origin) {
  const token = randomBytes(24).toString("base64url");
  const payload = Buffer.from(JSON.stringify({ v: 1, t: token })).toString("base64url");
  return {
    link: origin + "/invite#" + payload,
    digest: createHash("sha256").update(token).digest("hex"),
  };
}
