// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Injectable, inject } from '@angular/core';
import { base64UrlDecode, equalBytes } from '../crypto/bytes';
import { deviceMac, openKeyWrap } from '../crypto/key-rotation';
import { AccountKeys, deriveAccountKeys } from '../crypto/protocol';
import { GrantService } from './grant.service';
import { AccountAuth, SyncApiService } from './sync-api.service';
import { WrapKeyService } from './wrap-key.service';

/** Opens the wrap that another device made of the account's next key, after checking every link of the chain of trust. */
@Injectable({ providedIn: 'root' })
export class KeyChainCollector {
  private readonly api = inject(SyncApiService);
  private readonly grants = inject(GrantService);
  private readonly wraps = inject(WrapKeyService);

  /** The key chain of the waiting wrap, or null when none waits or it is not newer. The caller acknowledges the wrap. */
  async collect(auth: AccountAuth, keys: AccountKeys): Promise<Uint8Array<ArrayBuffer> | null> {
    const wrap = await this.api.fetchWrap(auth);
    if (!wrap) {
      return null;
    }
    if (wrap.epoch <= keys.epoch) {
      await this.api.acknowledgeWrap(auth);
      return null;
    }
    try {
      const pair = await this.wraps.pair(auth.serverOrigin);
      const senderKey = base64UrlDecode(wrap.sender.wrapKey);
      if (wrap.sender.macs.length !== wrap.epoch) {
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
      if (!equalBytes(senderMac, base64UrlDecode(wrap.sender.macs[keys.epoch]))) {
        throw new Error('The new key did not come from a device of this account.');
      }
      const chain = await openKeyWrap(base64UrlDecode(wrap.wrapped), wrap.epoch, keys.accountId, pair, senderKey);
      if (!equalBytes(chain.subarray(0, keys.chain.byteLength), keys.chain)) {
        chain.fill(0);
        throw new Error('The new key does not continue the key this browser holds.');
      }
      await this.checkOwnMac(auth, chain, pair.publicKeyBytes);
      return chain;
    } catch (err) {
      await this.api.acknowledgeWrap(auth);
      throw err;
    }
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
