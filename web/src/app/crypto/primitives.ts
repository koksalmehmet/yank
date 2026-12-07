// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { asUint8Array, base64UrlDecode, concatBytes, isAllZero, readU32be, toBuffer, u32be } from './bytes';

const PKCS8_X25519_PREFIX = new Uint8Array([
  0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06,
  0x03, 0x2b, 0x65, 0x6e, 0x04, 0x22, 0x04, 0x20,
]);

const PADDING_STEP = 256;
const PADDING_LINEAR_MAX = 4096;

export async function sha256(data: Uint8Array): Promise<Uint8Array<ArrayBuffer>> {
  const digest = await crypto.subtle.digest('SHA-256', toBuffer(data));
  return new Uint8Array(digest);
}

export async function hmacSha256(key: Uint8Array, data: Uint8Array): Promise<Uint8Array<ArrayBuffer>> {
  const keyBytes = key.byteLength === 0 ? new Uint8Array(32) : key;
  const cryptoKey = await crypto.subtle.importKey(
    'raw',
    toBuffer(keyBytes),
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign']
  );
  const sig = await crypto.subtle.sign('HMAC', cryptoKey, toBuffer(data));
  return new Uint8Array(sig);
}

export async function hkdfExtract(salt: Uint8Array, ikm: Uint8Array): Promise<Uint8Array<ArrayBuffer>> {
  const effectiveSalt = salt.byteLength === 0 ? new Uint8Array(32) : salt;
  return hmacSha256(effectiveSalt, ikm);
}

export async function hkdfExpand(prk: Uint8Array, info: Uint8Array, length: number): Promise<Uint8Array<ArrayBuffer>> {
  const hashLen = 32;
  const blocks = Math.ceil(length / hashLen);
  if (blocks > 255) {
    throw new Error('HKDF output length exceeded');
  }
  const out = new Uint8Array(new ArrayBuffer(blocks * hashLen));
  let previous: Uint8Array = new Uint8Array(0);
  for (let i = 1; i <= blocks; i++) {
    const input = concatBytes(previous, info, new Uint8Array([i]));
    previous = await hmacSha256(prk, input);
    out.set(previous, (i - 1) * hashLen);
  }
  return asUint8Array(out.subarray(0, length));
}

export async function hkdfDerive(
  ikm: Uint8Array,
  salt: Uint8Array,
  info: Uint8Array,
  length: number
): Promise<Uint8Array<ArrayBuffer>> {
  const baseKey = await crypto.subtle.importKey('raw', toBuffer(ikm), 'HKDF', false, ['deriveBits']);
  const bits = await crypto.subtle.deriveBits(
    {
      name: 'HKDF',
      hash: 'SHA-256',
      salt: toBuffer(salt),
      info: toBuffer(info),
    },
    baseKey,
    length * 8
  );
  return new Uint8Array(bits);
}

export async function aesGcmSeal(
  key: Uint8Array,
  nonce: Uint8Array,
  plaintext: Uint8Array,
  aad: Uint8Array
): Promise<Uint8Array<ArrayBuffer>> {
  const cryptoKey = await crypto.subtle.importKey('raw', toBuffer(key), 'AES-GCM', false, ['encrypt']);
  const sealed = await crypto.subtle.encrypt(
    {
      name: 'AES-GCM',
      iv: toBuffer(nonce),
      additionalData: toBuffer(aad),
      tagLength: 128,
    },
    cryptoKey,
    toBuffer(plaintext)
  );
  return new Uint8Array(sealed);
}

export async function aesGcmOpen(
  key: Uint8Array,
  nonce: Uint8Array,
  ciphertext: Uint8Array,
  aad: Uint8Array
): Promise<Uint8Array<ArrayBuffer>> {
  const cryptoKey = await crypto.subtle.importKey('raw', toBuffer(key), 'AES-GCM', false, ['decrypt']);
  const plain = await crypto.subtle.decrypt(
    {
      name: 'AES-GCM',
      iv: toBuffer(nonce),
      additionalData: toBuffer(aad),
      tagLength: 128,
    },
    cryptoKey,
    toBuffer(ciphertext)
  );
  return new Uint8Array(plain);
}

export interface X25519KeyPair {
  readonly privateKey: CryptoKey;
  readonly publicKey: CryptoKey;
  readonly publicKeyBytes: Uint8Array<ArrayBuffer>;
}

export async function x25519GenerateKeyPair(extractable = true): Promise<X25519KeyPair> {
  const generated = (await crypto.subtle.generateKey({ name: 'X25519' }, extractable, ['deriveBits'])) as CryptoKeyPair;
  const rawPublic = new Uint8Array(await crypto.subtle.exportKey('raw', generated.publicKey));
  return {
    privateKey: generated.privateKey,
    publicKey: generated.publicKey,
    publicKeyBytes: rawPublic,
  };
}

export async function x25519ImportPrivateKey(raw32: Uint8Array, extractable = false): Promise<CryptoKey> {
  if (raw32.byteLength !== 32) {
    throw new Error('Invalid X25519 private key length');
  }
  const pkcs8 = concatBytes(PKCS8_X25519_PREFIX, raw32);
  return crypto.subtle.importKey('pkcs8', toBuffer(pkcs8), { name: 'X25519' }, extractable, ['deriveBits']);
}

export async function x25519ImportPublicKey(raw32: Uint8Array): Promise<CryptoKey> {
  if (raw32.byteLength !== 32) {
    throw new Error('Invalid X25519 public key length');
  }
  return crypto.subtle.importKey('raw', toBuffer(raw32), { name: 'X25519' }, true, []);
}

export async function x25519PublicFromPrivate(raw32: Uint8Array): Promise<Uint8Array<ArrayBuffer>> {
  const priv = await x25519ImportPrivateKey(raw32, true);
  const jwk = await crypto.subtle.exportKey('jwk', priv);
  if (!jwk.x) {
    throw new Error('Missing X25519 public component');
  }
  const pub = base64UrlDecode(jwk.x);
  if (pub.byteLength !== 32) {
    throw new Error('Invalid X25519 public key length');
  }
  return pub;
}

export async function x25519SharedSecret(
  privateKey: CryptoKey,
  peerPublicKeyBytes: Uint8Array
): Promise<Uint8Array<ArrayBuffer>> {
  const peerKey = await x25519ImportPublicKey(peerPublicKeyBytes);
  const bits = await crypto.subtle.deriveBits({ name: 'X25519', public: peerKey }, privateKey, 256);
  const secret = new Uint8Array(bits);
  if (secret.byteLength !== 32 || isAllZero(secret)) {
    throw new Error('Invalid X25519 shared secret');
  }
  return secret;
}

export function paddedLength(jsonLen: number): number {
  const n = 4 + jsonLen;
  let step = PADDING_STEP;
  if (n > PADDING_LINEAR_MAX) {
    let k = 0;
    while (2 ** (k + 1) <= n) {
      k++;
    }
    step = 2 ** (k - 3);
  }
  return Math.ceil(n / step) * step;
}

export function padJson(jsonBytes: Uint8Array): Uint8Array<ArrayBuffer> {
  const target = paddedLength(jsonBytes.byteLength);
  const out = new Uint8Array(new ArrayBuffer(target));
  out.set(u32be(jsonBytes.byteLength), 0);
  out.set(jsonBytes, 4);
  return out;
}

export function unpadJson(padded: Uint8Array): Uint8Array<ArrayBuffer> {
  if (padded.byteLength < 4) {
    throw new Error('Invalid record padding');
  }
  const len = readU32be(padded, 0);
  if (len > padded.byteLength - 4 || paddedLength(len) !== padded.byteLength) {
    throw new Error('Invalid record padding length');
  }
  for (let i = 4 + len; i < padded.byteLength; i++) {
    if (padded[i] !== 0) {
      throw new Error('Non-zero record padding byte');
    }
  }
  return asUint8Array(padded.subarray(4, 4 + len));
}
