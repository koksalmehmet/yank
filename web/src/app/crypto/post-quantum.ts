// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { concatBytes, equalBytes, u16be, utf8Encode } from './bytes';
import { aesGcmOpen, aesGcmSeal, hkdfExpand, hkdfExtract } from './primitives';

export const MLKEM_PUBLIC_SIZE = 1184;
export const MLKEM_CIPHERTEXT_SIZE = 1088;
export const MLKEM_SEED_SIZE = 64;
export const MLKEM_SECRET_SIZE = 2400;
export const XWING_PUBLIC_SIZE = 1216;
export const XWING_ENCAPSULATED_SIZE = 1120;
export const XWING_SEED_SIZE = 32;
export const HYBRID_CAPABILITY = 1;

const HPKE_PREFIX = utf8Encode('HPKE-v1');
const XWING_SUITE_ID = concatBytes(utf8Encode('HPKE'), u16be(0x647a), u16be(0x0001), u16be(0x0002));
const XWING_MODE_BASE = 0x00;
const GCM_NONCE_SIZE = 12;

export class InboxNeedsAnotherDeviceError extends Error {
  constructor() {
    super('Another device can import this inbox item.');
  }
}

type MlKem = typeof import('@noble/post-quantum/ml-kem.js')['ml_kem768'];
type XWingKem = typeof import('@noble/post-quantum/hybrid.js')['ml_kem768_x25519'];

interface Provider {
  readonly mlkem: MlKem;
  readonly xwing: XWingKem;
}

interface PostQuantumStatus {
  readonly mlkem: boolean;
  readonly xwing: boolean;
}

let providerPromise: Promise<Provider | null> | null = null;
let statusPromise: Promise<PostQuantumStatus> | null = null;

function detach(bytes: Uint8Array): Uint8Array<ArrayBuffer> {
  const out = new Uint8Array(new ArrayBuffer(bytes.byteLength));
  out.set(bytes);
  return out;
}

function wipe(bytes: Uint8Array, spare?: Uint8Array): void {
  if (spare && bytes.buffer === spare.buffer && bytes.byteOffset === spare.byteOffset && bytes.byteLength === spare.byteLength) {
    return;
  }
  bytes.fill(0);
}

function loadProvider(): Promise<Provider | null> {
  providerPromise ??= (async () => {
    try {
      const [ml, hybrid] = await Promise.all([
        import('@noble/post-quantum/ml-kem.js'),
        import('@noble/post-quantum/hybrid.js'),
      ]);
      return { mlkem: ml.ml_kem768, xwing: hybrid.ml_kem768_x25519 };
    } catch (err) {
      console.warn('Post-quantum cryptography is unavailable.', err);
      return null;
    }
  })();
  return providerPromise;
}

function probeMlkem(provider: Provider): boolean {
  if (
    provider.mlkem.lengths.publicKey !== MLKEM_PUBLIC_SIZE ||
    provider.mlkem.lengths.cipherText !== MLKEM_CIPHERTEXT_SIZE ||
    provider.mlkem.lengths.secretKey !== MLKEM_SECRET_SIZE ||
    provider.mlkem.lengths.seed !== MLKEM_SEED_SIZE
  ) {
    return false;
  }
  const keys = provider.mlkem.keygen();
  try {
    if (keys.publicKey.byteLength !== MLKEM_PUBLIC_SIZE || keys.secretKey.byteLength !== MLKEM_SECRET_SIZE) {
      return false;
    }
    const encapsulated = provider.mlkem.encapsulate(keys.publicKey);
    if (encapsulated.cipherText.byteLength !== MLKEM_CIPHERTEXT_SIZE || encapsulated.sharedSecret.byteLength !== 32) {
      return false;
    }
    const opened = provider.mlkem.decapsulate(encapsulated.cipherText, keys.secretKey);
    const matches = equalBytes(opened, encapsulated.sharedSecret);
    opened.fill(0);
    encapsulated.sharedSecret.fill(0);
    return matches;
  } catch {
    return false;
  } finally {
    wipe(keys.secretKey);
  }
}

async function probeXwing(provider: Provider): Promise<boolean> {
  if (
    provider.xwing.lengths.publicKey !== XWING_PUBLIC_SIZE ||
    provider.xwing.lengths.cipherText !== XWING_ENCAPSULATED_SIZE ||
    provider.xwing.lengths.secretKey !== XWING_SEED_SIZE ||
    provider.xwing.lengths.seed !== XWING_SEED_SIZE
  ) {
    return false;
  }
  const keys = provider.xwing.keygen();
  try {
    if (keys.publicKey.byteLength !== XWING_PUBLIC_SIZE || keys.secretKey.byteLength !== XWING_SEED_SIZE) {
      return false;
    }
    const encapsulated = provider.xwing.encapsulate(keys.publicKey);
    if (encapsulated.cipherText.byteLength !== XWING_ENCAPSULATED_SIZE || encapsulated.sharedSecret.byteLength !== 32) {
      return false;
    }
    const info = utf8Encode('yank-sync/1/probe');
    const message = utf8Encode('probe');
    const sealedSchedule = await xwingKeySchedule(encapsulated.sharedSecret, info);
    const sealed = await aesGcmSeal(sealedSchedule.key, sealedSchedule.baseNonce, message, new Uint8Array(0));
    const shared = provider.xwing.decapsulate(encapsulated.cipherText, keys.secretKey);
    if (!equalBytes(shared, encapsulated.sharedSecret)) {
      return false;
    }
    const openedSchedule = await xwingKeySchedule(shared, info);
    const opened = await aesGcmOpen(openedSchedule.key, openedSchedule.baseNonce, sealed, new Uint8Array(0));
    const matches = equalBytes(opened, message);
    shared.fill(0);
    encapsulated.sharedSecret.fill(0);
    sealedSchedule.key.fill(0);
    openedSchedule.key.fill(0);
    return matches;
  } catch {
    return false;
  } finally {
    wipe(keys.secretKey);
  }
}

export function postQuantumStatus(): Promise<PostQuantumStatus> {
  statusPromise ??= (async () => {
    const provider = await loadProvider();
    if (!provider) {
      return { mlkem: false, xwing: false };
    }
    let mlkem = false;
    let xwing = false;
    try {
      mlkem = probeMlkem(provider);
    } catch {
      mlkem = false;
    }
    try {
      xwing = await probeXwing(provider);
    } catch {
      xwing = false;
    }
    return { mlkem, xwing };
  })().catch((err: unknown) => {
    console.warn('Post-quantum cryptography is unavailable.', err);
    return { mlkem: false, xwing: false };
  });
  return statusPromise;
}

export async function mlkemWorks(): Promise<boolean> {
  return (await postQuantumStatus()).mlkem;
}

export async function xwingWorks(): Promise<boolean> {
  return (await postQuantumStatus()).xwing;
}

async function requireProvider(): Promise<Provider> {
  const provider = await loadProvider();
  if (!provider) {
    throw new Error('Post-quantum cryptography is unavailable.');
  }
  return provider;
}

export async function mlkemPublicKey(seed: Uint8Array): Promise<Uint8Array<ArrayBuffer>> {
  if (seed.byteLength !== MLKEM_SEED_SIZE) {
    throw new Error('Invalid ML-KEM seed length');
  }
  const { mlkem } = await requireProvider();
  const keys = mlkem.keygen(seed);
  try {
    if (keys.publicKey.byteLength !== MLKEM_PUBLIC_SIZE) {
      throw new Error('Invalid ML-KEM public key');
    }
    return detach(keys.publicKey);
  } finally {
    wipe(keys.secretKey, seed);
  }
}

export interface MlkemEncapsulation {
  readonly sharedSecret: Uint8Array<ArrayBuffer>;
  readonly ciphertext: Uint8Array<ArrayBuffer>;
}

export async function mlkemEncapsulate(publicKey: Uint8Array): Promise<MlkemEncapsulation> {
  if (publicKey.byteLength !== MLKEM_PUBLIC_SIZE) {
    throw new Error('Invalid ML-KEM public key');
  }
  const { mlkem } = await requireProvider();
  const encapsulated = mlkem.encapsulate(publicKey);
  try {
    if (encapsulated.cipherText.byteLength !== MLKEM_CIPHERTEXT_SIZE || encapsulated.sharedSecret.byteLength !== 32) {
      throw new Error('Invalid ML-KEM encapsulation');
    }
    return { sharedSecret: detach(encapsulated.sharedSecret), ciphertext: detach(encapsulated.cipherText) };
  } finally {
    encapsulated.sharedSecret.fill(0);
  }
}

export async function mlkemDecapsulate(seed: Uint8Array, ciphertext: Uint8Array): Promise<Uint8Array<ArrayBuffer>> {
  if (seed.byteLength !== MLKEM_SEED_SIZE || ciphertext.byteLength !== MLKEM_CIPHERTEXT_SIZE) {
    throw new Error('Invalid ML-KEM input');
  }
  const { mlkem } = await requireProvider();
  const keys = mlkem.keygen(seed);
  try {
    const shared = mlkem.decapsulate(ciphertext, keys.secretKey);
    try {
      if (shared.byteLength !== 32) {
        throw new Error('Invalid ML-KEM shared secret');
      }
      return detach(shared);
    } finally {
      shared.fill(0);
    }
  } finally {
    wipe(keys.secretKey, seed);
  }
}

async function xwingDecapsulate(seed: Uint8Array, ciphertext: Uint8Array): Promise<Uint8Array<ArrayBuffer>> {
  if (seed.byteLength !== XWING_SEED_SIZE || ciphertext.byteLength !== XWING_ENCAPSULATED_SIZE) {
    throw new Error('Invalid X-Wing input');
  }
  const { xwing } = await requireProvider();
  const secret = detach(seed);
  try {
    const shared = xwing.decapsulate(ciphertext, secret);
    try {
      if (shared.byteLength !== 32) {
        throw new Error('Invalid X-Wing shared secret');
      }
      return detach(shared);
    } finally {
      shared.fill(0);
    }
  } finally {
    secret.fill(0);
  }
}

async function xwingLabeledExtract(salt: Uint8Array, label: string, ikm: Uint8Array): Promise<Uint8Array<ArrayBuffer>> {
  return hkdfExtract(salt, concatBytes(HPKE_PREFIX, XWING_SUITE_ID, utf8Encode(label), ikm));
}

async function xwingLabeledExpand(prk: Uint8Array, label: string, info: Uint8Array, length: number): Promise<Uint8Array<ArrayBuffer>> {
  return hkdfExpand(prk, concatBytes(u16be(length), HPKE_PREFIX, XWING_SUITE_ID, utf8Encode(label), info), length);
}

async function xwingKeySchedule(
  sharedSecret: Uint8Array,
  info: Uint8Array
): Promise<{ readonly key: Uint8Array<ArrayBuffer>; readonly baseNonce: Uint8Array<ArrayBuffer> }> {
  const pskIdHash = await xwingLabeledExtract(new Uint8Array(0), 'psk_id_hash', new Uint8Array(0));
  const infoHash = await xwingLabeledExtract(new Uint8Array(0), 'info_hash', info);
  const context = concatBytes(new Uint8Array([XWING_MODE_BASE]), pskIdHash, infoHash);
  const secret = await xwingLabeledExtract(sharedSecret, 'secret', new Uint8Array(0));
  try {
    const key = await xwingLabeledExpand(secret, 'key', context, 32);
    const baseNonce = await xwingLabeledExpand(secret, 'base_nonce', context, GCM_NONCE_SIZE);
    return { key, baseNonce };
  } finally {
    secret.fill(0);
  }
}

export async function openXWingMessage(
  seed: Uint8Array,
  encapsulated: Uint8Array,
  ciphertext: Uint8Array,
  info: Uint8Array,
  aad: Uint8Array = new Uint8Array(0)
): Promise<Uint8Array<ArrayBuffer>> {
  if (seed.byteLength !== XWING_SEED_SIZE || encapsulated.byteLength !== XWING_ENCAPSULATED_SIZE || ciphertext.byteLength === 0) {
    throw new Error('Invalid X-Wing payload');
  }
  if (!(await xwingWorks())) {
    throw new InboxNeedsAnotherDeviceError();
  }
  const shared = await xwingDecapsulate(seed, encapsulated);
  try {
    const schedule = await xwingKeySchedule(shared, info);
    try {
      return await aesGcmOpen(schedule.key, schedule.baseNonce, ciphertext, aad);
    } finally {
      schedule.key.fill(0);
      schedule.baseNonce.fill(0);
    }
  } finally {
    shared.fill(0);
  }
}
