// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Injectable, inject } from '@angular/core';
import {
  base64UrlDecode,
  base64UrlEncode,
  equalBytes,
  hexDecode,
  normalizeServerAddress,
  randomBytes,
} from '../crypto/bytes';
import { RECOVERY_KEY_SIZE, encodeRecoveryKey } from '../crypto/codes';
import {
  deleteNextChain,
  deleteUnconfirmedRecovery,
  loadUnconfirmedRecovery,
  saveNextChain,
  saveUnconfirmedRecovery,
  withLock,
} from '../crypto/device-store';
import {
  WrapKeys,
  chainAfterRotation,
  deriveRecoveryKeys,
  deviceMac,
  entryVouchedBy,
  recoveryMac,
  sealKeyWrap,
  sealRecoveryBlob,
} from '../crypto/key-rotation';
import { x25519PublicFromPrivate } from '../crypto/primitives';
import {
  AccountKeys,
  MAX_KEY_CHAIN_LENGTH,
  SEED_SIZE,
  chainKeyCount,
  deriveAccountKeys,
  openRecord,
  sealRecord,
} from '../crypto/protocol';
import {
  AccountRotation,
  DeviceEntry,
  DeviceList,
  DeviceWrapSender,
  RecordListEntry,
  NewRecovery,
  RotationWrap,
} from '../models/sync.models';
import { ActiveSession, AuthService, PASSKEY_RETRY_MESSAGE } from './auth.service';
import { GrantService } from './grant.service';
import { CollectedWrap, KeyChainCollector, KeyChainGapError } from './key-chain-collector.service';
import { AccountAuth, SyncApiService } from './sync-api.service';
import { ApiError } from './sync-http';
import { WrapKeyService } from './wrap-key.service';

const KEY_ROTATION_FEATURE = 'key-rotation';
/** Held while a key check or a rotation runs, so a check never settles a rotation that is still being sent. */
const ROTATION_LOCK = 'yank-key-rotation';
const MAINTAIN_INTERVAL_MS = 15_000;
const DIGEST_SIZE = 32;
const BROWSER_KIND = 'browser';
export const RECOVERY_REQUIRED_MESSAGE = 'Set up a separate recovery key, then remove the device.';
const KEY_CHANGED_MESSAGE = 'The account key changed on another device. Try again.';
const CATCHING_UP_MESSAGE = 'Sync is catching up. Try again in a moment.';
const SIGN_IN_AGAIN_REMOVE_MESSAGE = 'Sign in again, then remove the device.';
const SIGN_IN_AGAIN_ADD_MESSAGE = 'Sign in again, then add the device.';
const CANNOT_KEEP_RECOVERY_MESSAGE = 'The new recovery key could not be saved in this browser, so nothing was changed.';
/** Answers that say the server did not take what was sent: bad request, nothing to replace, another epoch or key. */
const DEFINITE_REFUSALS: readonly number[] = [400, 404, 409];
const EPOCH_MISMATCH_CODE = 'epoch-mismatch';
const RECOVERY_EXISTS_CODE = 'exists';
const RECOVERY_UNSUPPORTED_MESSAGE = 'This server can’t make a new recovery key.';
const SIGN_IN_AGAIN_RECOVERY_MESSAGE = 'Sign in again, then make a new recovery key.';

/** What a removal tells the person. */
export interface RotationResult {
  /** Names of devices that could not receive the new key and must be added again. */
  readonly devicesToAddAgain: readonly string[];
  /** False when the passkey that signed this browser in still holds the old key and must be added again. */
  readonly passkeyUpdated: boolean;
  /** The new recovery key, to show once; the old one no longer works. */
  readonly recoveryKey: string;
}

/** A removal waits while a new recovery key that the person has not confirmed saving is still on screen. */
export class RecoveryNotSavedError extends Error {
  constructor() {
    super('Save your recovery key first.');
  }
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
  private running: Promise<boolean> | null = null;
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
   * set it runs at most every 15 seconds. Resolves true when this run adopted a newer data key, when the account has
   * a newer key that has not reached this browser yet, or when the check failed and a newer key cannot be ruled out.
   */
  maintain(force = false): Promise<boolean> {
    if (this.running) {
      return this.running;
    }
    if (!force && Date.now() - this.lastRun < MAINTAIN_INTERVAL_MS) {
      return Promise.resolve(false);
    }
    this.lastRun = Date.now();
    this.running = withLock(ROTATION_LOCK, () => this.maintainNow()).finally(() => {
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
      await this.settleRotation(signed);
      const settled = this.signedIn();
      if (!settled) {
        return false;
      }
      await this.reconcileRecovery(settled);
      await this.collectWrap(settled);
      const current = this.signedIn();
      if (!current) {
        return false;
      }
      const registered = await this.registerWrapKey(current);
      // A newer key was adopted when the data key changed since this run started, so records sealed under it can be pulled.
      if (!equalBytes(current.session.keys.dataKey, signed.session.keys.dataKey)) {
        return true;
      }
      // Otherwise a newer key may still be on its way when this browser's own entry is not made under the key it holds.
      return !(await this.holdsNewestKey(current, registered));
    } catch (err) {
      console.warn('Could not check for a new account key.', err);
      // A failed check cannot show that this browser holds the newest key, so a caller keeps waiting for it.
      return true;
    }
  }

  /**
   * Changes the account key and the recovery key, and ends `removedId`. Every other approved device collects the new
   * key at its next sync. The person must be shown the recovery key in the result.
   */
  removeDevice(removedId: string): Promise<RotationResult> {
    return withLock(ROTATION_LOCK, () => this.removeDeviceNow(removedId));
  }

  /** Makes sure this browser holds the account's newest key, so that what it vouches for is accepted. */
  ensureCurrent(): Promise<void> {
    return withLock(ROTATION_LOCK, () => this.ensureCurrentNow());
  }

  /** The recovery key the person has not confirmed saving, or null. A key the server no longer holds is dropped. */
  pendingRecoveryKey(): Promise<string | null> {
    return withLock(ROTATION_LOCK, async () => {
      const signed = this.signedIn();
      return signed?.session.scope === 'account' ? this.reconcileRecovery(signed) : null;
    });
  }

  /** Forgets the recovery key once the person confirmed saving it, so this browser holds none. */
  async confirmRecoveryKey(): Promise<void> {
    const signed = this.signedIn();
    if (signed) {
      const { address, accountId } = this.slot(signed);
      await deleteUnconfirmedRecovery(address, accountId);
    }
  }

  private async removeDeviceNow(removedId: string): Promise<RotationResult> {
    const first = this.signedIn();
    if (!first || !(await this.supported(first.headers.serverOrigin))) {
      throw new Error('This server cannot change the account key.');
    }
    const { signed, registered } = await this.catchUp(first, SIGN_IN_AGAIN_REMOVE_MESSAGE);
    if ((await this.reconcileRecovery(signed)) !== null) {
      throw new RecoveryNotSavedError();
    }
    return this.sendRotation(signed, registered.pair, registered.list, removedId);
  }

  private async ensureCurrentNow(): Promise<void> {
    const first = this.signedIn();
    if (!first) {
      throw new Error(SIGN_IN_AGAIN_ADD_MESSAGE);
    }
    if (!(await this.supported(first.headers.serverOrigin))) {
      return;
    }
    const { signed, registered } = await this.catchUp(first, SIGN_IN_AGAIN_ADD_MESSAGE);
    await this.requireNewestKey(signed, registered);
  }

  /**
   * Makes a new recovery key for an account that has one, so the old one stops working, or the first one for an account
   * that has none. The account key stays. Returns the code to show once. A key or an epoch that moved on another
   * device is collected and the upload tried once more.
   */
  makeRecoveryKey(): Promise<string> {
    return withLock(ROTATION_LOCK, () => this.makeRecoveryKeyNow(true));
  }

  private async makeRecoveryKeyNow(retry: boolean): Promise<string> {
    const first = this.signedIn();
    if (!first || first.session.scope !== 'account' || !(await this.supported(first.headers.serverOrigin))) {
      throw new Error(RECOVERY_UNSUPPORTED_MESSAGE);
    }
    const { signed, registered } = await this.catchUp(first, SIGN_IN_AGAIN_RECOVERY_MESSAGE);
    if ((await this.reconcileRecovery(signed)) !== null) {
      throw new RecoveryNotSavedError();
    }
    await this.requireNewestKey(signed, registered);
    try {
      return await this.uploadRecovery(signed, registered.list);
    } catch (err) {
      const moved = err instanceof ApiError && err.status === 409 && [EPOCH_MISMATCH_CODE, RECOVERY_EXISTS_CODE].includes(err.code);
      if (retry && moved) {
        return this.makeRecoveryKeyNow(false);
      }
      throw err;
    }
  }

  /**
   * Seals the held chain to a new recovery key and sends it. The key is kept in the unconfirmed slot before the call.
   * A definite refusal deletes the key. Any other failure asks the server for its recovery handle: the key stays when
   * the server holds it, and goes when the server does not. When the server cannot be asked either, the key stays for
   * the next key check.
   */
  private async uploadRecovery(signed: Signed, list: DeviceList): Promise<string> {
    const keys = signed.session.keys;
    const fresh = await this.sealNewRecovery(signed, keys, keys.chain);
    try {
      if (list.recoveryData) {
        await this.api.replaceRecovery(signed.headers, fresh.data, list.epoch);
      } else {
        await this.api.setRecovery(signed.headers, fresh.data);
      }
    } catch (err) {
      const { address, accountId } = this.slot(signed);
      if (err instanceof ApiError && DEFINITE_REFUSALS.includes(err.status)) {
        await deleteUnconfirmedRecovery(address, accountId);
        throw err;
      }
      if (!(await this.serverHolds(signed, fresh.data.handle))) {
        throw err;
      }
    }
    return fresh.code;
  }

  /**
   * Asks the server whether it holds the recovery data with this handle. Deletes the unconfirmed key when it answers
   * that it does not. Returns false, with the key kept, when it cannot be asked.
   */
  private async serverHolds(signed: Signed, handle: string): Promise<boolean> {
    let list: DeviceList;
    try {
      list = await this.api.listDevices(signed.headers);
    } catch (err) {
      console.warn('Could not tell whether the new recovery key was taken.', err);
      return false;
    }
    if (list.recoveryData?.handle === handle) {
      return true;
    }
    const { address, accountId } = this.slot(signed);
    await deleteUnconfirmedRecovery(address, accountId);
    return false;
  }

  /** Only a browser that holds the newest key has its own entry made under it, so a stale browser stops here. */
  private async requireNewestKey(
    signed: Signed,
    registered: { readonly pair: WrapKeys; readonly list: DeviceList }
  ): Promise<void> {
    if (!(await this.holdsNewestKey(signed, registered))) {
      throw new Error(CATCHING_UP_MESSAGE);
    }
  }

  private async holdsNewestKey(
    signed: Signed,
    registered: { readonly pair: WrapKeys; readonly list: DeviceList }
  ): Promise<boolean> {
    const own = registered.list.devices.find((device) => device.current);
    const thumbprint = await this.grants.deviceKeyThumbprint(signed.headers.serverOrigin);
    return entryVouchedBy(signed.session.keys, own, thumbprint, registered.pair.publicKeyBytes);
  }

  /** Settles an interrupted rotation, collects a newer key and registers this browser's wrap key. */
  private async catchUp(
    first: Signed,
    signedOutMessage: string
  ): Promise<{ readonly signed: Signed; readonly registered: { readonly pair: WrapKeys; readonly list: DeviceList } }> {
    await this.settleRotation(first);
    const settled = this.signedIn();
    if (!settled) {
      throw new Error(signedOutMessage);
    }
    await this.collectWrap(settled);
    const signed = this.signedIn();
    if (!signed) {
      throw new Error(signedOutMessage);
    }
    return { signed, registered: await this.registerWrapKey(signed) };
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

  /**
   * After a rotation this browser sent but did not see finish (the tab closed or the connection dropped): adopts the
   * saved chain when the server holds this browser's entry made under it. The saved chain stays until the passkey
   * holds it too, so the next passkey sign-in can finish the job.
   */
  private async settleRotation(signed: Signed): Promise<void> {
    const { headers, session } = signed;
    const chain = await this.collector.settleRotation(headers, session.keys);
    if (!chain) {
      return;
    }
    const accountId = session.keys.accountHeader;
    if (await this.auth.adoptKeyChain(chain)) {
      await this.collector.clearSavedRotation(headers, accountId);
      return;
    }
    await this.auth.signOut(false, false, true, true, PASSKEY_RETRY_MESSAGE);
  }

  /** Takes the wrap of a newer key that another device made for this browser, and stores it under the passkey. */
  private async collectWrap(signed: Signed): Promise<void> {
    const { headers, session } = signed;
    let collected: CollectedWrap;
    try {
      collected = await this.collector.collect(headers, session.keys);
    } catch (err) {
      if (err instanceof KeyChainGapError) {
        await this.auth.signOut(false, false, true, true, err.message);
        return;
      }
      throw err;
    }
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
    const held = keys.chain.byteLength / SEED_SIZE;
    if (held !== chainKeyCount(list.epoch)) {
      throw new Error(KEY_CHANGED_MESSAGE);
    }
    const own = list.devices.find((device) => device.current);
    if (!own) {
      throw new Error('This browser is not ready to change the key. Try again.');
    }
    // Only a device that holds the newest key chain can have set its own mac under it, so a stale browser stops here.
    const ownThumbprint = await this.grants.deviceKeyThumbprint(headers.serverOrigin);
    if (!(await entryVouchedBy(keys, own, ownThumbprint, pair.publicKeyBytes))) {
      throw new Error(KEY_CHANGED_MESSAGE);
    }
    if (own.id === removedId) {
      throw new Error('You cannot remove the browser you are using.');
    }
    if (!list.devices.some((device) => device.id === removedId)) {
      throw new Error('That device is already gone.');
    }
    if (!list.recoveryData) {
      throw new Error(RECOVERY_REQUIRED_MESSAGE);
    }
    const epoch = list.epoch + 1;
    // A full chain slides: the key after the first is dropped, and the records only it opens are written again first.
    const slides = held === MAX_KEY_CHAIN_LENGTH;
    if (slides) {
      await this.resealDroppedRecords(headers, keys);
    }
    const addedKey = randomBytes(SEED_SIZE);
    const chain = chainAfterRotation(keys.chain, addedKey);
    addedKey.fill(0);
    const next = await deriveAccountKeys(chain);
    const sender: DeviceWrapSender = {
      thumbprint: base64UrlEncode(ownThumbprint),
      wrapKey: base64UrlEncode(pair.publicKeyBytes),
      macs: await this.senderMacs(next, ownThumbprint, pair.publicKeyBytes, own),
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
    if (slides) {
      await this.resealDroppedRecords(headers, keys);
    }
    const newRecovery = await this.sealNewRecovery(signed, next, chain);
    const rotation: AccountRotation = {
      from: list.epoch,
      to: epoch,
      remove: removedId,
      authority: base64UrlEncode(await x25519PublicFromPrivate(next.authorityKey)),
      recovery: newRecovery.data,
      sender,
      wraps,
      drop: dropped.map((device) => device.id),
    };
    const passkeyUpdated = await this.sendAndAdopt(signed, rotation, chain);
    return { devicesToAddAgain: dropped.map((device) => device.name), passkeyUpdated, recoveryKey: newRecovery.code };
  }

  /**
   * Sends the rotation and adopts the new chain. The chain is kept before sending, so a tab that closes mid-call can
   * settle the rotation at its next start. When the call fails, the server is asked whether it took the rotation: if
   * it did, the answer was only lost and the rotation is settled; if it did not, the saved chain and recovery key go.
   */
  private async sendAndAdopt(signed: Signed, rotation: AccountRotation, chain: Uint8Array<ArrayBuffer>): Promise<boolean> {
    const { address, accountId } = this.slot(signed);
    try {
      await saveNextChain(address, accountId, chain);
      await this.api.rotateAccount(signed.headers, rotation);
    } catch (err) {
      await this.settleFailedRotation(signed, rotation.recovery.handle, err);
      // The server took the rotation. A browser that settled it signed out if its passkey could not hold the new key.
      return this.signedIn() !== null;
    }
    const passkeyUpdated = await this.auth.adoptKeyChain(chain);
    if (passkeyUpdated) {
      // Otherwise the chain stays, and the next sign-in with that passkey settles it.
      await deleteNextChain(address, accountId);
    }
    return passkeyUpdated;
  }

  /** Throws unless the server holds the recovery data of the rotation that failed, which only a rotation that went through leaves. */
  private async settleFailedRotation(signed: Signed, newHandle: string, failure: unknown): Promise<void> {
    let list: DeviceList;
    try {
      list = await this.api.listDevices(signed.headers);
    } catch (err) {
      // Nothing says whether the server took it, so the saved chain and recovery key stay for the next key check.
      console.warn('Could not tell whether the account key changed.', err);
      throw failure;
    }
    if (list.recoveryData?.handle !== newHandle) {
      const { address, accountId } = this.slot(signed);
      await deleteNextChain(address, accountId);
      await deleteUnconfirmedRecovery(address, accountId);
      throw failure instanceof ApiError && failure.status === 409 && failure.code === EPOCH_MISMATCH_CODE
        ? new Error(KEY_CHANGED_MESSAGE)
        : failure;
    }
    await this.settleRotation(signed);
  }

  /**
   * Keeps the new recovery key only while the server holds recovery data made from it. Returns its code, or null when
   * none waits. A key whose data the server does not hold is deleted: a rotation by another device replaced it, or
   * ours never went through, and nobody needs it.
   */
  private async reconcileRecovery(signed: Signed): Promise<string | null> {
    const { address, accountId } = this.slot(signed);
    const recoveryKey = await loadUnconfirmedRecovery(address, accountId);
    if (!recoveryKey) {
      return null;
    }
    try {
      const list = await this.api.listDevices(signed.headers);
      const held = base64UrlEncode((await deriveRecoveryKeys(recoveryKey)).handle);
      if (list.recoveryData?.handle === held) {
        return await encodeRecoveryKey(recoveryKey);
      }
      await deleteUnconfirmedRecovery(address, accountId);
      return null;
    } finally {
      recoveryKey.fill(0);
    }
  }

  private slot(signed: Signed): { readonly address: string; readonly accountId: string } {
    return { address: normalizeServerAddress(signed.headers.serverOrigin), accountId: signed.session.keys.accountHeader };
  }

  /**
   * Makes a new recovery key and the recovery data for it: `chain` sealed to its seal key, vouched for under the newest
   * data key of `vouching`. The key goes to this browser's unconfirmed slot before anything is sent. Returns the data
   * to send and the code to show once.
   */
  private async sealNewRecovery(
    signed: Signed,
    vouching: AccountKeys,
    chain: Uint8Array
  ): Promise<{ readonly data: NewRecovery; readonly code: string }> {
    const recoveryKey = randomBytes(RECOVERY_KEY_SIZE);
    try {
      const fresh = await deriveRecoveryKeys(recoveryKey);
      const mac = await recoveryMac(
        vouching.dataKey,
        vouching.accountId,
        fresh.handle,
        fresh.authorityPublic,
        fresh.sealPublic
      );
      const data: NewRecovery = {
        handle: base64UrlEncode(fresh.handle),
        key: base64UrlEncode(fresh.authorityPublic),
        sealKey: base64UrlEncode(fresh.sealPublic),
        mac: base64UrlEncode(mac),
        blob: base64UrlEncode(await sealRecoveryBlob(chain, fresh.sealPublic, fresh.handle)),
      };
      const { address, accountId } = this.slot(signed);
      try {
        await saveUnconfirmedRecovery(address, accountId, recoveryKey);
      } catch (err) {
        console.warn('Could not keep the new recovery key before sending it.', err);
        throw new Error(CANNOT_KEEP_RECOVERY_MESSAGE);
      }
      return { data, code: await encodeRecoveryKey(recoveryKey) };
    } finally {
      recoveryKey.fill(0);
    }
  }

  /** This device's mac under the data key of each key of the new chain except the newest, so a device that missed rotations can still vouch for it. */
  private async senderMacs(
    next: AccountKeys,
    thumbprint: Uint8Array,
    wrapKey: Uint8Array,
    own: DeviceEntry
  ): Promise<string[]> {
    const count = next.dataKeys.length;
    const macs: string[] = [];
    // `dataKeys` is newest first, so the data key of key `index` of the chain is at `count - 1 - index`.
    for (let index = 0; index < count - 1; index++) {
      const mac = await deviceMac(next.dataKeys[count - 1 - index], next.accountId, thumbprint, wrapKey, own.name, own.kind);
      macs.push(base64UrlEncode(mac));
    }
    return macs;
  }

  /** Writes back, under the newest data key, every record that opens only under the data key the slide is about to drop. */
  private async resealDroppedRecords(headers: AccountAuth, keys: AccountKeys): Promise<void> {
    const droppedIndex = keys.dataKeys.length - 2;
    const droppedKey = keys.dataKeys[droppedIndex];
    const others = keys.dataKeys.filter((_, index) => index !== droppedIndex);
    let after: string | undefined;
    do {
      const page = await this.api.listRecords(headers, after);
      for (const entry of page.records) {
        await this.resealRecord(headers, keys, entry, droppedKey, others);
      }
      after = page.more ? page.next : undefined;
    } while (after !== undefined);
  }

  private async resealRecord(
    headers: AccountAuth,
    keys: AccountKeys,
    entry: RecordListEntry,
    droppedKey: Uint8Array,
    others: readonly Uint8Array[]
  ): Promise<void> {
    const record = await this.api.getRecord(headers, entry.collection, entry.id);
    const salt = base64UrlDecode(record.salt);
    const ciphertext = base64UrlDecode(record.ciphertext);
    const id = hexDecode(record.id);
    if (await opensUnder(others, salt, ciphertext, keys.accountId, record.collection, id)) {
      return;
    }
    let plain: Uint8Array<ArrayBuffer>;
    try {
      plain = await openRecord(salt, ciphertext, keys.accountId, [droppedKey], record.collection, id);
    } catch {
      // It opens under no key this device holds, so there is nothing to save.
      return;
    }
    try {
      const sealed = await sealRecord(plain, keys.accountId, keys.dataKey, record.collection, id);
      await this.api.putRecord(headers, record.collection, record.id, sealed.writeSalt, sealed.ciphertext, record.position);
    } catch (err) {
      // Another device wrote the record meanwhile; the second pass looks at it again.
      if (!(err instanceof ApiError && err.status === 412)) {
        throw err;
      }
    } finally {
      plain.fill(0);
    }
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

async function opensUnder(
  dataKeys: readonly Uint8Array[],
  salt: Uint8Array,
  ciphertext: Uint8Array,
  accountId: Uint8Array,
  collection: string,
  id: Uint8Array
): Promise<boolean> {
  try {
    (await openRecord(salt, ciphertext, accountId, dataKeys, collection, id)).fill(0);
    return true;
  } catch {
    return false;
  }
}

function deviceKind(device: DeviceEntry): 'app' | 'browser' {
  return device.kind === BROWSER_KIND ? BROWSER_KIND : 'app';
}
