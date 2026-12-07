// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { concatBytes, frame, readU32be, u32be, unframe, utf8Encode } from './bytes';
import { hmacSha256, x25519GenerateKeyPair } from './primitives';
import {
  HpkeSender,
  MAX_KEY_CHAIN_LENGTH,
  SEED_SIZE,
  hpkeAuthOpen,
  hpkeAuthSeal,
  isKeyChainSize,
} from './protocol';

const EPOCH_FIELD_SIZE = 4;

/** A device's long-term key pair for receiving a new account key. */
export interface WrapKeys {
  readonly privateKey: CryptoKey;
  readonly publicKeyBytes: Uint8Array;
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
