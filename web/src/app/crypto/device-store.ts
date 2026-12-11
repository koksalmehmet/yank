// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { base64UrlDecode, toBuffer, utf8Encode } from './bytes';
import type { GrantScope } from '../models/sync.models';

const dbName = 'yank-sync';
const dbVersion = 3;
const keyStore = 'keys';
const grantStore = 'grants';
const libraryCheckpointStore = 'library-checkpoints';
const pendingUploadStore = 'pending-uploads';
const sealedKeyBits = 256;
const sealedNonceBytes = 12;

export interface StoredDeviceKey {
  readonly privateKey: CryptoKey;
  readonly publicKey: CryptoKey;
}

export interface StoredGrant {
  readonly accountId: string;
  readonly accessToken: string;
  readonly refreshToken: string;
  readonly expiresAt: number;
  readonly grantId: string;
  readonly scope: GrantScope;
  readonly passkeyId: string | null;
  readonly name: string;
  readonly thumbprint: string;
}

/** What this browser last knew of the account's key chain: a fingerprint of the newest key and how many keys it held. */
export interface StoredHeldChain {
  readonly fingerprint: string;
  readonly length: number;
}

/** Secret bytes kept in the store, sealed under a key that cannot be read out. */
interface StoredSealed {
  readonly key: CryptoKey;
  readonly nonce: Uint8Array<ArrayBuffer>;
  readonly sealed: Uint8Array<ArrayBuffer>;
}

/** The file an unfinished upload reads from, and what to make of it when the upload ends. */
interface StoredPendingUpload {
  readonly source: Blob;
  readonly item: string;
}

export interface PendingUpload {
  readonly fileIdHex: string;
  readonly descriptor: Uint8Array<ArrayBuffer>;
  readonly source: Blob;
  readonly item: string;
}

export interface StoredLibraryCheckpoint {
  readonly salt: string;
  readonly ciphertext: string;
}

const tails = new Map<string, Promise<void>>();
let opening: Promise<IDBDatabase> | null = null;
let openDatabaseHandle: IDBDatabase | null = null;

export function withLock<T>(name: string, body: () => Promise<T>): Promise<T> {
  const locks = globalThis.navigator?.locks;
  if (locks) {
    return locks.request(name, () => body());
  }
  const previous = tails.get(name) ?? Promise.resolve();
  const run = previous.then(body, body);
  tails.set(
    name,
    run.then(
      () => undefined,
      () => undefined
    )
  );
  return run;
}

export async function loadDeviceKey(address: string): Promise<StoredDeviceKey | null> {
  const stored = await getRecord(keyStore, address);
  if (!isDeviceKey(stored)) {
    if (stored !== undefined) {
      await deleteRecord(keyStore, address);
    }
    return null;
  }
  return stored;
}

export async function saveDeviceKey(address: string, key: StoredDeviceKey): Promise<void> {
  await putRecord(keyStore, address, key);
}

/** The key pair that receives a new account key. It lives beside the connection key, under its own name. */
export async function loadWrapKey(address: string): Promise<StoredDeviceKey | null> {
  const name = wrapKeyName(address);
  const stored = await getRecord(keyStore, name);
  if (!isDeviceKey(stored)) {
    if (stored !== undefined) {
      await deleteRecord(keyStore, name);
    }
    return null;
  }
  return stored;
}

export async function saveWrapKey(address: string, key: StoredDeviceKey): Promise<void> {
  await putRecord(keyStore, wrapKeyName(address), key);
}

function wrapKeyName(address: string): string {
  return `wrap:${address}`;
}

export async function loadHeldChain(address: string, accountId: string): Promise<StoredHeldChain | null> {
  const name = heldChainName(address, accountId);
  const stored = await getRecord(keyStore, name);
  if (!isHeldChain(stored)) {
    if (stored !== undefined) {
      await deleteRecord(keyStore, name);
    }
    return null;
  }
  return stored;
}

export async function saveHeldChain(address: string, accountId: string, held: StoredHeldChain): Promise<void> {
  await putRecord(keyStore, heldChainName(address, accountId), held);
}

function heldChainName(address: string, accountId: string): string {
  return `held-chain:${address}:${accountId}`;
}

/** Keeps the chain of a rotation that is about to be sent, so a closed tab can settle it at the next start. */
export function saveNextChain(address: string, accountId: string, chain: Uint8Array): Promise<void> {
  return saveSealed(nextChainName(address, accountId), nextChainAad(accountId), chain);
}

/** The chain saved by `saveNextChain`, or null when none waits or it cannot be opened. */
export function loadNextChain(address: string, accountId: string): Promise<Uint8Array<ArrayBuffer> | null> {
  return loadSealed(nextChainName(address, accountId), nextChainAad(accountId));
}

export async function deleteNextChain(address: string, accountId: string): Promise<void> {
  await deleteRecord(keyStore, nextChainName(address, accountId));
}

function nextChainName(address: string, accountId: string): string {
  return `next-chain:${address}:${accountId}`;
}

function nextChainAad(accountId: string): Uint8Array<ArrayBuffer> {
  return utf8Encode(`yank-web/1/next-chain:${accountId}`);
}

/**
 * Keeps a new recovery key that the person has not confirmed saving, so the screen that shows it can come back after
 * a closed tab. It is the only place this browser holds a recovery key.
 */
export function saveUnconfirmedRecovery(address: string, accountId: string, recovery: Uint8Array): Promise<void> {
  return saveSealed(unconfirmedRecoveryName(address, accountId), unconfirmedRecoveryAad(accountId), recovery);
}

/** The recovery key saved by `saveUnconfirmedRecovery`, or null when none waits or it cannot be opened. */
export function loadUnconfirmedRecovery(address: string, accountId: string): Promise<Uint8Array<ArrayBuffer> | null> {
  return loadSealed(unconfirmedRecoveryName(address, accountId), unconfirmedRecoveryAad(accountId));
}

export async function deleteUnconfirmedRecovery(address: string, accountId: string): Promise<void> {
  await deleteRecord(keyStore, unconfirmedRecoveryName(address, accountId));
}

function unconfirmedRecoveryName(address: string, accountId: string): string {
  return `unconfirmed-recovery:${address}:${accountId}`;
}

function unconfirmedRecoveryAad(accountId: string): Uint8Array<ArrayBuffer> {
  return utf8Encode(`yank-web/1/unconfirmed-recovery:${accountId}`);
}

export async function savePendingUpload(
  address: string,
  accountId: string,
  fileIdHex: string,
  descriptor: Uint8Array,
  source: Blob,
  item: string
): Promise<void> {
  const name = pendingUploadName(address, accountId, fileIdHex);
  await saveSealed(name, pendingUploadAad(accountId, fileIdHex), descriptor);
  await putRecord(pendingUploadStore, name, { source, item });
}

/** The uploads this account left unfinished on this server, whose descriptors can still be opened. */
export async function loadPendingUploads(address: string, accountId: string): Promise<readonly PendingUpload[]> {
  const prefix = pendingUploadName(address, accountId, '');
  const db = await database();
  const tx = db.transaction(pendingUploadStore, 'readonly');
  const done = transactionDone(tx);
  const store = tx.objectStore(pendingUploadStore);
  const range = IDBKeyRange.bound(prefix, `${prefix}\uffff`);
  const [keys, values] = await Promise.all([requestResult(store.getAllKeys(range)), requestResult(store.getAll(range))]);
  await done;
  if (!Array.isArray(keys) || !Array.isArray(values)) {
    return [];
  }
  const found: PendingUpload[] = [];
  for (let index = 0; index < keys.length; index++) {
    const key: unknown = keys[index];
    const value: unknown = values[index];
    if (typeof key !== 'string') {
      continue;
    }
    const fileIdHex = key.slice(prefix.length);
    const descriptor = isPendingUpload(value) ? await loadSealed(key, pendingUploadAad(accountId, fileIdHex)) : null;
    if (descriptor === null || !isPendingUpload(value)) {
      await deletePendingUpload(address, accountId, fileIdHex);
      continue;
    }
    found.push({ fileIdHex, descriptor, source: value.source, item: value.item });
  }
  return found;
}

export async function deletePendingUpload(address: string, accountId: string, fileIdHex: string): Promise<void> {
  const name = pendingUploadName(address, accountId, fileIdHex);
  await deleteRecord(keyStore, name);
  await deleteRecord(pendingUploadStore, name);
}

function pendingUploadName(address: string, accountId: string, fileIdHex: string): string {
  return `pending-upload:${address}:${accountId}:${fileIdHex}`;
}

function pendingUploadAad(accountId: string, fileIdHex: string): Uint8Array<ArrayBuffer> {
  return utf8Encode(`yank-web/1/pending-upload:${accountId}:${fileIdHex}`);
}

async function saveSealed(name: string, aad: Uint8Array<ArrayBuffer>, plain: Uint8Array): Promise<void> {
  const key = await crypto.subtle.generateKey({ name: 'AES-GCM', length: sealedKeyBits }, false, ['encrypt', 'decrypt']);
  const nonce = crypto.getRandomValues(new Uint8Array(sealedNonceBytes));
  const sealed = await crypto.subtle.encrypt({ name: 'AES-GCM', iv: nonce, additionalData: aad }, key, toBuffer(plain));
  await putRecord(keyStore, name, { key, nonce, sealed: new Uint8Array(sealed) });
}

async function loadSealed(name: string, aad: Uint8Array<ArrayBuffer>): Promise<Uint8Array<ArrayBuffer> | null> {
  const stored = await getRecord(keyStore, name);
  if (!isSealed(stored)) {
    if (stored !== undefined) {
      await deleteRecord(keyStore, name);
    }
    return null;
  }
  try {
    const plain = await crypto.subtle.decrypt(
      { name: 'AES-GCM', iv: stored.nonce, additionalData: aad },
      stored.key,
      toBuffer(stored.sealed)
    );
    return new Uint8Array(plain);
  } catch {
    await deleteRecord(keyStore, name);
    return null;
  }
}

export async function loadGrant(address: string): Promise<StoredGrant | null> {
  const stored = await getRecord(grantStore, address);
  if (!isGrant(stored)) {
    if (stored !== undefined) {
      await deleteRecord(grantStore, address);
    }
    return null;
  }
  return stored;
}

export async function saveGrant(address: string, grant: StoredGrant): Promise<void> {
  await putRecord(grantStore, address, grant);
}

export async function deleteGrantRecord(address: string): Promise<void> {
  await deleteRecord(grantStore, address);
}

export async function loadLibraryCheckpoint(key: string): Promise<StoredLibraryCheckpoint | null> {
  return readLibraryCheckpoint(await getRecord(libraryCheckpointStore, key));
}

export async function saveLibraryCheckpoint(
  key: string, previous: StoredLibraryCheckpoint | null, checkpoint: StoredLibraryCheckpoint
): Promise<void> {
  const db = await database();
  const tx = db.transaction(libraryCheckpointStore, 'readwrite', { durability: 'strict' });
  const done = transactionDone(tx);
  const store = tx.objectStore(libraryCheckpointStore);
  try {
    const stored = readLibraryCheckpoint(await requestResult(store.get(key)));
    if (stored?.ciphertext !== previous?.ciphertext || stored?.salt !== previous?.salt) {
      throw new Error('The saved library checkpoint changed during refresh');
    }
    store.put(checkpoint, key);
    await done;
  } catch (err) {
    await done.catch(() => undefined);
    throw err;
  }
}

function readLibraryCheckpoint(value: unknown): StoredLibraryCheckpoint | null {
  if (value === undefined) {
    return null;
  }
  if (!isRecord(value) || typeof value['salt'] !== 'string' || typeof value['ciphertext'] !== 'string') {
    throw new Error('Invalid saved library checkpoint');
  }
  return { salt: value['salt'], ciphertext: value['ciphertext'] };
}

function database(): Promise<IDBDatabase> {
  if (!opening) {
    opening = openDatabase().catch((err: unknown) => {
      opening = null;
      throw err;
    });
  }
  return opening;
}

function openDatabase(): Promise<IDBDatabase> {
  if (typeof indexedDB === 'undefined') {
    return Promise.reject(new Error('This browser cannot store the sign-in key.'));
  }
  return new Promise((resolve, reject) => {
    const request = indexedDB.open(dbName, dbVersion);
    request.onupgradeneeded = () => {
      const db = request.result;
      if (!db.objectStoreNames.contains(keyStore)) {
        db.createObjectStore(keyStore);
      }
      if (!db.objectStoreNames.contains(grantStore)) {
        db.createObjectStore(grantStore);
      }
      if (!db.objectStoreNames.contains(libraryCheckpointStore)) {
        db.createObjectStore(libraryCheckpointStore);
      }
      if (!db.objectStoreNames.contains(pendingUploadStore)) {
        db.createObjectStore(pendingUploadStore);
      }
    };
    request.onsuccess = () => {
      const db = request.result;
      openDatabaseHandle = db;
      db.onclose = () => {
        if (openDatabaseHandle === db) {
          openDatabaseHandle = null;
          opening = null;
        }
      };
      db.onversionchange = () => {
        if (openDatabaseHandle === db) {
          openDatabaseHandle = null;
          opening = null;
        }
        db.close();
      };
      resolve(db);
    };
    request.onerror = () => reject(request.error ?? new Error('Could not open the sign-in store.'));
  });
}

async function getRecord(storeName: string, key: string): Promise<unknown> {
  const db = await database();
  const tx = db.transaction(storeName, 'readonly');
  const done = transactionDone(tx);
  const request = tx.objectStore(storeName).get(key);
  try {
    const result = await requestResult(request);
    await done;
    return result;
  } catch (err) {
    done.catch(() => undefined);
    throw err;
  }
}

async function putRecord(
  storeName: string,
  key: string,
  value: StoredDeviceKey | StoredGrant | StoredHeldChain | StoredSealed | StoredPendingUpload
): Promise<void> {
  const db = await database();
  const tx = db.transaction(storeName, 'readwrite');
  tx.objectStore(storeName).put(value, key);
  await transactionDone(tx);
}

async function deleteRecord(storeName: string, key: string): Promise<void> {
  const db = await database();
  const tx = db.transaction(storeName, 'readwrite');
  tx.objectStore(storeName).delete(key);
  await transactionDone(tx);
}

function requestResult(request: IDBRequest): Promise<unknown> {
  return new Promise((resolve, reject) => {
    request.onsuccess = () => resolve(request.result);
    request.onerror = () => reject(request.error ?? new Error('Could not read the sign-in store.'));
  });
}

function transactionDone(tx: IDBTransaction): Promise<void> {
  return new Promise((resolve, reject) => {
    tx.oncomplete = () => resolve();
    tx.onabort = () => reject(tx.error ?? new Error('Could not update the sign-in store.'));
    tx.onerror = () => reject(tx.error ?? new Error('Could not update the sign-in store.'));
  });
}

function isDeviceKey(value: unknown): value is StoredDeviceKey {
  if (!isRecord(value)) {
    return false;
  }
  return value['privateKey'] instanceof CryptoKey && value['publicKey'] instanceof CryptoKey;
}

function isHeldChain(value: unknown): value is StoredHeldChain {
  return (
    isRecord(value) &&
    typeof value['fingerprint'] === 'string' &&
    typeof value['length'] === 'number' &&
    Number.isInteger(value['length']) &&
    value['length'] > 0
  );
}

function isPendingUpload(value: unknown): value is StoredPendingUpload {
  return isRecord(value) && value['source'] instanceof Blob && typeof value['item'] === 'string';
}

function isSealed(value: unknown): value is StoredSealed {
  return (
    isRecord(value) &&
    value['key'] instanceof CryptoKey &&
    value['nonce'] instanceof Uint8Array &&
    value['sealed'] instanceof Uint8Array
  );
}

function isGrant(value: unknown): value is StoredGrant {
  if (!isRecord(value)) {
    return false;
  }
  const accountId = value['accountId'];
  const accessToken = value['accessToken'];
  const refreshToken = value['refreshToken'];
  const expiresAt = value['expiresAt'];
  const grantId = value['grantId'];
  const scope = value['scope'];
  const passkeyId = value['passkeyId'];
  const name = value['name'];
  const thumbprint = value['thumbprint'];
  return (
    isHexId(accountId) &&
    isRawToken(accessToken) &&
    isRawToken(refreshToken) &&
    typeof expiresAt === 'number' &&
    Number.isFinite(expiresAt) &&
    isHexId(grantId) &&
    (scope === 'account' || scope === 'session') &&
    (passkeyId === null || isHexId(passkeyId)) &&
    typeof name === 'string' &&
    validDeviceName(name) &&
    isThumbprint(thumbprint)
  );
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

function isHexId(value: unknown): value is string {
  return typeof value === 'string' && /^[0-9a-f]{32}$/.test(value);
}

function isThumbprint(value: unknown): value is string {
  return typeof value === 'string' && /^[0-9a-f]{64}$/.test(value);
}

function isRawToken(value: unknown): value is string {
  if (typeof value !== 'string') {
    return false;
  }
  try {
    return base64UrlDecode(value).byteLength === 32;
  } catch {
    return false;
  }
}

function validDeviceName(name: string): boolean {
  const bytes = new TextEncoder().encode(name);
  if (bytes.byteLength < 1 || bytes.byteLength > 64) {
    return false;
  }
  for (const byte of bytes) {
    if (byte < 0x20 || byte === 0x7f) {
      return false;
    }
  }
  return true;
}
