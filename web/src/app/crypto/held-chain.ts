// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { base64UrlEncode, frame, normalizeServerAddress, utf8Encode } from './bytes';
import { loadHeldChain, saveHeldChain } from './device-store';
import { sha256 } from './primitives';
import { AccountKeys, SEED_SIZE } from './protocol';

export const OLDER_KEY_MESSAGE =
  'This passkey holds an older account key than this browser has seen. Scan the code with Yank on your phone instead.';

async function fingerprint(key: Uint8Array): Promise<string> {
  return base64UrlEncode(await sha256(frame(utf8Encode('yank-web/1/held-key'), key)));
}

/** Notes the newest key of the chain this browser now holds, so it can refuse a copy of the chain that is older. */
export async function rememberHeldChain(origin: string, keys: AccountKeys): Promise<void> {
  const length = keys.chain.byteLength / SEED_SIZE;
  const newest = keys.chain.subarray(keys.chain.byteLength - SEED_SIZE);
  await saveHeldChain(normalizeServerAddress(origin), keys.accountHeader, { fingerprint: await fingerprint(newest), length });
}

/** Throws when `keys` lacks the newest key this browser held before: the server served an older chain than the account has. */
export async function requireNotOlderChain(origin: string, keys: AccountKeys): Promise<void> {
  const held = await loadHeldChain(normalizeServerAddress(origin), keys.accountHeader);
  if (!held) {
    return;
  }
  const length = keys.chain.byteLength / SEED_SIZE;
  if (length >= held.length) {
    for (let offset = 0; offset < keys.chain.byteLength; offset += SEED_SIZE) {
      if ((await fingerprint(keys.chain.subarray(offset, offset + SEED_SIZE))) === held.fingerprint) {
        return;
      }
    }
  }
  throw new Error(OLDER_KEY_MESSAGE);
}
