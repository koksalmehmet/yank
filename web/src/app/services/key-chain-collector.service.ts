// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Injectable, inject } from '@angular/core';
import { base64UrlDecode, equalBytes } from '../crypto/bytes';
import { deviceMac, openKeyWrap } from '../crypto/key-rotation';
import { AccountKeys, SEED_SIZE, deriveAccountKeys } from '../crypto/protocol';
import { GrantService } from './grant.service';
import { DeviceWrap } from '../models/sync.models';
import { AccountAuth, SyncApiService } from './sync-api.service';
import { WrapKeyService } from './wrap-key.service';

/**
 * What a collection found. `current` is a wrap of the key this browser already holds, which stays unacknowledged
 * until the passkey that signed this browser in holds that key too.
 */
export type CollectedWrap =
  | { readonly kind: 'none' }
  | { readonly kind: 'current' }
  | { readonly kind: 'new'; readonly chain: Uint8Array<ArrayBuffer> };

const NO_WRAP: CollectedWrap = { kind: 'none' };

/** The newest key this browser holds has been dropped from the chain, so nobody can vouch for it any more. */
export class KeyChainGapError extends Error {
  constructor() {
    super('The account key changed while this browser was away. Add this browser again.');
  }
}

/** Opens the wrap that another device made of the account's next key chain, after checking every link of the chain of trust. */
@Injectable({ providedIn: 'root' })
export class KeyChainCollector {
  private readonly api = inject(SyncApiService);
  private readonly grants = inject(GrantService);
  private readonly wraps = inject(WrapKeyService);

  /** What the waiting wrap holds. The caller acknowledges the wrap once the passkey holds the new chain. */
  async collect(auth: AccountAuth, keys: AccountKeys): Promise<CollectedWrap> {
    const wrap = await this.api.fetchWrap(auth);
    if (!wrap) {
      return NO_WRAP;
    }
    try {
      return await this.open(auth, keys, wrap);
    } catch (err) {
      await this.api.acknowledgeWrap(auth);
      throw err;
    }
  }

  private async open(auth: AccountAuth, keys: AccountKeys, wrap: DeviceWrap): Promise<CollectedWrap> {
    const pair = await this.wraps.pair(auth.serverOrigin);
    const senderKey = base64UrlDecode(wrap.sender.wrapKey);
    const chain = await openKeyWrap(base64UrlDecode(wrap.wrapped), wrap.epoch, keys.accountId, pair, senderKey);
    const held = splitKeys(keys.chain);
    const received = splitKeys(chain);
    const position = lastIndexOfKey(received, held[held.length - 1]);
    if (position < 0) {
      if (lastIndexOfKey(held, received[received.length - 1]) >= 0) {
        // The wrap is older than the key this browser holds.
        await this.api.acknowledgeWrap(auth);
        return NO_WRAP;
      }
      throw new KeyChainGapError();
    }
    if (position === received.length - 1) {
      return { kind: 'current' };
    }
    if (!equalBytes(received[0], held[0]) || !keysFollowInOrder(received.slice(0, position), held)) {
      throw new Error('The new key does not continue the key this browser holds.');
    }
    if (wrap.sender.macs.length !== received.length - 1) {
      throw new Error('The new key did not come from a device of this account.');
    }
    const senderMac = await deviceMac(
      keys.dataKey,
      keys.accountId,
      base64UrlDecode(wrap.sender.thumbprint),
      senderKey,
      wrap.sender.name,
      wrap.sender.kind
    );
    if (!equalBytes(senderMac, base64UrlDecode(wrap.sender.macs[position]))) {
      throw new Error('The new key did not come from a device of this account.');
    }
    await this.checkOwnMac(auth, chain, pair.publicKeyBytes);
    return { kind: 'new', chain };
  }

  /** The device that rotated made this browser's entry with the new data key, which only a holder of the new key could do. */
  private async checkOwnMac(auth: AccountAuth, chain: Uint8Array, wrapKey: Uint8Array): Promise<void> {
    const next = await deriveAccountKeys(chain);
    const list = await this.api.listDevices(auth);
    const own = list.devices.find((device) => device.current);
    if (!own?.mac) {
      throw new Error('The new key could not be checked.');
    }
    const thumbprint = await this.grants.deviceKeyThumbprint(auth.serverOrigin);
    const expected = await deviceMac(next.dataKey, next.accountId, thumbprint, wrapKey, own.name, own.kind);
    if (!equalBytes(expected, base64UrlDecode(own.mac))) {
      throw new Error('The new key could not be checked.');
    }
  }
}

function splitKeys(chain: Uint8Array): Uint8Array[] {
  const keys: Uint8Array[] = [];
  for (let offset = 0; offset < chain.byteLength; offset += SEED_SIZE) {
    keys.push(chain.subarray(offset, offset + SEED_SIZE));
  }
  return keys;
}

function lastIndexOfKey(keys: readonly Uint8Array[], key: Uint8Array): number {
  for (let index = keys.length - 1; index >= 0; index--) {
    if (equalBytes(keys[index], key)) {
      return index;
    }
  }
  return -1;
}

/** Whether every key of `received` is one of `held`, in the same order. */
function keysFollowInOrder(received: readonly Uint8Array[], held: readonly Uint8Array[]): boolean {
  let next = 0;
  for (const key of received) {
    while (next < held.length && !equalBytes(held[next], key)) {
      next++;
    }
    if (next === held.length) {
      return false;
    }
    next++;
  }
  return true;
}
