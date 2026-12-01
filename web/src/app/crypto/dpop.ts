// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import {
  base64UrlDecode,
  base64UrlEncode,
  frame,
  randomBytes,
  toBuffer,
  utf8Encode,
} from './bytes';
import { hkdfExpand, hkdfExtract, hmacSha256, sha256, x25519ImportPrivateKey, x25519SharedSecret } from './primitives';

const dpopHeaderLimit = 8 * 1024;
const jtiBytes = 16;

export interface DpopKey {
  readonly privateKey: CryptoKey;
  readonly x: string;
  readonly y: string;
}

export function jwkJson(x: string, y: string): string {
  return `{"crv":"P-256","kty":"EC","x":"${x}","y":"${y}"}`;
}

export async function jwkThumbprint(x: string, y: string): Promise<Uint8Array<ArrayBuffer>> {
  return sha256(utf8Encode(jwkJson(x, y)));
}

export async function accessTokenHash(accessToken: string): Promise<string> {
  if (!/^[\x21-\x7e]+$/.test(accessToken)) {
    throw new Error('Invalid access token');
  }
  return base64UrlEncode(await sha256(utf8Encode(accessToken)));
}

export async function dpopProof(
  key: DpopKey,
  method: string,
  htu: string,
  accessToken: string | null,
  nonce: string | null
): Promise<string> {
  if (!/^[A-Z]+$/.test(method)) {
    throw new Error('Invalid DPoP method');
  }
  assertJsonText(htu, 'htu');
  if (nonce !== null) {
    assertJsonText(nonce, 'nonce');
  }
  const iat = Math.floor(Date.now() / 1000);
  if (!Number.isSafeInteger(iat) || iat < 0) {
    throw new Error('Invalid DPoP time');
  }
  const jti = base64UrlEncode(randomBytes(jtiBytes));
  const header = `{"typ":"dpop+jwt","alg":"ES256","jwk":${jwkJson(key.x, key.y)}}`;
  let payload = `{"jti":"${jti}","htm":"${method}","htu":"${htu}","iat":${iat}`;
  if (accessToken !== null) {
    payload += `,"ath":"${await accessTokenHash(accessToken)}"`;
  }
  if (nonce !== null) {
    payload += `,"nonce":"${nonce}"`;
  }
  payload += '}';
  const signingInput = `${base64UrlEncode(utf8Encode(header))}.${base64UrlEncode(utf8Encode(payload))}`;
  const signature = new Uint8Array(
    await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, key.privateKey, toBuffer(utf8Encode(signingInput)))
  );
  if (signature.byteLength !== 64) {
    throw new Error('Invalid DPoP signature length');
  }
  const compact = `${signingInput}.${base64UrlEncode(signature)}`;
  if (utf8Encode(compact).byteLength > dpopHeaderLimit) {
    throw new Error('DPoP proof is too large');
  }
  return compact;
}

export async function authorityProof(
  authorityKey: Uint8Array,
  serverPublicKey: Uint8Array,
  accountId: Uint8Array,
  challengeId: Uint8Array,
  thumbprint: Uint8Array,
  serverAddress: Uint8Array
): Promise<Uint8Array<ArrayBuffer>> {
  if (
    authorityKey.byteLength !== 32 ||
    serverPublicKey.byteLength !== 32 ||
    accountId.byteLength !== 16 ||
    challengeId.byteLength !== 16 ||
    thumbprint.byteLength !== 32 ||
    serverAddress.byteLength === 0
  ) {
    throw new Error('Invalid authority proof input');
  }
  const privateKey = await x25519ImportPrivateKey(authorityKey);
  const shared = await x25519SharedSecret(privateKey, serverPublicKey);
  const prk = await hkdfExtract(utf8Encode('yank-sync/1/authority-proof'), shared);
  const proofKey = await hkdfExpand(prk, frame(utf8Encode('yank-sync/1/authority-proof-key')), 32);
  const input = frame(
    utf8Encode('yank-sync/1/authority-proof'),
    accountId,
    challengeId,
    thumbprint,
    serverAddress
  );
  return hmacSha256(proofKey, input);
}

export async function publicCoordinates(publicKey: CryptoKey): Promise<{ readonly x: string; readonly y: string }> {
  const jwk = await crypto.subtle.exportKey('jwk', publicKey);
  if (typeof jwk.x !== 'string' || typeof jwk.y !== 'string') {
    throw new Error('Missing device key coordinates');
  }
  const xBytes = base64UrlDecode(jwk.x);
  const yBytes = base64UrlDecode(jwk.y);
  if (xBytes.byteLength !== 32 || yBytes.byteLength !== 32) {
    throw new Error('Invalid device key coordinates');
  }
  return { x: base64UrlEncode(xBytes), y: base64UrlEncode(yBytes) };
}

function assertJsonText(text: string, label: string): void {
  if (text.length === 0 || !/^[\x20-\x21\x23-\x5b\x5d-\x7e]+$/.test(text)) {
    throw new Error(`Invalid DPoP ${label}`);
  }
}
