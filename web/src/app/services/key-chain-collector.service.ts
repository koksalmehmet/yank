// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Injectable, inject } from '@angular/core';
import { base64UrlDecode, equalBytes, normalizeServerAddress } from '../crypto/bytes';
import { deleteNextChain, loadNextChain } from '../crypto/device-store';
import { chainAfterRotation, deviceMac, entryVouchedBy, openKeyWrap } from '../crypto/key-rotation';
import { AccountKeys, SEED_SIZE, deriveAccountKeys, isKeyChainSize } from '../crypto/protocol';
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

  /**
   * The chain of a rotation this browser sent but did not see finish, when the server now holds this browser's entry
   * made under it. Null when none was saved or it did not finish; the saved chain is dropped in that case. The caller
   * calls `clearSavedRotation` once it holds the chain safely.
   */
  async settleRotation(auth: AccountAuth, keys: AccountKeys): Promise<Uint8Array<ArrayBuffer> | null> {
    const address = normalizeServerAddress(auth.serverOrigin);
    const next = await loadNextChain(address, keys.accountHeader);
    if (!next) {
      return null;
    }
    if (await this.rotationFinished(auth, keys, next)) {
      return next;
    }
    await deleteNextChain(address, keys.accountHeader);
    return null;
  }

  async clearSavedRotation(auth: AccountAuth, accountId: string): Promise<void> {
    await deleteNextChain(normalizeServerAddress(auth.serverOrigin), accountId);
  }

  /** Whether `next` is the chain the account now uses: it follows the held chain and the server holds this browser's entry made under it. */
  private async rotationFinished(auth: AccountAuth, keys: AccountKeys, next: Uint8Array): Promise<boolean> {
    if (
      !isKeyChainSize(next.byteLength) ||
      !equalBytes(chainAfterRotation(keys.chain, next.subarray(next.byteLength - SEED_SIZE)), next)
    ) {
      return false;
    }
    const nextKeys = await deriveAccountKeys(next);
    const pair = await this.wraps.pair(auth.serverOrigin);
    const list = await this.api.listDevices(auth);
    const thumbprint = await this.grants.deviceKeyThumbprint(auth.serverOrigin);
    return entryVouchedBy(nextKeys, list.devices.find((device) => device.current), thumbprint, pair.publicKeyBytes);
  }

  private async open(auth: AccountAuth, keys: AccountKeys, wrap: DeviceWrap): Promise<CollectedWrap> {
    const pair = await this.wraps.pair(auth.serverOrigin);
    const senderKey = base64UrlDecode(wrap.sender.wrapKey);
    const chain = await openKeyWrap(base64UrlDecode(wrap.wrapped), wrap.epoch, keys.accountId, pair, senderKey);
    const held = splitKeys(keys.chain);
    const received = splitKeys(chain);
    const newest = held[held.length - 1];
    // The checks run in this order so that a replayed or forged wrap never makes this browser give up its keys.
    if (!equalBytes(received[0], held[0])) {
      // Another account's first key: not a wrap of this account's chain.
      await this.api.acknowledgeWrap(auth);
      return NO_WRAP;
    }
    if (received.every((key) => lastIndexOfKey(held, key) >= 0)) {
      if (equalBytes(received[received.length - 1], newest)) {
        return { kind: 'current' };
      }
      // The wrap is older than the key this browser holds.
      await this.api.acknowledgeWrap(auth);
      return NO_WRAP;
    }
    const position = lastIndexOfKey(received, newest);
    if (position < 0) {
      throw new KeyChainGapError();
    }
    if (position === received.length - 1) {
      return { kind: 'current' };
    }
    if (!keysFollowInOrder(received.slice(0, position), held)) {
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
    const thumbprint = await this.grants.deviceKeyThumbprint(auth.serverOrigin);
    if (!(await entryVouchedBy(next, own, thumbprint, wrapKey))) {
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
