// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { asUint8Array, frame, utf8Encode } from './bytes';
import { sha256 } from './primitives';

const ALPHABET = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';

export function bitsToDigits(bytes: Uint8Array, count: number): number[] {
  const digits: number[] = [];
  let buffer = 0;
  let bits = 0;
  for (let i = 0; i < bytes.byteLength; i++) {
    buffer = (buffer << 8) | bytes[i];
    bits += 8;
    while (bits >= 5 && digits.length < count) {
      bits -= 5;
      digits.push((buffer >> bits) & 31);
    }
    if (digits.length === count) {
      break;
    }
  }
  return digits;
}

export function bitsToChars(bytes: Uint8Array, count: number): string {
  return bitsToDigits(bytes, count).map((d) => ALPHABET[d]).join('');
}

export function packDigits(digits: readonly number[]): Uint8Array<ArrayBuffer> {
  const out: number[] = [];
  let buffer = 0;
  let bits = 0;
  for (const digit of digits) {
    buffer = (buffer << 5) | digit;
    bits += 5;
    if (bits >= 8) {
      bits -= 8;
      out.push((buffer >> bits) & 0xff);
    }
  }
  if (bits !== 0) {
    out.push((buffer << (8 - bits)) & 0xff);
  }
  return asUint8Array(new Uint8Array(out));
}

export function group4(text: string, separator = '-'): string {
  const groups: string[] = [];
  for (let i = 0; i < text.length; i += 4) {
    groups.push(text.slice(i, i + 4));
  }
  return groups.join(separator);
}

export const PAIRING_2_CAPABILITY = 0x02;
const MAX_ENCODED_CAPABILITY = 0x07;
const PAIRING_BODY_DIGITS = 20;
const PAIRING_CHECK_DIGITS = 4;

export async function encodePairingCode(commitment: Uint8Array, capability: number): Promise<string> {
  if (commitment.byteLength !== 13) {
    throw new Error('Invalid commitment length');
  }
  if (capability < 0 || capability > MAX_ENCODED_CAPABILITY) {
    throw new Error('Invalid pairing capability');
  }
  const body = bitsToChars(commitment, PAIRING_BODY_DIGITS);
  const checkHash = await sha256(
    frame(utf8Encode('yank-sync/1/pairing-check'), commitment, new Uint8Array([capability]))
  );
  return group4(body + ALPHABET[capability] + bitsToChars(checkHash, PAIRING_CHECK_DIGITS));
}

export const RECOVERY_KEY_SIZE = 20;
const RECOVERY_BODY_DIGITS = 32;
const RECOVERY_CHECK_DIGITS = 4;

/** The recovery key as the person sees it: 32 characters of the key, then 4 check characters, in groups of four. */
export async function encodeRecoveryKey(recovery: Uint8Array): Promise<string> {
  if (recovery.byteLength !== RECOVERY_KEY_SIZE) {
    throw new Error('Invalid recovery key length');
  }
  const checkHash = await sha256(frame(utf8Encode('yank-sync/1/recovery-check'), recovery));
  return group4(bitsToChars(recovery, RECOVERY_BODY_DIGITS) + bitsToChars(checkHash, RECOVERY_CHECK_DIGITS));
}
