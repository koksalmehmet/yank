// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Injectable, inject } from '@angular/core';
import { base64UrlDecode, base64UrlEncode, concatBytes, equalBytes, randomBytes } from '../crypto/bytes';
import { WrapKeys, deviceMac, recoveryMac, sealKeyWrap, sealRecoveryBlob } from '../crypto/key-rotation';
import { x25519PublicFromPrivate } from '../crypto/primitives';
import { AccountKeys, MAX_KEY_CHAIN_LENGTH, SEED_SIZE, deriveAccountKeys } from '../crypto/protocol';
import { DeviceEntry, DeviceList, DeviceWrapSender, RecoveryData, RotationRecovery, RotationWrap } from '../models/sync.models';
import { ActiveSession, AuthService, PASSKEY_RETRY_MESSAGE } from './auth.service';
import { GrantService } from './grant.service';
import { KeyChainCollector } from './key-chain-collector.service';
import { AccountAuth, SyncApiService } from './sync-api.service';
import { WrapKeyService } from './wrap-key.service';

const KEY_ROTATION_FEATURE = 'key-rotation';
const MAINTAIN_INTERVAL_MS = 15_000;
const DIGEST_SIZE = 32;
const BROWSER_KIND = 'browser';
export const RECOVERY_REQUIRED_MESSAGE = 'Set up a separate recovery key in a Yank app, then remove the device.';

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
  private readonly collector = inject(KeyChainCollector);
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

  /**
   * Collects a new key another device sent and makes sure the server holds this browser's wrap key. Unless `force` is
   * set it runs at most every 15 seconds. Resolves true while the account is at a newer key than this browser holds.
   */
  maintain(force = false): Promise<boolean> {
    if (this.running) {
      return this.running;
    }
    if (!force && Date.now() - this.lastRun < MAINTAIN_INTERVAL_MS) {
      return Promise.resolve(false);
    }
    this.lastRun = Date.now();
    this.running = this.maintainNow().finally(() => {
      this.running = null;
    });
    return this.running;
  }

  private async maintainNow(): Promise<boolean> {
    const signed = this.signedIn();
    if (!signed || signed.session.scope !== 'account') {
      return false;
    }
    try {
      if (!(await this.supported(signed.headers.serverOrigin))) {
        return false;
      }
      await this.collectWrap(signed);
      const current = this.signedIn();
      if (!current) {
        return false;
      }
      const { list } = await this.registerWrapKey(current);
      return list.epoch > current.session.keys.epoch;
    } catch (err) {
      console.warn('Could not check for a new account key.', err);
      return false;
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

  /** Takes the wrap of a newer key that another device made for this browser, and stores it under the passkey. */
  private async collectWrap(signed: Signed): Promise<void> {
    const { headers, session } = signed;
    const collected = await this.collector.collect(headers, session.keys);
    if (collected.kind === 'none') {
      return;
    }
    const passkeyUpdated =
      collected.kind === 'new' ? await this.auth.adoptKeyChain(collected.chain) : await this.auth.storeChainInPasskey();
    if (!passkeyUpdated) {
      // The wrap stays, so the next passkey sign-in collects it again.
      await this.auth.signOut(false, false, true, true, PASSKEY_RETRY_MESSAGE);
      return;
    }
    await this.api.acknowledgeWrap(headers);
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
    if (!own) {
      throw new Error('This browser is not ready to change the key. Try again.');
    }
    if (own.id === removedId) {
      throw new Error('You cannot remove the browser you are using.');
    }
    if (!list.devices.some((device) => device.id === removedId)) {
      throw new Error('That device is already gone.');
    }
    const recovery = list.recoveryData;
    if (!recovery) {
      throw new Error(RECOVERY_REQUIRED_MESSAGE);
    }
    const epoch = keys.epoch + 1;
    const chain = concatBytes(keys.chain, randomBytes(SEED_SIZE));
    const next = await deriveAccountKeys(chain);
    const ownThumbprint = await this.grants.deviceKeyThumbprint(headers.serverOrigin);
    const sender: DeviceWrapSender = {
      thumbprint: base64UrlEncode(ownThumbprint),
      wrapKey: base64UrlEncode(pair.publicKeyBytes),
      macs: await this.senderMacs(keys, epoch, ownThumbprint, pair.publicKeyBytes, own),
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
      const wrapped = await sealKeyWrap(chain, epoch, next.accountId, entry.wrapKey, pair);
      wraps.push({ ...target, wrapped: base64UrlEncode(wrapped) });
    }
    await this.api.rotateAccount(headers, {
      from: keys.epoch,
      to: epoch,
      remove: removedId,
      authority: base64UrlEncode(await x25519PublicFromPrivate(next.authorityKey)),
      recovery: await this.sealedRecovery(recovery, keys, next, chain),
      sender,
      wraps,
      drop: dropped.map((device) => device.id),
    });
    const passkeyUpdated = await this.auth.adoptKeyChain(chain);
    return { devicesToAddAgain: dropped.map((device) => device.name), passkeyUpdated };
  }

  /**
   * The recovery data for the new epoch: the stored one is checked under the current data key, then the new chain is
   * sealed to the same recovery seal key and vouched for under the new data key. The recovery key never changes.
   */
  private async sealedRecovery(
    recovery: RecoveryData,
    keys: AccountKeys,
    next: AccountKeys,
    chain: Uint8Array
  ): Promise<RotationRecovery> {
    const handle = base64UrlDecode(recovery.handle);
    const authorityKey = base64UrlDecode(recovery.key);
    const sealKey = base64UrlDecode(recovery.sealKey);
    const stored = await recoveryMac(keys.dataKey, keys.accountId, handle, authorityKey, sealKey);
    if (!equalBytes(stored, base64UrlDecode(recovery.mac))) {
      throw new Error('The recovery key could not be checked. Try again.');
    }
    const mac = await recoveryMac(next.dataKey, next.accountId, handle, authorityKey, sealKey);
    return { mac: base64UrlEncode(mac), blob: base64UrlEncode(await sealRecoveryBlob(chain, sealKey, handle)) };
  }

  /** This device's mac under the data key of each epoch before `epoch`, so a device that missed rotations can still vouch for it. */
  private async senderMacs(
    keys: AccountKeys,
    epoch: number,
    thumbprint: Uint8Array,
    wrapKey: Uint8Array,
    own: DeviceEntry
  ): Promise<string[]> {
    const macs: string[] = [];
    for (let index = 0; index < epoch; index++) {
      const earlier = await deriveAccountKeys(keys.chain.slice(0, SEED_SIZE * (index + 1)));
      try {
        const mac = await deviceMac(earlier.dataKey, earlier.accountId, thumbprint, wrapKey, own.name, own.kind);
        macs.push(base64UrlEncode(mac));
      } finally {
        earlier.chain.fill(0);
        earlier.authorityKey.fill(0);
        for (const dataKey of earlier.dataKeys) {
          dataKey.fill(0);
        }
      }
    }
    return macs;
  }

  /** The device's thumbprint and wrap key, when its mac is valid under the current data key. */
  private async verifiedEntry(
    device: DeviceEntry,
    keys: AccountKeys
  ): Promise<{ readonly thumbprint: Uint8Array<ArrayBuffer>; readonly wrapKey: Uint8Array<ArrayBuffer> } | null> {
    if (!device.thumbprint || !device.wrapKey || !device.mac) {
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
