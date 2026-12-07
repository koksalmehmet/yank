// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { concatBytes, frame, randomBytes, readU32be, u32be, unframe, utf8Encode } from './bytes';
import { aesGcmSeal, hkdfExpand, hkdfExtract, hmacSha256, x25519PublicFromPrivate } from './primitives';
import {
  GCM_NONCE_SIZE,
  HpkeSender,
  MAX_KEY_CHAIN_LENGTH,
  PROTOCOL_VERSION,
  SEED_SIZE,
  hpkeAuthOpen,
  hpkeAuthSeal,
  isKeyChainSize,
} from './protocol';

const RECOVERY_HANDLE_SIZE = 16;
const KEY_SIZE = 32;
const EPOCH_FIELD_SIZE = 4;

/** What a recovery key opens: the handle the server files its blob under, and the keys that seal and prove it. */
export interface RecoveryKeys {
  readonly handle: Uint8Array<ArrayBuffer>;
  readonly wrapKey: Uint8Array<ArrayBuffer>;
  readonly authorityKey: Uint8Array<ArrayBuffer>;
}

/** A device's long-term key pair for receiving a new account key. */
export interface WrapKeys {
  readonly privateKey: CryptoKey;
  readonly publicKeyBytes: Uint8Array;
}

export async function deriveRecoveryKeys(recovery: Uint8Array): Promise<RecoveryKeys> {
  if (recovery.byteLength !== SEED_SIZE) {
    throw new Error('Invalid recovery key length');
  }
  const prk = await hkdfExtract(utf8Encode('yank-sync/1/recovery'), recovery);
  try {
    const [handle, wrapKey, authorityKey] = await Promise.all([
      hkdfExpand(prk, frame(utf8Encode('yank-sync/1/recovery-handle')), RECOVERY_HANDLE_SIZE),
      hkdfExpand(prk, frame(utf8Encode('yank-sync/1/recovery-wrap-key')), KEY_SIZE),
      hkdfExpand(prk, frame(utf8Encode('yank-sync/1/recovery-authority-key')), KEY_SIZE),
    ]);
    return { handle, wrapKey, authorityKey };
  } finally {
    prk.fill(0);
  }
}

export function recoveryAuthorityPublicKey(keys: RecoveryKeys): Promise<Uint8Array<ArrayBuffer>> {
  return x25519PublicFromPrivate(keys.authorityKey);
}

/** The key chain sealed under the recovery key: version byte, random nonce, ciphertext. */
export async function sealRecoveryBlob(chain: Uint8Array, keys: RecoveryKeys): Promise<Uint8Array<ArrayBuffer>> {
  if (!isKeyChainSize(chain.byteLength)) {
    throw new Error('Invalid key chain length');
  }
  const nonce = randomBytes(GCM_NONCE_SIZE);
  const aad = frame(utf8Encode('yank-sync/1/recovery-blob'), keys.handle);
  return concatBytes(new Uint8Array([PROTOCOL_VERSION]), nonce, await aesGcmSeal(keys.wrapKey, nonce, chain, aad));
}

/** The mac with which an approving device vouches for another device's wrap key. The server never holds `dataKey`. */
export function deviceMac(
  dataKey: Uint8Array,
  accountId: Uint8Array,
  thumbprint: Uint8Array,
  wrapKey: Uint8Array,
  name: string,
  kind: string
): Promise<Uint8Array<ArrayBuffer>> {
  return hmacSha256(
    dataKey,
    frame(utf8Encode('yank-sync/1/device-mac'), accountId, thumbprint, wrapKey, utf8Encode(name), utf8Encode(kind))
  );
}

function keyWrapInfo(
  accountId: Uint8Array,
  epoch: number,
  recipientPublicKey: Uint8Array,
  senderPublicKey: Uint8Array
): Uint8Array<ArrayBuffer> {
  return frame(utf8Encode('yank-sync/1/key-wrap'), accountId, u32be(epoch), recipientPublicKey, senderPublicKey);
}

/** The whole key chain of epoch `epoch`, sealed to one device by the device that rotated. Any wrap catches a device up. */
export async function sealKeyWrap(
  chain: Uint8Array,
  epoch: number,
  accountId: Uint8Array,
  recipientPublicKey: Uint8Array,
  sender: HpkeSender
): Promise<Uint8Array<ArrayBuffer>> {
  if (epoch >= MAX_KEY_CHAIN_LENGTH || chain.byteLength !== SEED_SIZE * (epoch + 1)) {
    throw new Error('Invalid key chain length');
  }
  const info = keyWrapInfo(accountId, epoch, recipientPublicKey, sender.publicKeyBytes);
  const plain = frame(u32be(epoch), chain);
  try {
    return await hpkeAuthSeal(plain, recipientPublicKey, sender, info, info);
  } finally {
    plain.fill(0);
  }
}

export async function openKeyWrap(
  wrapped: Uint8Array,
  epoch: number,
  accountId: Uint8Array,
  recipient: WrapKeys,
  senderPublicKey: Uint8Array
): Promise<Uint8Array<ArrayBuffer>> {
  if (epoch >= MAX_KEY_CHAIN_LENGTH) {
    throw new Error('Invalid key wrap');
  }
  const info = keyWrapInfo(accountId, epoch, recipient.publicKeyBytes, senderPublicKey);
  const plain = await hpkeAuthOpen(wrapped, recipient.privateKey, recipient.publicKeyBytes, senderPublicKey, info, info);
  try {
    const [number, chain] = unframe(plain, [EPOCH_FIELD_SIZE, SEED_SIZE * (epoch + 1)]);
    if (readU32be(number, 0) !== epoch) {
      throw new Error('Invalid key wrap');
    }
    return chain.slice();
  } finally {
    plain.fill(0);
  }
}
