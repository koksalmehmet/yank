// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { base64UrlDecode } from './bytes';
import type { GrantScope } from '../models/sync.models';

const dbName = 'yank-sync';
const dbVersion = 2;
const keyStore = 'keys';
const grantStore = 'grants';
const libraryCheckpointStore = 'library-checkpoints';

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

async function putRecord(storeName: string, key: string, value: StoredDeviceKey | StoredGrant): Promise<void> {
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
