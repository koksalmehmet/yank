// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { base64UrlDecode, concatBytes, equalBytes, frame, readU32be, u32be, unframe, utf8Encode } from './bytes';
import { hkdfExpand, hkdfExtract, hmacSha256, x25519GenerateKeyPair, x25519PublicFromPrivate } from './primitives';
import {
  AccountKeys,
  HpkeSender,
  MAX_KEY_CHAIN_LENGTH,
  SEED_SIZE,
  chainKeyCount,
  hpkeAuthOpen,
  hpkeAuthSeal,
  isKeyChainSize,
} from './protocol';

const EPOCH_FIELD_SIZE = 4;
const RECOVERY_HANDLE_SIZE = 16;
const RECOVERY_KEY_PAIR_SIZE = 32;

/** A device's long-term key pair for receiving a new account key. */
export interface WrapKeys {
  readonly privateKey: CryptoKey;
  readonly publicKeyBytes: Uint8Array;
}

/** What a recovery key stands for on the server: the handle that names the recovery data and the two public keys. */
export interface RecoveryKeys {
  readonly handle: Uint8Array<ArrayBuffer>;
  /** The key that checks the proof of a device that signs in with the recovery key. */
  readonly authorityPublic: Uint8Array<ArrayBuffer>;
  /** The key that the key chain is sealed to. */
  readonly sealPublic: Uint8Array<ArrayBuffer>;
}

export async function deriveRecoveryKeys(recovery: Uint8Array): Promise<RecoveryKeys> {
  const prk = await hkdfExtract(utf8Encode('yank-sync/1/recovery'), recovery);
  const sealPrivate = await hkdfExpand(prk, frame(utf8Encode('yank-sync/1/recovery-seal-key')), RECOVERY_KEY_PAIR_SIZE);
  const authorityPrivate = await hkdfExpand(
    prk,
    frame(utf8Encode('yank-sync/1/recovery-authority-key')),
    RECOVERY_KEY_PAIR_SIZE
  );
  try {
    return {
      handle: await hkdfExpand(prk, frame(utf8Encode('yank-sync/1/recovery-handle')), RECOVERY_HANDLE_SIZE),
      authorityPublic: await x25519PublicFromPrivate(authorityPrivate),
      sealPublic: await x25519PublicFromPrivate(sealPrivate),
    };
  } finally {
    prk.fill(0);
    sealPrivate.fill(0);
    authorityPrivate.fill(0);
  }
}

/** Vouches for the recovery data under the account's data key, so the server cannot swap in a key of its own. */
export function recoveryMac(
  dataKey: Uint8Array,
  accountId: Uint8Array,
  handle: Uint8Array,
  authorityKey: Uint8Array,
  sealKey: Uint8Array
): Promise<Uint8Array<ArrayBuffer>> {
  return hmacSha256(dataKey, frame(utf8Encode('yank-sync/1/recovery-mac'), accountId, handle, authorityKey, sealKey));
}

/** The key chain sealed to the recovery seal key: the fresh sender's public key, then the HPKE message. */
export async function sealRecoveryBlob(
  chain: Uint8Array,
  sealKey: Uint8Array,
  handle: Uint8Array
): Promise<Uint8Array<ArrayBuffer>> {
  if (!isKeyChainSize(chain.byteLength)) {
    throw new Error('Invalid key chain length');
  }
  const sender = await x25519GenerateKeyPair(false);
  const info = frame(utf8Encode('yank-sync/1/recovery-blob'), handle);
  return concatBytes(sender.publicKeyBytes, await hpkeAuthSeal(chain, sealKey, sender, info, info));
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

/**
 * Whether a device's entry carries the mac that `keys` make over it. Only a holder of the newest key chain can have
 * set that mac, so this is how a device knows it has not missed a rotation.
 */
export async function entryVouchedBy(
  keys: AccountKeys,
  entry: { readonly mac: string | null; readonly name: string; readonly kind: string } | undefined,
  thumbprint: Uint8Array,
  wrapKey: Uint8Array
): Promise<boolean> {
  if (!entry?.mac) {
    return false;
  }
  const expected = await deviceMac(keys.dataKey, keys.accountId, thumbprint, wrapKey, entry.name, entry.kind);
  return equalBytes(expected, base64UrlDecode(entry.mac));
}

/** The chain after a rotation: a full chain drops its second key, then the new key is added at the end. */
export function chainAfterRotation(held: Uint8Array, added: Uint8Array): Uint8Array<ArrayBuffer> {
  const slides = held.byteLength / SEED_SIZE === MAX_KEY_CHAIN_LENGTH;
  const kept = slides ? concatBytes(held.subarray(0, SEED_SIZE), held.subarray(2 * SEED_SIZE)) : held;
  return concatBytes(kept, added);
}

function keyWrapInfo(
  accountId: Uint8Array,
  epoch: number,
  recipientPublicKey: Uint8Array,
  senderPublicKey: Uint8Array
): Uint8Array<ArrayBuffer> {
  return frame(utf8Encode('yank-sync/1/key-wrap'), accountId, u32be(epoch), recipientPublicKey, senderPublicKey);
}

/** The key chain of epoch `epoch` (the first key and the newest 15 once it is full), sealed to one device by the device that rotated. Any wrap catches a device up. */
export async function sealKeyWrap(
  chain: Uint8Array,
  epoch: number,
  accountId: Uint8Array,
  recipientPublicKey: Uint8Array,
  sender: HpkeSender
): Promise<Uint8Array<ArrayBuffer>> {
  if (chain.byteLength !== SEED_SIZE * chainKeyCount(epoch)) {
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
  const info = keyWrapInfo(accountId, epoch, recipient.publicKeyBytes, senderPublicKey);
  const plain = await hpkeAuthOpen(wrapped, recipient.privateKey, recipient.publicKeyBytes, senderPublicKey, info, info);
  try {
    const [number, chain] = unframe(plain, [EPOCH_FIELD_SIZE, SEED_SIZE * chainKeyCount(epoch)]);
    if (readU32be(number, 0) !== epoch) {
      throw new Error('Invalid key wrap');
    }
    return chain.slice();
  } finally {
    plain.fill(0);
  }
}
