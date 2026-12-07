// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { asUint8Array, frame, utf8Encode } from './bytes';
import { sha256 } from './primitives';

const ALPHABET = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';
const DIGIT_MAP = new Map<string, number>(ALPHABET.split('').map((ch, idx) => [ch, idx]));

export type CodeErrorReason = 'character' | 'length' | 'check';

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

function readDigits(text: string, expectedCount: number): { readonly ok: true; readonly digits: number[] } | { readonly ok: false; readonly reason: 'character' | 'length' } {
  const digits: number[] = [];
  for (const rawCh of text.toUpperCase()) {
    if (rawCh === ' ' || rawCh === '-' || rawCh === '\n' || rawCh === '\r' || rawCh === '\t' || rawCh === '·') {
      continue;
    }
    let ch = rawCh;
    if (ch === 'O') {
      ch = '0';
    } else if (ch === 'I' || ch === 'L') {
      ch = '1';
    }
    const val = DIGIT_MAP.get(ch);
    if (val === undefined) {
      return { ok: false, reason: 'character' };
    }
    digits.push(val);
    if (digits.length > expectedCount) {
      return { ok: false, reason: 'length' };
    }
  }
  if (digits.length !== expectedCount) {
    return { ok: false, reason: 'length' };
  }
  return { ok: true, digits };
}

async function encodeCheckedCode(
  bytes: Uint8Array,
  bodyChars: number,
  checkLabel: string,
  checkChars: number,
  separator = '-'
): Promise<string> {
  const body = bitsToChars(bytes, bodyChars);
  const checkHash = await sha256(frame(utf8Encode(`yank-sync/1/${checkLabel}`), bytes));
  const check = bitsToChars(checkHash, checkChars);
  return group4(body + check, separator);
}

export const PAIRING_2_CAPABILITY = 0x02;
const MAX_CAPABILITY = 0x03;
const MAX_ENCODED_CAPABILITY = 0x07;
const PAIRING_CODE_DIGITS = 25;
const PAIRING_BODY_DIGITS = 20;
const PAIRING_CHECK_DIGITS = 4;

export type PairingCodeDecodeResult =
  | { readonly ok: true; readonly bytes: Uint8Array<ArrayBuffer>; readonly capability: number }
  | { readonly ok: false; readonly reason: CodeErrorReason };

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

export async function decodePairingCode(text: string, pairing2 = false): Promise<PairingCodeDecodeResult> {
  const parsed = readDigits(text, PAIRING_CODE_DIGITS);
  if (!parsed.ok) {
    return parsed;
  }
  const commitment = packDigits(parsed.digits.slice(0, PAIRING_BODY_DIGITS));
  const capability = parsed.digits[PAIRING_BODY_DIGITS];
  if (((capability & PAIRING_2_CAPABILITY) !== 0) !== pairing2 || capability > MAX_CAPABILITY) {
    return { ok: false, reason: 'check' };
  }
  const checkDigits = parsed.digits.slice(PAIRING_BODY_DIGITS + 1);
  const checkHash = await sha256(
    frame(utf8Encode('yank-sync/1/pairing-check'), commitment, new Uint8Array([capability]))
  );
  const expectedCheck = bitsToDigits(checkHash, PAIRING_CHECK_DIGITS);
  for (let i = 0; i < PAIRING_CHECK_DIGITS; i++) {
    if (checkDigits[i] !== expectedCheck[i]) {
      return { ok: false, reason: 'check' };
    }
  }
  return { ok: true, bytes: commitment, capability };
}

export async function encodeConfirmation(
  pairingId: Uint8Array,
  serverAddress: string,
  recipientPublicKey: Uint8Array,
  mlkemPublicKey?: Uint8Array
): Promise<{ readonly canonical: string; readonly spaced: string; readonly bits: Uint8Array<ArrayBuffer> }> {
  const hash =
    mlkemPublicKey !== undefined && mlkemPublicKey.byteLength > 0
      ? await sha256(
          frame(
            utf8Encode('yank-sync/1/pairing-confirm-pq'),
            pairingId,
            utf8Encode(serverAddress),
            recipientPublicKey,
            mlkemPublicKey
          )
        )
      : await sha256(
          frame(utf8Encode('yank-sync/1/pairing-confirm'), pairingId, utf8Encode(serverAddress), recipientPublicKey)
        );
  const bits = packDigits(bitsToDigits(hash, 12));
  const canonical = await encodeCheckedCode(bits, 12, 'confirm-check', 1, '-');
  const spaced = canonical.replace(/-/g, ' ');
  return { canonical, spaced, bits };
}
