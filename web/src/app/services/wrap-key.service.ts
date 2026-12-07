// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Injectable } from '@angular/core';
import { normalizeServerAddress } from '../crypto/bytes';
import type { WrapKeys } from '../crypto/key-rotation';
import { loadWrapKey, saveWrapKey, withLock } from '../crypto/device-store';
import { x25519GenerateKeyPair } from '../crypto/primitives';

/** This browser's long-term key for receiving a new account key. The private half can never be read out. */
@Injectable({ providedIn: 'root' })
export class WrapKeyService {
  private readonly pairs = new Map<string, WrapKeys>();

  async pair(origin: string): Promise<WrapKeys> {
    const address = normalizeServerAddress(origin);
    const known = this.pairs.get(address);
    if (known) {
      return known;
    }
    return withLock(`yank-wrap-key:${address}`, async () => {
      let stored = await loadWrapKey(address);
      if (!stored) {
        const generated = await x25519GenerateKeyPair(false);
        stored = { privateKey: generated.privateKey, publicKey: generated.publicKey };
        await saveWrapKey(address, stored);
      }
      const pair = { privateKey: stored.privateKey, publicKeyBytes: await publicBytes(stored.publicKey) };
      this.pairs.set(address, pair);
      return pair;
    });
  }
}

async function publicBytes(publicKey: CryptoKey): Promise<Uint8Array<ArrayBuffer>> {
  return new Uint8Array(await crypto.subtle.exportKey('raw', publicKey));
}
