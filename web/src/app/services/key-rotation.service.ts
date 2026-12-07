// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Injectable, inject } from '@angular/core';
import { base64UrlDecode, base64UrlEncode, concatBytes, equalBytes, randomBytes } from '../crypto/bytes';
import {
  WrapKeys,
  deriveRecoveryKeys,
  deviceMac,
  openKeyWrap,
  recoveryAuthorityPublicKey,
  sealKeyWrap,
  sealRecoveryBlob,
} from '../crypto/key-rotation';
import { x25519PublicFromPrivate } from '../crypto/primitives';
import { AccountKeys, MAX_KEY_CHAIN_LENGTH, SEED_SIZE, deriveAccountKeys } from '../crypto/protocol';
import { DeviceEntry, DeviceList, RotationWrap } from '../models/sync.models';
import { ActiveSession, AuthService } from './auth.service';
import { GrantService } from './grant.service';
import { AccountAuth, SyncApiService } from './sync-api.service';
import { WrapKeyService } from './wrap-key.service';

const KEY_ROTATION_FEATURE = 'key-rotation';
const MAINTAIN_INTERVAL_MS = 15_000;
const DIGEST_SIZE = 32;
const BROWSER_KIND = 'browser';

/** What a removal tells the person. */
export interface RotationResult {
  /** Names of devices that could not receive the new key and must be added again. */
  readonly devicesToAddAgain: readonly string[];
  /** False when the passkey that signed this browser in still holds the old key and must be added again. */
  readonly passkeyUpdated: boolean;
}

interface Signed {
  readonly headers: AccountAuth;
  readonly session: ActiveSession;
}

/** Keeps this browser on the account's current key, and changes the key when it removes a device. */
@Injectable({ providedIn: 'root' })
export class KeyRotationService {
  private readonly api = inject(SyncApiService);
  private readonly auth = inject(AuthService);
  private readonly grants = inject(GrantService);
  private readonly wraps = inject(WrapKeyService);

  private readonly supportByServer = new Map<string, boolean>();
  private running: Promise<void> | null = null;
  private lastRun = 0;

  /** Whether the server can change keys. An older server keeps the account key as the recovery key. */
  async supported(serverOrigin: string): Promise<boolean> {
    const known = this.supportByServer.get(serverOrigin);
    if (known !== undefined) {
      return known;
    }
    const info = await this.api.getInfoForServer(serverOrigin);
    const supported = info.features?.includes(KEY_ROTATION_FEATURE) ?? false;
    this.supportByServer.set(serverOrigin, supported);
    return supported;
  }

  /** Collects a new key another device sent and makes sure the server holds this browser's wrap key. At most every 15 seconds. */
  maintain(): Promise<void> {
    if (this.running) {
      return this.running;
    }
    if (Date.now() - this.lastRun < MAINTAIN_INTERVAL_MS) {
      return Promise.resolve();
    }
    this.lastRun = Date.now();
    this.running = this.maintainNow().finally(() => {
      this.running = null;
    });
    return this.running;
  }

  private async maintainNow(): Promise<void> {
    const signed = this.signedIn();
    if (!signed || signed.session.scope !== 'account') {
      return;
    }
    try {
      if (!(await this.supported(signed.headers.serverOrigin))) {
        return;
      }
      await this.collectWrap(signed);
      const current = this.signedIn();
      if (current) {
        await this.registerWrapKey(current);
      }
    } catch (err) {
      console.warn('Could not check for a new account key.', err);
    }
  }

  /** Changes the account key and ends `removedId`. Every other approved device collects the new key at its next sync. */
  async removeDevice(removedId: string): Promise<RotationResult> {
    const first = this.signedIn();
    if (!first || !(await this.supported(first.headers.serverOrigin))) {
      throw new Error('This server cannot change the account key.');
    }
    await this.collectWrap(first);
    const signed = this.signedIn();
    if (!signed) {
      throw new Error('Sign in again, then remove the device.');
    }
    const registered = await this.registerWrapKey(signed);
    return this.sendRotation(signed, registered.pair, registered.list, removedId);
  }

  private signedIn(): Signed | null {
    const session = this.auth.session();
    const headers = this.auth.authHeaders;
    return session && headers ? { headers, session } : null;
  }

  /** Makes sure the server holds this browser's wrap key with a mac that the account's data key vouches for. */
  private async registerWrapKey(signed: Signed): Promise<{ readonly pair: WrapKeys; readonly list: DeviceList }> {
    const { headers, session } = signed;
    const pair = await this.wraps.pair(headers.serverOrigin);
    const list = await this.api.listDevices(headers);
    const own = list.devices.find((device) => device.current);
    if (own && own.wrapKey === base64UrlEncode(pair.publicKeyBytes) && own.mac !== null) {
      return { pair, list };
    }
    // The server keeps the name and kind a browser signed in with until a device approves it, and the mac covers both.
    const thumbprint = await this.grants.deviceKeyThumbprint(headers.serverOrigin);
    const mac = await deviceMac(
      session.keys.dataKey,
      session.keys.accountId,
      thumbprint,
      pair.publicKeyBytes,
      own?.name ?? session.sessionName,
      own?.kind ?? BROWSER_KIND
    );
    await this.api.setWrapKey(headers, pair.publicKeyBytes, mac);
    return { pair, list: await this.api.listDevices(headers) };
  }

  /** Takes the wrap of the next key epoch that another device made for this browser. */
  private async collectWrap(signed: Signed): Promise<void> {
    const { headers, session } = signed;
    const wrap = await this.api.fetchWrap(headers);
    if (!wrap) {
      return;
    }
    const keys = session.keys;
    if (wrap.epoch <= keys.epoch) {
      await this.api.acknowledgeWrap(headers);
      return;
    }
    if (wrap.epoch !== keys.epoch + 1) {
      await this.auth.signOut(
        false,
        false,
        true,
        true,
        'The account key changed while this browser was away. Add this browser again.'
      );
      return;
    }
    const pair = await this.wraps.pair(headers.serverOrigin);
    let chain: Uint8Array<ArrayBuffer>;
    try {
      const senderKey = base64UrlDecode(wrap.sender.wrapKey);
      const expected = await deviceMac(
        keys.dataKey,
        keys.accountId,
        base64UrlDecode(wrap.sender.thumbprint),
        senderKey,
        wrap.sender.name,
        wrap.sender.kind
      );
      if (!equalBytes(expected, base64UrlDecode(wrap.sender.mac))) {
        throw new Error('The new key did not come from a device of this account.');
      }
      const newKey = await openKeyWrap(base64UrlDecode(wrap.wrapped), wrap.epoch, keys.accountId, pair, senderKey);
      chain = concatBytes(keys.chain, newKey);
      newKey.fill(0);
      await this.checkOwnMac(headers, chain, pair);
    } catch (err) {
      await this.api.acknowledgeWrap(headers);
      throw err;
    }
    const passkeyUpdated = await this.auth.adoptKeyChain(chain);
    await this.api.acknowledgeWrap(headers);
    if (!passkeyUpdated) {
      console.warn('The passkey was not updated, so it still holds the old account key.');
    }
  }

  /** The device that rotated made this browser's entry with the new data key, which only a holder of the new key could do. */
  private async checkOwnMac(headers: AccountAuth, chain: Uint8Array, pair: WrapKeys): Promise<void> {
    const next = await deriveAccountKeys(chain);
    const list = await this.api.listDevices(headers);
    const own = list.devices.find((device) => device.current);
    if (!own?.mac) {
      throw new Error('The new key could not be checked.');
    }
    const thumbprint = await this.grants.deviceKeyThumbprint(headers.serverOrigin);
    const expected = await deviceMac(next.dataKey, next.accountId, thumbprint, pair.publicKeyBytes, own.name, own.kind);
    if (!equalBytes(expected, base64UrlDecode(own.mac))) {
      throw new Error('The new key could not be checked.');
    }
  }

  private async sendRotation(
    signed: Signed,
    pair: WrapKeys,
    list: DeviceList,
    removedId: string
  ): Promise<RotationResult> {
    const { headers, session } = signed;
    const keys = session.keys;
    if (list.epoch !== keys.epoch) {
      throw new Error('The account key changed on another device. Try again.');
    }
    if (keys.chain.byteLength >= SEED_SIZE * MAX_KEY_CHAIN_LENGTH) {
      throw new Error('The account key has changed too many times. Use Change account key in a Yank app.');
    }
    const own = list.devices.find((device) => device.current);
    if (!own?.mac) {
      throw new Error('This browser is not ready to change the key. Try again.');
    }
    if (own.id === removedId) {
      throw new Error('You cannot remove the browser you are using.');
    }
    if (!list.devices.some((device) => device.id === removedId)) {
      throw new Error('That device is already gone.');
    }
    const epoch = keys.epoch + 1;
    const newSeed = randomBytes(SEED_SIZE);
    const chain = concatBytes(keys.chain, newSeed);
    const next = await deriveAccountKeys(chain);
    const ownThumbprint = await this.grants.deviceKeyThumbprint(headers.serverOrigin);
    const sender = {
      thumbprint: base64UrlEncode(ownThumbprint),
      wrapKey: base64UrlEncode(pair.publicKeyBytes),
      mac: own.mac,
      name: own.name,
      kind: deviceKind(own),
    };
    const wraps: RotationWrap[] = [];
    const dropped: DeviceEntry[] = [];
    for (const device of list.devices) {
      if (device.id === removedId) {
        continue;
      }
      const entry = device.current
        ? { thumbprint: ownThumbprint, wrapKey: pair.publicKeyBytes }
        : await this.verifiedEntry(device, keys);
      if (!entry) {
        dropped.push(device);
        continue;
      }
      const mac = await deviceMac(next.dataKey, next.accountId, entry.thumbprint, entry.wrapKey, device.name, device.kind);
      const target = { id: device.id, wrapKey: base64UrlEncode(entry.wrapKey), mac: base64UrlEncode(mac) };
      if (device.current) {
        wraps.push({ ...target, wrapped: '' });
        continue;
      }
      const wrapped = await sealKeyWrap(newSeed, epoch, next.accountId, entry.wrapKey, pair);
      wraps.push({ ...target, sender, wrapped: base64UrlEncode(wrapped) });
    }
    // Nobody knows this recovery key. It replaces the old one, which the removed device may hold, until a Yank app makes a new one.
    const recovery = await deriveRecoveryKeys(randomBytes(SEED_SIZE));
    try {
      await this.api.rotateAccount(headers, {
        from: keys.epoch,
        to: epoch,
        remove: removedId,
        authority: base64UrlEncode(await x25519PublicFromPrivate(next.authorityKey)),
        recovery: {
          handle: base64UrlEncode(recovery.handle),
          key: base64UrlEncode(await recoveryAuthorityPublicKey(recovery)),
          blob: base64UrlEncode(await sealRecoveryBlob(chain, recovery)),
        },
        wraps,
        drop: dropped.map((device) => device.id),
      });
    } finally {
      newSeed.fill(0);
      recovery.wrapKey.fill(0);
      recovery.authorityKey.fill(0);
    }
    const passkeyUpdated = await this.auth.adoptKeyChain(chain);
    return { devicesToAddAgain: dropped.map((device) => device.name), passkeyUpdated };
  }

  /** The device's thumbprint and wrap key, when its mac is valid under the current data key and it has collected the last wrap. */
  private async verifiedEntry(
    device: DeviceEntry,
    keys: AccountKeys
  ): Promise<{ readonly thumbprint: Uint8Array<ArrayBuffer>; readonly wrapKey: Uint8Array<ArrayBuffer> } | null> {
    if (device.wrapPending || !device.thumbprint || !device.wrapKey || !device.mac) {
      return null;
    }
    const thumbprint = base64UrlDecode(device.thumbprint);
    const wrapKey = base64UrlDecode(device.wrapKey);
    const mac = base64UrlDecode(device.mac);
    if (thumbprint.byteLength !== DIGEST_SIZE || wrapKey.byteLength !== DIGEST_SIZE) {
      return null;
    }
    const expected = await deviceMac(keys.dataKey, keys.accountId, thumbprint, wrapKey, device.name, device.kind);
    return equalBytes(expected, mac) ? { thumbprint, wrapKey } : null;
  }
}

function deviceKind(device: DeviceEntry): 'app' | 'browser' {
  return device.kind === BROWSER_KIND ? BROWSER_KIND : 'app';
}
