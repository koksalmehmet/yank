// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

// A copy of the smallest part of the web client's sealing code, so the extension needs no build step and no library.
// It mirrors, for the sending side only:
//   web/src/app/crypto/protocol.ts   hpkeLabeledExtract, hpkeLabeledExpand, hpkeKemExtractAndExpand, hpkeKeySchedule
//                                    (the receiving side is hpkeBaseOpen)
//   web/src/app/crypto/primitives.ts hmacSha256, hkdfExtract, hkdfExpand, aesGcmSeal, padJson, paddedLength
//   web/src/app/crypto/bytes.ts      concatBytes, u16be, u32be, frame
// The item is sealed as docs/SYNC-PROTOCOL.md section 10 and Appendix C describe a version 1 send key: HPKE base mode
// with DHKEM(X25519, HKDF-SHA256), HKDF-SHA256 and AES-256-GCM. Keep it in step with those files.
//
// This is a classic script, not a module: Firefox loads background scripts in one shared scope, and the options page
// loads it with a script tag, so its top-level names are shared and must not clash with the other files.

const sealEncoder = new TextEncoder();

const HPKE_PREFIX = sealEncoder.encode('HPKE-v1');
const KEM_ID = 0x0020;
const KDF_ID = 0x0001;
const AEAD_ID = 0x0002;
const KEM_SUITE_ID = concatBytes(sealEncoder.encode('KEM'), u16be(KEM_ID));
const HPKE_SUITE_ID = concatBytes(sealEncoder.encode('HPKE'), u16be(KEM_ID), u16be(KDF_ID), u16be(AEAD_ID));
const HPKE_MODE_BASE = 0x00;
const INBOX_LABEL = 'yank-sync/1/inbox';
const KEY_BYTES = 32;
const NONCE_BYTES = 12;
const HASH_BYTES = 32;
const PADDING_STEP = 256;
const PADDING_LINEAR_MAX = 4096;
const PADDING_SHIFT = 3;
const ID_BYTES = 16;

function concatBytes(...parts) {
  const out = new Uint8Array(parts.reduce((total, part) => total + part.byteLength, 0));
  let offset = 0;
  for (const part of parts) {
    out.set(part, offset);
    offset += part.byteLength;
  }
  return out;
}

function u16be(value) {
  const out = new Uint8Array(2);
  new DataView(out.buffer).setUint16(0, value, false);
  return out;
}

function u32be(value) {
  const out = new Uint8Array(4);
  new DataView(out.buffer).setUint32(0, value, false);
  return out;
}

function frame(...fields) {
  return concatBytes(...fields.flatMap((field) => [u32be(field.byteLength), field]));
}

function hexDecode(text) {
  if (!/^(?:[0-9a-f]{2})*$/.test(text)) {
    throw new Error('Invalid hex string');
  }
  const out = new Uint8Array(text.length / 2);
  for (let i = 0; i < out.length; i++) {
    out[i] = Number.parseInt(text.slice(i * 2, i * 2 + 2), 16);
  }
  return out;
}

function hexEncode(bytes) {
  return Array.from(bytes, (byte) => byte.toString(16).padStart(2, '0')).join('');
}

function base64UrlEncode(bytes) {
  let binary = '';
  const chunk = 0x8000;
  for (let i = 0; i < bytes.byteLength; i += chunk) {
    binary += String.fromCharCode(...bytes.subarray(i, Math.min(i + chunk, bytes.byteLength)));
  }
  return btoa(binary).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

function base64UrlDecode(text) {
  if (!/^[A-Za-z0-9_-]*$/.test(text) || text.length % 4 === 1) {
    throw new Error('Invalid base64url string');
  }
  const binary = atob(text.replace(/-/g, '+').replace(/_/g, '/') + '='.repeat((4 - (text.length % 4)) % 4));
  const out = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) {
    out[i] = binary.charCodeAt(i);
  }
  if (base64UrlEncode(out) !== text) {
    throw new Error('Non-canonical base64url string');
  }
  return out;
}

async function hmacSha256(key, data) {
  const keyBytes = key.byteLength === 0 ? new Uint8Array(HASH_BYTES) : key;
  const cryptoKey = await crypto.subtle.importKey('raw', keyBytes, { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  return new Uint8Array(await crypto.subtle.sign('HMAC', cryptoKey, data));
}

function hkdfExtract(salt, ikm) {
  return hmacSha256(salt.byteLength === 0 ? new Uint8Array(HASH_BYTES) : salt, ikm);
}

async function hkdfExpand(prk, info, length) {
  const blocks = Math.ceil(length / HASH_BYTES);
  const out = new Uint8Array(blocks * HASH_BYTES);
  let previous = new Uint8Array(0);
  for (let i = 1; i <= blocks; i++) {
    previous = await hmacSha256(prk, concatBytes(previous, info, new Uint8Array([i])));
    out.set(previous, (i - 1) * HASH_BYTES);
  }
  return out.slice(0, length);
}

function labeledExtract(suiteId, salt, label, ikm) {
  return hkdfExtract(salt, concatBytes(HPKE_PREFIX, suiteId, sealEncoder.encode(label), ikm));
}

function labeledExpand(suiteId, prk, label, info, length) {
  return hkdfExpand(prk, concatBytes(u16be(length), HPKE_PREFIX, suiteId, sealEncoder.encode(label), info), length);
}

async function keySchedule(sharedSecret, info) {
  const empty = new Uint8Array(0);
  const pskIdHash = await labeledExtract(HPKE_SUITE_ID, empty, 'psk_id_hash', empty);
  const infoHash = await labeledExtract(HPKE_SUITE_ID, empty, 'info_hash', info);
  const context = concatBytes(new Uint8Array([HPKE_MODE_BASE]), pskIdHash, infoHash);
  const secret = await labeledExtract(HPKE_SUITE_ID, sharedSecret, 'secret', empty);
  return {
    key: await labeledExpand(HPKE_SUITE_ID, secret, 'key', context, KEY_BYTES),
    baseNonce: await labeledExpand(HPKE_SUITE_ID, secret, 'base_nonce', context, NONCE_BYTES),
  };
}

function paddedLength(jsonLength) {
  const n = 4 + jsonLength;
  let step = PADDING_STEP;
  if (n > PADDING_LINEAR_MAX) {
    let k = 0;
    while (2 ** (k + 1) <= n) {
      k++;
    }
    step = 2 ** (k - PADDING_SHIFT);
  }
  return Math.ceil(n / step) * step;
}

function padJson(jsonBytes) {
  const out = new Uint8Array(paddedLength(jsonBytes.byteLength));
  out.set(u32be(jsonBytes.byteLength), 0);
  out.set(jsonBytes, 4);
  return out;
}

/** A fresh random item id: 16 bytes as 32 lowercase hex characters. */
function newItemId() {
  return hexEncode(crypto.getRandomValues(new Uint8Array(ID_BYTES)));
}

/** The size of the sealed item for a document of this many JSON bytes, before the 16-byte tag. */
function sealedSize(jsonByteLength) {
  return paddedLength(jsonByteLength);
}

/**
 * Seals one inbox document to the account's inbox public key.
 * `inboxKey` is the 32-byte X25519 public key; `accountHex` and `itemIdHex` are the 32-character hex ids.
 * Returns the encapsulated key and the ciphertext, both as bytes.
 */
async function sealInboxDocument(inboxKey, accountHex, itemIdHex, document) {
  const sender = await crypto.subtle.generateKey({ name: 'X25519' }, false, ['deriveBits']);
  const enc = new Uint8Array(await crypto.subtle.exportKey('raw', sender.publicKey));
  const recipient = await crypto.subtle.importKey('raw', inboxKey, { name: 'X25519' }, false, []);
  const dh = new Uint8Array(await crypto.subtle.deriveBits({ name: 'X25519', public: recipient }, sender.privateKey, 256));
  const eaePrk = await labeledExtract(KEM_SUITE_ID, new Uint8Array(0), 'eae_prk', dh);
  const sharedSecret = await labeledExpand(KEM_SUITE_ID, eaePrk, 'shared_secret', concatBytes(enc, inboxKey), KEY_BYTES);
  const info = frame(sealEncoder.encode(INBOX_LABEL), hexDecode(accountHex), hexDecode(itemIdHex));
  const { key, baseNonce } = await keySchedule(sharedSecret, info);
  const aesKey = await crypto.subtle.importKey('raw', key, 'AES-GCM', false, ['encrypt']);
  const padded = padJson(sealEncoder.encode(JSON.stringify(document)));
  const ciphertext = new Uint8Array(
    await crypto.subtle.encrypt({ name: 'AES-GCM', iv: baseNonce, tagLength: 128 }, aesKey, padded)
  );
  return { enc, ciphertext };
}
