// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import {
  asUint8Array,
  base64UrlDecode,
  base64UrlEncode,
  concatBytes,
  equalBytes,
  frame,
  hexEncode,
  randomBytes,
  readU32be,
  readU64be,
  u16be,
  u64be,
  unframe,
  unframeAny,
  utf8Decode,
  utf8Encode,
} from './bytes';
import {
  PAIRING_2_CAPABILITY,
  bitsToDigits,
  decodePairingCode,
  encodeConfirmation,
  encodePairingCode,
  packDigits,
} from './codes';
import {
  HYBRID_CAPABILITY,
  MLKEM_CIPHERTEXT_SIZE,
  MLKEM_SEED_SIZE,
  XWING_ENCAPSULATED_SIZE,
  mlkemDecapsulate,
  mlkemPublicKey,
  mlkemWorks,
  openXWingMessage,
} from './post-quantum';
import {
  aesGcmOpen,
  aesGcmSeal,
  hkdfDerive,
  hkdfExpand,
  hkdfExtract,
  padJson,
  sha256,
  unpadJson,
  x25519GenerateKeyPair,
  x25519ImportPrivateKey,
  x25519PublicFromPrivate,
  x25519SharedSecret,
} from './primitives';

export const PROTOCOL_VERSION = 0x01;
export const LIBRARY_FORMAT = 0x02;
export const FILE_CHUNK_SIZE = 1 << 20;
export const GCM_TAG_SIZE = 16;
export const GCM_NONCE_SIZE = 12;
export const PAIRING_WINDOW_SECONDS = 600;
export const FIXED_RECORD_ID = new Uint8Array(16);
export const FIXED_RECORD_ID_HEX = '00000000000000000000000000000000';

const HPKE_PREFIX = utf8Encode('HPKE-v1');
const KEM_SUITE_ID = concatBytes(utf8Encode('KEM'), u16be(0x0020));
const HPKE_SUITE_ID = concatBytes(utf8Encode('HPKE'), u16be(0x0020), u16be(0x0001), u16be(0x0002));
const HPKE_MODE_BASE = 0x00;
const HPKE_MODE_AUTH = 0x02;

export const SEED_SIZE = 20;
export const MAX_KEY_CHAIN_LENGTH = 16;

/** A key chain is one 20-byte key for each of at most 16 epochs, the first epoch's key first. */
export function isKeyChainSize(length: number): boolean {
  return length >= SEED_SIZE && length <= SEED_SIZE * MAX_KEY_CHAIN_LENGTH && length % SEED_SIZE === 0;
}

export interface AccountKeys {
  /** Every epoch's key joined together; the account's whole secret. */
  readonly chain: Uint8Array<ArrayBuffer>;
  /** Zero until the key has been rotated. */
  readonly epoch: number;
  /** Data keys of every epoch, newest first. A record is sealed under `dataKey` and opened under any of these. */
  readonly dataKeys: readonly Uint8Array<ArrayBuffer>[];
  readonly accountId: Uint8Array<ArrayBuffer>;
  readonly accountHeader: string;
  readonly authorityKey: Uint8Array<ArrayBuffer>;
  readonly dataKey: Uint8Array<ArrayBuffer>;
  readonly pushKey: Uint8Array<ArrayBuffer>;
  readonly inboxKey: Uint8Array<ArrayBuffer>;
  readonly xwingSeed: Uint8Array<ArrayBuffer>;
}

export interface SealedRecord {
  readonly writeSalt: Uint8Array<ArrayBuffer>;
  readonly ciphertext: Uint8Array<ArrayBuffer>;
}

export interface FileDescriptor {
  readonly id: string;
  readonly key: string;
  readonly length: number;
  readonly chunks: number;
  readonly sha256: string;
}

export interface PairingRequestState {
  readonly pairingId: Uint8Array<ArrayBuffer>;
  readonly pairingIdHex: string;
  readonly message: Uint8Array<ArrayBuffer>;
  readonly requestHash: Uint8Array<ArrayBuffer>;
  readonly confirmation: string;
  readonly confirmationSpaced: string;
  readonly expires: number;
  readonly address: string;
  readonly privateKey: CryptoKey;
  readonly publicKeyBytes: Uint8Array<ArrayBuffer>;
  readonly commitment: Uint8Array<ArrayBuffer>;
  readonly capability: number;
  readonly mlkemSeed: Uint8Array<ArrayBuffer>;
  readonly mlkemPublicKey: Uint8Array<ArrayBuffer>;
  readonly requestKey: Uint8Array<ArrayBuffer>;
  readonly responseKey: Uint8Array<ArrayBuffer>;
}

export type ShareKind = 'text' | 'image' | 'tool';

export interface SharePayload {
  readonly v: 1;
  readonly kind: ShareKind;
  readonly text?: string;
  readonly name?: string;
  readonly mime?: string;
  readonly data?: string;
  readonly touches?: readonly string[];
  readonly manifest?: string;
  readonly entry?: string;
}

export interface SealedShare {
  readonly id: Uint8Array<ArrayBuffer>;
  readonly idHex: string;
  readonly key: Uint8Array<ArrayBuffer>;
  readonly keyFragment: string;
  readonly ciphertext: Uint8Array<ArrayBuffer>;
}

/** The keys of an account. Identity, push and inbox keys stay with the first key; sign-in and data keys follow the last. */
export async function deriveAccountKeys(chain: Uint8Array): Promise<AccountKeys> {
  if (!isKeyChainSize(chain.byteLength)) {
    throw new Error('Invalid seed length');
  }
  const seeds: Uint8Array<ArrayBuffer>[] = [];
  for (let offset = 0; offset < chain.byteLength; offset += SEED_SIZE) {
    seeds.push(asUint8Array(chain.slice(offset, offset + SEED_SIZE)));
  }
  const first = seeds[0];
  const last = seeds[seeds.length - 1];
  const [accountId, pushKey, inboxKey, xwingSeed, authorityKey] = await Promise.all([
    deriveFromSeed(first, 'account-id', 16),
    deriveFromSeed(first, 'push-key', 32),
    deriveFromSeed(first, 'inbox-key', 32),
    deriveFromSeed(first, 'inbox-xwing-seed', 32),
    deriveFromSeed(last, 'authority-key', 32),
  ]);
  const dataKeys = await Promise.all(seeds.map((seed) => deriveFromSeed(seed, 'data-key', 32)));
  dataKeys.reverse();
  return {
    chain: asUint8Array(chain),
    epoch: seeds.length - 1,
    dataKeys,
    accountId,
    accountHeader: hexEncode(accountId),
    authorityKey,
    dataKey: dataKeys[0],
    pushKey,
    inboxKey,
    xwingSeed,
  };
}

function deriveFromSeed(seed: Uint8Array, label: string, length: number): Promise<Uint8Array<ArrayBuffer>> {
  return hkdfDerive(seed, utf8Encode('yank-sync/1/seed'), frame(utf8Encode(`yank-sync/1/${label}`)), length);
}

export async function sealRecord(
  jsonBytes: Uint8Array,
  accountId: Uint8Array,
  dataKey: Uint8Array,
  collection: string,
  recordId: Uint8Array,
  writeSalt: Uint8Array = randomBytes(32)
): Promise<SealedRecord> {
  const info = frame(utf8Encode('yank-sync/1/record'), utf8Encode(collection), recordId);
  const aad = frame(
    utf8Encode('yank-sync/1/record-aad'),
    u64be(PROTOCOL_VERSION),
    accountId,
    utf8Encode(collection),
    recordId,
    writeSalt
  );
  const okm = await hkdfDerive(dataKey, writeSalt, info, 44);
  let padded: Uint8Array | undefined;
  try {
    padded = padJson(jsonBytes);
    const sealed = await aesGcmSeal(okm.subarray(0, 32), okm.subarray(32, 44), padded, aad);
    return {
      writeSalt: asUint8Array(writeSalt),
      ciphertext: concatBytes(new Uint8Array([PROTOCOL_VERSION]), sealed),
    };
  } finally {
    padded?.fill(0);
    okm.fill(0);
  }
}

/** Opens a record under the newest data key that fits, so records of every key epoch stay readable. */
export async function openRecord(
  writeSalt: Uint8Array,
  ciphertext: Uint8Array,
  accountId: Uint8Array,
  dataKeys: readonly Uint8Array[],
  collection: string,
  recordId: Uint8Array
): Promise<Uint8Array<ArrayBuffer>> {
  if (ciphertext.byteLength < 1 + GCM_TAG_SIZE || ciphertext[0] !== PROTOCOL_VERSION) {
    throw new Error('Invalid record version or length');
  }
  const info = frame(utf8Encode('yank-sync/1/record'), utf8Encode(collection), recordId);
  const aad = frame(
    utf8Encode('yank-sync/1/record-aad'),
    u64be(PROTOCOL_VERSION),
    accountId,
    utf8Encode(collection),
    recordId,
    writeSalt
  );
  let failure: unknown = new Error('No data key');
  for (const dataKey of dataKeys) {
    const okm = await hkdfDerive(dataKey, writeSalt, info, 44);
    try {
      const padded = await aesGcmOpen(okm.subarray(0, 32), okm.subarray(32, 44), ciphertext.subarray(1), aad);
      try {
        return unpadJson(padded);
      } finally {
        padded.fill(0);
      }
    } catch (err) {
      failure = err;
    } finally {
      okm.fill(0);
    }
  }
  throw failure;
}

export function fileChunkCount(length: number): number {
  return length === 0 ? 1 : Math.floor((length - 1) / FILE_CHUNK_SIZE) + 1;
}

export function fileChunkNonce(index: number, isFinal: boolean): Uint8Array<ArrayBuffer> {
  const nonce = new Uint8Array(new ArrayBuffer(GCM_NONCE_SIZE));
  nonce.set(u64be(index), 3);
  if (isFinal) {
    nonce[GCM_NONCE_SIZE - 1] = 1;
  }
  return nonce;
}

export async function sealFile(
  plainBytes: Uint8Array,
  fileId: Uint8Array = randomBytes(16),
  fileKey: Uint8Array = randomBytes(32)
): Promise<{ readonly storedBytes: Uint8Array<ArrayBuffer>; readonly descriptor: FileDescriptor }> {
  const chunks = fileChunkCount(plainBytes.byteLength);
  const aad = frame(utf8Encode('yank-sync/1/file-chunk'), fileId);
  const parts: Uint8Array[] = [new Uint8Array([PROTOCOL_VERSION])];
  for (let i = 0; i < chunks; i++) {
    const start = i * FILE_CHUNK_SIZE;
    const end = Math.min(start + FILE_CHUNK_SIZE, plainBytes.byteLength);
    const slice = plainBytes.subarray(start, end);
    const sealed = await aesGcmSeal(fileKey, fileChunkNonce(i, i === chunks - 1), slice, aad);
    parts.push(sealed);
  }
  const hash = await sha256(plainBytes);
  return {
    storedBytes: concatBytes(...parts),
    descriptor: {
      id: base64UrlEncode(fileId),
      key: base64UrlEncode(fileKey),
      length: plainBytes.byteLength,
      chunks,
      sha256: base64UrlEncode(hash),
    },
  };
}

export async function openFile(storedBytes: Uint8Array, descriptor: FileDescriptor): Promise<Uint8Array<ArrayBuffer>> {
  if (storedBytes.byteLength < 1 || storedBytes[0] !== PROTOCOL_VERSION) {
    throw new Error('Invalid file version');
  }
  const expectedChunks = fileChunkCount(descriptor.length);
  if (descriptor.chunks !== expectedChunks) {
    throw new Error('Invalid file chunk count');
  }
  const fileId = base64UrlDecode(descriptor.id);
  const fileKey = base64UrlDecode(descriptor.key);
  const expectedHash = base64UrlDecode(descriptor.sha256);
  if (fileId.byteLength !== 16 || fileKey.byteLength !== 32 || expectedHash.byteLength !== 32) {
    throw new Error('Invalid file descriptor');
  }
  const aad = frame(utf8Encode('yank-sync/1/file-chunk'), fileId);
  const output = new Uint8Array(new ArrayBuffer(descriptor.length));
  let readOffset = 1;
  let writeOffset = 0;
  for (let i = 0; i < descriptor.chunks; i++) {
    const plainLen = Math.min(FILE_CHUNK_SIZE, descriptor.length - writeOffset);
    const cipherLen = plainLen + GCM_TAG_SIZE;
    if (readOffset + cipherLen > storedBytes.byteLength) {
      throw new Error('Truncated encrypted file');
    }
    const chunkCipher = storedBytes.subarray(readOffset, readOffset + cipherLen);
    const chunkPlain = await aesGcmOpen(fileKey, fileChunkNonce(i, i === descriptor.chunks - 1), chunkCipher, aad);
    if (chunkPlain.byteLength !== plainLen) {
      throw new Error('Unexpected decrypted chunk size');
    }
    output.set(chunkPlain, writeOffset);
    readOffset += cipherLen;
    writeOffset += plainLen;
  }
  if (readOffset !== storedBytes.byteLength || writeOffset !== descriptor.length) {
    throw new Error('File length mismatch');
  }
  const actualHash = await sha256(output);
  if (!equalBytes(actualHash, expectedHash)) {
    throw new Error('File hash mismatch');
  }
  return output;
}

async function hpkeLabeledExtract(
  suiteId: Uint8Array,
  salt: Uint8Array,
  label: string,
  ikm: Uint8Array
): Promise<Uint8Array<ArrayBuffer>> {
  return hkdfExtract(salt, concatBytes(HPKE_PREFIX, suiteId, utf8Encode(label), ikm));
}

async function hpkeLabeledExpand(
  suiteId: Uint8Array,
  prk: Uint8Array,
  label: string,
  info: Uint8Array,
  length: number
): Promise<Uint8Array<ArrayBuffer>> {
  const labeledInfo = concatBytes(u16be(length), HPKE_PREFIX, suiteId, utf8Encode(label), info);
  return hkdfExpand(prk, labeledInfo, length);
}

async function hpkeKemExtractAndExpand(dh: Uint8Array, kemContext: Uint8Array): Promise<Uint8Array<ArrayBuffer>> {
  const eaePrk = await hpkeLabeledExtract(KEM_SUITE_ID, new Uint8Array(0), 'eae_prk', dh);
  return hpkeLabeledExpand(KEM_SUITE_ID, eaePrk, 'shared_secret', kemContext, 32);
}

async function hpkeKeySchedule(
  mode: number,
  sharedSecret: Uint8Array,
  info: Uint8Array
): Promise<{
  readonly key: Uint8Array<ArrayBuffer>;
  readonly baseNonce: Uint8Array<ArrayBuffer>;
  readonly exporterSecret: Uint8Array<ArrayBuffer>;
}> {
  const pskIdHash = await hpkeLabeledExtract(HPKE_SUITE_ID, new Uint8Array(0), 'psk_id_hash', new Uint8Array(0));
  const infoHash = await hpkeLabeledExtract(HPKE_SUITE_ID, new Uint8Array(0), 'info_hash', info);
  const context = concatBytes(new Uint8Array([mode]), pskIdHash, infoHash);
  const secret = await hpkeLabeledExtract(HPKE_SUITE_ID, sharedSecret, 'secret', new Uint8Array(0));
  const key = await hpkeLabeledExpand(HPKE_SUITE_ID, secret, 'key', context, 32);
  const baseNonce = await hpkeLabeledExpand(HPKE_SUITE_ID, secret, 'base_nonce', context, GCM_NONCE_SIZE);
  const exporterSecret = await hpkeLabeledExpand(HPKE_SUITE_ID, secret, 'exp', context, 32);
  return { key, baseNonce, exporterSecret };
}

/** The sending device's X25519 key: the private half may be non-extractable. */
export interface HpkeSender {
  readonly privateKey: CryptoKey;
  readonly publicKeyBytes: Uint8Array;
}

interface HpkeAuthEncapsulation {
  readonly enc: Uint8Array<ArrayBuffer>;
  readonly sharedSecret: Uint8Array<ArrayBuffer>;
}

async function hpkeAuthEncapsulate(
  recipientPublicKeyBytes: Uint8Array,
  sender: HpkeSender
): Promise<HpkeAuthEncapsulation> {
  const ephemeral = await x25519GenerateKeyPair();
  const dhE = await x25519SharedSecret(ephemeral.privateKey, recipientPublicKeyBytes);
  const dhS = await x25519SharedSecret(sender.privateKey, recipientPublicKeyBytes);
  const kemContext = concatBytes(ephemeral.publicKeyBytes, recipientPublicKeyBytes, sender.publicKeyBytes);
  const sharedSecret = await hpkeKemExtractAndExpand(concatBytes(dhE, dhS), kemContext);
  return { enc: ephemeral.publicKeyBytes, sharedSecret };
}

export async function hpkeAuthSeal(
  plaintext: Uint8Array,
  recipientPublicKeyBytes: Uint8Array,
  sender: HpkeSender,
  info: Uint8Array,
  aad: Uint8Array = new Uint8Array(0)
): Promise<Uint8Array<ArrayBuffer>> {
  const { enc, sharedSecret } = await hpkeAuthEncapsulate(recipientPublicKeyBytes, sender);
  const { key, baseNonce } = await hpkeKeySchedule(HPKE_MODE_AUTH, sharedSecret, info);
  const ciphertext = await aesGcmSeal(key, baseNonce, plaintext, aad);
  return concatBytes(enc, ciphertext);
}

/** The sender's side of `hpkeAuthExport`: the encapsulated key and the exported secret for one message. */
export async function hpkeAuthSenderExport(
  recipientPublicKeyBytes: Uint8Array,
  sender: HpkeSender,
  info: Uint8Array,
  exportContext: Uint8Array,
  length = 32
): Promise<{ readonly enc: Uint8Array<ArrayBuffer>; readonly exporter: Uint8Array<ArrayBuffer> }> {
  const { enc, sharedSecret } = await hpkeAuthEncapsulate(recipientPublicKeyBytes, sender);
  try {
    const schedule = await hpkeKeySchedule(HPKE_MODE_AUTH, sharedSecret, info);
    try {
      const exporter = await hpkeLabeledExpand(HPKE_SUITE_ID, schedule.exporterSecret, 'sec', exportContext, length);
      return { enc, exporter };
    } finally {
      schedule.key.fill(0);
      schedule.baseNonce.fill(0);
      schedule.exporterSecret.fill(0);
    }
  } finally {
    sharedSecret.fill(0);
  }
}

export async function hpkeAuthOpen(
  sealed: Uint8Array,
  recipientPrivateKey: CryptoKey,
  recipientPublicKeyBytes: Uint8Array,
  senderPublicKeyBytes: Uint8Array,
  info: Uint8Array,
  aad: Uint8Array = new Uint8Array(0)
): Promise<Uint8Array<ArrayBuffer>> {
  if (sealed.byteLength < 32 + GCM_TAG_SIZE) {
    throw new Error('Invalid HPKE payload length');
  }
  const enc = sealed.subarray(0, 32);
  const ciphertext = sealed.subarray(32);
  const dhE = await x25519SharedSecret(recipientPrivateKey, enc);
  let dhS: Uint8Array | undefined;
  let ikm: Uint8Array | undefined;
  let sharedSecret: Uint8Array | undefined;
  try {
    dhS = await x25519SharedSecret(recipientPrivateKey, senderPublicKeyBytes);
    ikm = concatBytes(dhE, dhS);
    const kemContext = concatBytes(enc, recipientPublicKeyBytes, senderPublicKeyBytes);
    sharedSecret = await hpkeKemExtractAndExpand(ikm, kemContext);
    const { key, baseNonce, exporterSecret } = await hpkeKeySchedule(HPKE_MODE_AUTH, sharedSecret, info);
    try {
      return await aesGcmOpen(key, baseNonce, ciphertext, aad);
    } finally {
      key.fill(0);
      baseNonce.fill(0);
      exporterSecret.fill(0);
    }
  } finally {
    sharedSecret?.fill(0);
    ikm?.fill(0);
    dhS?.fill(0);
    dhE.fill(0);
  }
}

export async function hpkeAuthExport(
  recipientPrivateKey: CryptoKey,
  recipientPublicKeyBytes: Uint8Array,
  senderPublicKeyBytes: Uint8Array,
  enc: Uint8Array,
  info: Uint8Array,
  exportContext: Uint8Array,
  length = 32
): Promise<Uint8Array<ArrayBuffer>> {
  if (enc.byteLength !== 32) {
    throw new Error('Invalid HPKE payload length');
  }
  const dhE = await x25519SharedSecret(recipientPrivateKey, enc);
  let dhS: Uint8Array<ArrayBuffer> | undefined;
  try {
    dhS = await x25519SharedSecret(recipientPrivateKey, senderPublicKeyBytes);
    const ikm = concatBytes(dhE, dhS);
    try {
      const kemContext = concatBytes(enc, recipientPublicKeyBytes, senderPublicKeyBytes);
      const sharedSecret = await hpkeKemExtractAndExpand(ikm, kemContext);
      try {
        const schedule = await hpkeKeySchedule(HPKE_MODE_AUTH, sharedSecret, info);
        try {
          return await hpkeLabeledExpand(HPKE_SUITE_ID, schedule.exporterSecret, 'sec', exportContext, length);
        } finally {
          schedule.key.fill(0);
          schedule.baseNonce.fill(0);
          schedule.exporterSecret.fill(0);
        }
      } finally {
        sharedSecret.fill(0);
      }
    } finally {
      ikm.fill(0);
    }
  } finally {
    dhE.fill(0);
    dhS?.fill(0);
  }
}

export async function hpkeBaseOpen(
  enc: Uint8Array,
  ciphertext: Uint8Array,
  recipientPrivateKeyBytes: Uint8Array,
  info: Uint8Array,
  aad: Uint8Array = new Uint8Array(0)
): Promise<Uint8Array<ArrayBuffer>> {
  const recipientPrivateKey = await x25519ImportPrivateKey(recipientPrivateKeyBytes);
  const recipientPublicKeyBytes = await x25519PublicFromPrivate(recipientPrivateKeyBytes);
  const dh = await x25519SharedSecret(recipientPrivateKey, enc);
  const kemContext = concatBytes(enc, recipientPublicKeyBytes);
  const sharedSecret = await hpkeKemExtractAndExpand(dh, kemContext);
  const { key, baseNonce } = await hpkeKeySchedule(HPKE_MODE_BASE, sharedSecret, info);
  return aesGcmOpen(key, baseNonce, ciphertext, aad);
}

/** What a seal adds to the key chain it carries: its framing, the expiry and the tag, and the encapsulated keys. */
const SEED_FRAMING_SIZE = 4 + 4 + 8 + GCM_TAG_SIZE;
const CLASSICAL_SEAL_OVERHEAD = 32 + SEED_FRAMING_SIZE;
const HYBRID_SEAL_OVERHEAD = 32 + MLKEM_CIPHERTEXT_SIZE + SEED_FRAMING_SIZE;

export async function pairingCommitment(
  senderPublicKey: Uint8Array,
  random: Uint8Array,
  capability: number
): Promise<Uint8Array<ArrayBuffer>> {
  const hash = await sha256(
    frame(utf8Encode('yank-sync/1/pairing-commit'), senderPublicKey, random, new Uint8Array([capability]))
  );
  return packDigits(bitsToDigits(hash, 20));
}

export async function derivePairingKeys(commitment: Uint8Array): Promise<{
  readonly pairingId: Uint8Array<ArrayBuffer>;
  readonly requestKey: Uint8Array<ArrayBuffer>;
  readonly responseKey: Uint8Array<ArrayBuffer>;
}> {
  const salt = utf8Encode('yank-sync/1/pairing');
  const [pairingId, requestKey, responseKey] = await Promise.all([
    hkdfDerive(commitment, salt, frame(utf8Encode('yank-sync/1/pairing-id')), 16),
    hkdfDerive(commitment, salt, frame(utf8Encode('yank-sync/1/pairing-request-key')), 32),
    hkdfDerive(commitment, salt, frame(utf8Encode('yank-sync/1/pairing-response-key')), 32),
  ]);
  return { pairingId, requestKey, responseKey };
}

async function newMlkemKeys(
  capability: number,
  overrideSeed?: Uint8Array
): Promise<{ readonly seed: Uint8Array<ArrayBuffer>; readonly publicKey: Uint8Array<ArrayBuffer> }> {
  if ((capability & HYBRID_CAPABILITY) === 0 || !(await mlkemWorks())) {
    return { seed: new Uint8Array(new ArrayBuffer(0)), publicKey: new Uint8Array(new ArrayBuffer(0)) };
  }
  const seed = new Uint8Array(new ArrayBuffer(MLKEM_SEED_SIZE));
  if (overrideSeed && overrideSeed.byteLength === MLKEM_SEED_SIZE) {
    seed.set(overrideSeed);
  } else {
    crypto.getRandomValues(seed);
  }
  try {
    return { seed, publicKey: await mlkemPublicKey(seed) };
  } catch (err) {
    seed.fill(0);
    throw err;
  }
}

export async function createPairingRequest(
  code: string,
  serverAddress: string,
  nowSeconds: number,
  overrideKeyPair?: { readonly privateKey: CryptoKey; readonly publicKeyBytes: Uint8Array<ArrayBuffer> },
  overrideNonce?: Uint8Array,
  overrideMlkemSeed?: Uint8Array
): Promise<PairingRequestState> {
  const decoded = await decodePairingCode(code);
  if (!decoded.ok) {
    throw new Error(`Invalid pairing code: ${decoded.reason}`);
  }
  const commitment = decoded.bytes;
  const capability = decoded.capability;
  const { pairingId, requestKey, responseKey } = await derivePairingKeys(commitment);
  const pair = overrideKeyPair ?? (await x25519GenerateKeyPair());
  const nonce = overrideNonce ?? randomBytes(GCM_NONCE_SIZE);
  const { seed: mlkemSeed, publicKey: mlkemPublic } = await newMlkemKeys(capability, overrideMlkemSeed);
  const hybrid = mlkemPublic.byteLength !== 0;
  const plaintext = hybrid ? frame(pair.publicKeyBytes, mlkemPublic) : pair.publicKeyBytes;
  const aadLabel = hybrid ? 'yank-sync/1/pairing-request-pq' : 'yank-sync/1/pairing-request';
  const aad = frame(utf8Encode(aadLabel), pairingId, utf8Encode(serverAddress));
  try {
    const ct = await aesGcmSeal(requestKey, nonce, plaintext, aad);
    const message = concatBytes(new Uint8Array([PROTOCOL_VERSION]), nonce, ct);
    const requestHash = await sha256(message);
    const conf = await encodeConfirmation(pairingId, serverAddress, pair.publicKeyBytes, hybrid ? mlkemPublic : undefined);
    return {
      pairingId,
      pairingIdHex: hexEncode(pairingId),
      message,
      requestHash,
      confirmation: conf.canonical,
      confirmationSpaced: conf.spaced,
      expires: nowSeconds + PAIRING_WINDOW_SECONDS,
      address: serverAddress,
      privateKey: pair.privateKey,
      publicKeyBytes: pair.publicKeyBytes,
      commitment,
      capability,
      mlkemSeed,
      mlkemPublicKey: mlkemPublic,
      requestKey,
      responseKey,
    };
  } catch (err) {
    mlkemSeed.fill(0);
    throw err;
  }
}

/**
 * Opens the seed. `trustedSender` is the existing device's key from the ack the person compared digits for; it
 * replaces the commitment check when this device made the code, because that code names this device's own key.
 */
export async function openPairingResponse(
  responseBytes: Uint8Array,
  request: PairingRequestState,
  nowSeconds: number,
  trustedSender?: Uint8Array
): Promise<Uint8Array<ArrayBuffer>> {
  const mlkemSeed = new Uint8Array(new ArrayBuffer(request.mlkemSeed.byteLength));
  mlkemSeed.set(request.mlkemSeed);
  request.mlkemSeed.fill(0);
  try {
    return await openPairingResponseWithSeed(responseBytes, request, nowSeconds, mlkemSeed, trustedSender);
  } finally {
    mlkemSeed.fill(0);
  }
}

async function openPairingResponseWithSeed(
  responseBytes: Uint8Array,
  request: PairingRequestState,
  nowSeconds: number,
  mlkemSeed: Uint8Array,
  trustedSender: Uint8Array | undefined
): Promise<Uint8Array<ArrayBuffer>> {
  if (nowSeconds >= request.expires) {
    throw new Error('Pairing expired');
  }
  if (responseBytes.byteLength < 1 + GCM_NONCE_SIZE + GCM_TAG_SIZE || responseBytes[0] !== PROTOCOL_VERSION) {
    throw new Error('Invalid pairing response');
  }
  const nonce = responseBytes.subarray(1, 1 + GCM_NONCE_SIZE);
  const ct = responseBytes.subarray(1 + GCM_NONCE_SIZE);
  const aad = frame(
    utf8Encode('yank-sync/1/pairing-response'),
    request.pairingId,
    utf8Encode(request.address),
    request.publicKeyBytes,
    request.requestHash
  );
  let payload: Uint8Array<ArrayBuffer>;
  try {
    payload = await aesGcmOpen(request.responseKey, nonce, ct, aad);
  } catch {
    throw new Error('Sender key does not match pairing code');
  }
  const hybrid = request.mlkemPublicKey.byteLength !== 0;
  let senderPublicKey: Uint8Array<ArrayBuffer>;
  let random: Uint8Array<ArrayBuffer>;
  let sealed: Uint8Array<ArrayBuffer>;
  try {
    [senderPublicKey, random, sealed] = unframeAny(payload, 3);
    if (
      senderPublicKey.byteLength !== 32 ||
      random.byteLength !== 16 ||
      !isKeyChainSize(sealed.byteLength - (hybrid ? HYBRID_SEAL_OVERHEAD : CLASSICAL_SEAL_OVERHEAD))
    ) {
      throw new Error('Invalid pairing response');
    }
  } catch {
    throw new Error('Sender key does not match pairing code');
  }
  const senderMatches = trustedSender
    ? equalBytes(senderPublicKey, trustedSender)
    : equalBytes(await pairingCommitment(senderPublicKey, random, request.capability), request.commitment);
  if (!senderMatches) {
    throw new Error('Sender key does not match pairing code');
  }
  try {
    const plaintext = hybrid
      ? await openHybridPairingSeed(sealed, senderPublicKey, request, mlkemSeed)
      : await openClassicalPairingSeed(sealed, senderPublicKey, request);
    const [seed, expiryBytes] = unframeAny(plaintext, 2);
    if (!isKeyChainSize(seed.byteLength) || expiryBytes.byteLength !== 8) {
      throw new Error('Invalid pairing response');
    }
    const offerExpiry = readU64be(expiryBytes, 0);
    if (BigInt(nowSeconds) >= offerExpiry) {
      throw new Error('Pairing offer expired');
    }
    return seed;
  } catch (err) {
    if (err instanceof Error && err.message === 'Pairing offer expired') {
      throw err;
    }
    throw new Error('Sender key does not match pairing code');
  }
}

const PAIRING_ACK_SALT = 'yank-sync/1/pairing-ack';
const MAX_HELLO_PLATFORM_BYTES = 32;
const MAX_HELLO_NAME_BYTES = 64;
const THUMBPRINT_SIZE = 32;
const WRAP_KEY_SIZE = 32;
const PAIRING_RANDOM_SIZE = 16;
const BROWSER_DIRECTION_CAPABILITY = 0x04;
const CHECK_DIGIT_COUNT = 6;
const CHECK_MODULUS = 1_000_000;

export type PairingHelloState = PairingRequestState & {
  readonly ackKey: Uint8Array<ArrayBuffer>;
  /** Which device made the code: the existing device (it shows the link) or this new device (it shows the QR code). */
  readonly codeMaker: 'host' | 'guest';
};

export interface ScanOffer {
  readonly hello: PairingHelloState;
  /** The code for `<server address>/pair#<code>`, without separators. */
  readonly code: string;
}

interface HelloParams {
  readonly commitment: Uint8Array<ArrayBuffer>;
  readonly capability: number;
  readonly codeMaker: 'host' | 'guest';
  readonly keyPair: { readonly privateKey: CryptoKey; readonly publicKeyBytes: Uint8Array<ArrayBuffer> };
  /** The seventh hello field of a code that the new device made: the random bytes its code commits to. */
  readonly random: Uint8Array<ArrayBuffer> | null;
  readonly serverAddress: string;
  readonly nowSeconds: number;
  readonly thumbprint: Uint8Array;
  readonly platform: string;
  readonly name: string;
  /** The device's long-term X25519 public key for receiving a new account key: the sixth hello field. */
  readonly wrapKey: Uint8Array;
}

export async function deriveAckKey(commitment: Uint8Array): Promise<Uint8Array<ArrayBuffer>> {
  return hkdfDerive(
    commitment,
    utf8Encode('yank-sync/1/pairing'),
    frame(utf8Encode('yank-sync/1/pairing-ack-envelope-key')),
    32
  );
}

async function sealHello(params: HelloParams): Promise<PairingHelloState> {
  const platformBytes = utf8Encode(params.platform);
  const nameBytes = utf8Encode(params.name);
  if (
    params.thumbprint.byteLength !== THUMBPRINT_SIZE ||
    params.wrapKey.byteLength !== WRAP_KEY_SIZE ||
    platformBytes.byteLength < 1 ||
    platformBytes.byteLength > MAX_HELLO_PLATFORM_BYTES ||
    nameBytes.byteLength < 1 ||
    nameBytes.byteLength > MAX_HELLO_NAME_BYTES
  ) {
    throw new Error('Invalid device description');
  }
  const { pairingId, requestKey, responseKey } = await derivePairingKeys(params.commitment);
  const ackKey = await deriveAckKey(params.commitment);
  const { seed: mlkemSeed, publicKey: mlkemPublic } = await newMlkemKeys(params.capability);
  try {
    const fields = [params.keyPair.publicKeyBytes, mlkemPublic, params.thumbprint, platformBytes, nameBytes, params.wrapKey];
    const plaintext = frame(...(params.random ? [...fields, params.random] : fields));
    const aad = frame(utf8Encode('yank-sync/1/pairing-hello'), pairingId, utf8Encode(params.serverAddress));
    const nonce = randomBytes(GCM_NONCE_SIZE);
    const message = concatBytes(new Uint8Array([PROTOCOL_VERSION]), nonce, await aesGcmSeal(requestKey, nonce, plaintext, aad));
    return {
      pairingId,
      pairingIdHex: hexEncode(pairingId),
      message,
      requestHash: await sha256(message),
      confirmation: '',
      confirmationSpaced: '',
      expires: params.nowSeconds + PAIRING_WINDOW_SECONDS,
      address: params.serverAddress,
      privateKey: params.keyPair.privateKey,
      publicKeyBytes: params.keyPair.publicKeyBytes,
      commitment: params.commitment,
      capability: params.capability,
      mlkemSeed,
      mlkemPublicKey: mlkemPublic,
      requestKey,
      responseKey,
      ackKey,
      codeMaker: params.codeMaker,
    };
  } catch (err) {
    mlkemSeed.fill(0);
    throw err;
  }
}

/** The new device joins through a link the existing device shows. */
export async function createPairingHello(
  code: string,
  serverAddress: string,
  nowSeconds: number,
  thumbprint: Uint8Array,
  platform: string,
  name: string,
  wrapKey: Uint8Array
): Promise<PairingHelloState> {
  const decoded = await decodePairingCode(code, true);
  if (!decoded.ok) {
    throw new Error(`Invalid pairing code: ${decoded.reason}`);
  }
  return sealHello({
    commitment: decoded.bytes,
    capability: decoded.capability,
    codeMaker: 'host',
    keyPair: await x25519GenerateKeyPair(),
    random: null,
    serverAddress,
    nowSeconds,
    thumbprint,
    platform,
    name,
    wrapKey,
  });
}

/** The new device makes the code, which commits to its own key, and posts its hello for an existing device to scan. */
export async function createScanOffer(
  serverAddress: string,
  nowSeconds: number,
  thumbprint: Uint8Array,
  platform: string,
  name: string,
  wrapKey: Uint8Array
): Promise<ScanOffer> {
  const capability = PAIRING_2_CAPABILITY | BROWSER_DIRECTION_CAPABILITY | ((await mlkemWorks()) ? HYBRID_CAPABILITY : 0);
  const keyPair = await x25519GenerateKeyPair();
  const random = randomBytes(PAIRING_RANDOM_SIZE);
  const commitment = await pairingCommitment(keyPair.publicKeyBytes, random, capability);
  const hello = await sealHello({
    commitment,
    capability,
    codeMaker: 'guest',
    keyPair,
    random,
    serverAddress,
    nowSeconds,
    thumbprint,
    platform,
    name,
    wrapKey,
  });
  const code = (await encodePairingCode(commitment, capability)).replace(/-/g, '');
  return { hello, code };
}

export interface PairingAck {
  readonly digits: string;
  readonly hostPublicKey: Uint8Array<ArrayBuffer>;
}

/** The six digits when the message is the existing device's answer to this hello, or null when it is not sealed under the ack key. */
export async function openPairingAck(
  messageBytes: Uint8Array,
  hello: PairingHelloState,
  nowSeconds: number
): Promise<PairingAck | null> {
  if (nowSeconds >= hello.expires) {
    throw new Error('Pairing expired');
  }
  if (messageBytes.byteLength < 1 + GCM_NONCE_SIZE + GCM_TAG_SIZE || messageBytes[0] !== PROTOCOL_VERSION) {
    return null;
  }
  const aad = frame(utf8Encode('yank-sync/1/pairing-ack'), hello.pairingId, utf8Encode(hello.address), hello.requestHash);
  let payload: Uint8Array<ArrayBuffer>;
  try {
    payload = await aesGcmOpen(
      hello.ackKey,
      messageBytes.subarray(1, 1 + GCM_NONCE_SIZE),
      messageBytes.subarray(1 + GCM_NONCE_SIZE),
      aad
    );
  } catch {
    return null;
  }
  let hostPublicKey: Uint8Array<ArrayBuffer>;
  let random: Uint8Array<ArrayBuffer>;
  let mac: Uint8Array<ArrayBuffer>;
  try {
    [hostPublicKey, random, mac] = unframe(payload, [32, 16, 32]);
  } catch {
    throw new Error('Sender key does not match pairing code');
  }
  if (hello.codeMaker === 'host') {
    const commitment = await pairingCommitment(hostPublicKey, random, hello.capability);
    if (!equalBytes(commitment, hello.commitment)) {
      throw new Error('Sender key does not match pairing code');
    }
  }
  const shared = await x25519SharedSecret(hello.privateKey, hostPublicKey);
  try {
    const transcript = pairingTranscript({
      pairingId: hello.pairingId,
      address: hello.address,
      hostPublicKey,
      guestPublicKey: hello.publicKeyBytes,
      mlkemPublicKey: hello.mlkemPublicKey,
      requestHash: hello.requestHash,
      capability: hello.capability,
    });
    const proof = await pairingProof(shared, transcript);
    if (!equalBytes(proof.mac, mac)) {
      throw new Error('Sender key does not match pairing code');
    }
    return { digits: proof.digits, hostPublicKey };
  } finally {
    shared.fill(0);
  }
}

export interface PairingTranscriptFields {
  readonly pairingId: Uint8Array;
  readonly address: string;
  readonly hostPublicKey: Uint8Array;
  readonly guestPublicKey: Uint8Array;
  readonly mlkemPublicKey: Uint8Array;
  readonly requestHash: Uint8Array;
  readonly capability: number;
}

export function pairingTranscript(fields: PairingTranscriptFields): Uint8Array<ArrayBuffer> {
  return frame(
    utf8Encode('yank-sync/1/pairing-transcript'),
    fields.pairingId,
    utf8Encode(fields.address),
    fields.hostPublicKey,
    fields.guestPublicKey,
    fields.mlkemPublicKey,
    fields.requestHash,
    new Uint8Array([fields.capability])
  );
}

/** The keyed proof the host's ack carries and the six digits both devices show, from one key exchange. */
export async function pairingProof(
  shared: Uint8Array,
  transcript: Uint8Array
): Promise<{ readonly mac: Uint8Array<ArrayBuffer>; readonly digits: string }> {
  const prk = await hkdfExtract(utf8Encode(PAIRING_ACK_SALT), shared);
  try {
    const macKey = await hkdfExpand(prk, frame(utf8Encode('yank-sync/1/pairing-ack-key'), transcript), 32);
    let mac: Uint8Array<ArrayBuffer>;
    try {
      mac = await hkdfExtract(macKey, frame(utf8Encode('yank-sync/1/pairing-ack-mac'), transcript));
    } finally {
      macKey.fill(0);
    }
    const checkBytes = await hkdfExpand(prk, frame(utf8Encode('yank-sync/1/pairing-check-digits'), transcript), 4);
    return { mac, digits: String(readU32be(checkBytes) % CHECK_MODULUS).padStart(CHECK_DIGIT_COUNT, '0') };
  } finally {
    prk.fill(0);
  }
}

async function openClassicalPairingSeed(
  sealed: Uint8Array,
  senderPublicKey: Uint8Array,
  request: PairingRequestState
): Promise<Uint8Array<ArrayBuffer>> {
  const info = frame(
    utf8Encode('yank-sync/1/pairing-seed'),
    request.pairingId,
    utf8Encode(request.address),
    request.publicKeyBytes,
    senderPublicKey,
    request.requestHash
  );
  return hpkeAuthOpen(sealed, request.privateKey, request.publicKeyBytes, senderPublicKey, info);
}

async function openHybridPairingSeed(
  sealed: Uint8Array,
  senderPublicKey: Uint8Array,
  request: PairingRequestState,
  mlkemSeed: Uint8Array
): Promise<Uint8Array<ArrayBuffer>> {
  const enc = asUint8Array(sealed.subarray(0, 32));
  const mlkemCiphertext = asUint8Array(sealed.subarray(32, 32 + MLKEM_CIPHERTEXT_SIZE));
  const seedCiphertext = asUint8Array(sealed.subarray(32 + MLKEM_CIPHERTEXT_SIZE));
  const info = frame(
    utf8Encode('yank-sync/1/pairing-pq'),
    request.pairingId,
    utf8Encode(request.address),
    request.publicKeyBytes,
    senderPublicKey,
    request.mlkemPublicKey,
    request.requestHash
  );
  const exporter = await hpkeAuthExport(
    request.privateKey,
    request.publicKeyBytes,
    senderPublicKey,
    enc,
    info,
    utf8Encode('yank-sync/1/pairing-pq')
  );
  try {
    const shared = await mlkemDecapsulate(mlkemSeed, mlkemCiphertext);
    try {
      const aad = frame(
        utf8Encode('yank-sync/1/pairing-hybrid-aad'),
        request.pairingId,
        utf8Encode(request.address),
        request.publicKeyBytes,
        senderPublicKey,
        request.mlkemPublicKey,
        mlkemCiphertext,
        enc,
        request.requestHash,
        new Uint8Array([request.capability])
      );
      const ikm = concatBytes(exporter, shared);
      let prk: Uint8Array<ArrayBuffer>;
      try {
        prk = await hkdfExtract(utf8Encode('yank-sync/1/pairing-hybrid'), ikm);
      } finally {
        ikm.fill(0);
      }
      try {
        const okm = await hkdfExpand(prk, frame(utf8Encode('yank-sync/1/pairing-seed-key')), 44);
        try {
          return await aesGcmOpen(okm.subarray(0, 32), okm.subarray(32, 44), seedCiphertext, aad);
        } finally {
          okm.fill(0);
        }
      } finally {
        prk.fill(0);
      }
    } finally {
      shared.fill(0);
    }
  } finally {
    exporter.fill(0);
  }
}

export async function sealShare(
  payload: SharePayload,
  shareId: Uint8Array = randomBytes(16),
  key: Uint8Array = randomBytes(32)
): Promise<SealedShare> {
  const zeroSalt = new Uint8Array(32);
  const info = frame(utf8Encode('yank-sync/1/share'), shareId);
  const okm = await hkdfDerive(key, zeroSalt, info, 44);
  const encKey = okm.subarray(0, 32);
  const nonce = okm.subarray(32, 44);
  const aad = frame(utf8Encode('yank-sync/1/share-aad'), u64be(PROTOCOL_VERSION), shareId);
  const jsonBytes = utf8Encode(JSON.stringify(payload));
  const padded = padJson(jsonBytes);
  const sealed = await aesGcmSeal(encKey, nonce, padded, aad);
  return {
    id: asUint8Array(shareId),
    idHex: hexEncode(shareId),
    key: asUint8Array(key),
    keyFragment: base64UrlEncode(key),
    ciphertext: concatBytes(new Uint8Array([PROTOCOL_VERSION]), sealed),
  };
}

export async function openShare(
  ciphertext: Uint8Array,
  shareId: Uint8Array,
  key: Uint8Array
): Promise<SharePayload> {
  if (ciphertext.byteLength < 1 + GCM_TAG_SIZE || ciphertext[0] !== PROTOCOL_VERSION) {
    throw new Error('Invalid share ciphertext');
  }
  const zeroSalt = new Uint8Array(32);
  const info = frame(utf8Encode('yank-sync/1/share'), shareId);
  const okm = await hkdfDerive(key, zeroSalt, info, 44);
  const encKey = okm.subarray(0, 32);
  const nonce = okm.subarray(32, 44);
  const aad = frame(utf8Encode('yank-sync/1/share-aad'), u64be(PROTOCOL_VERSION), shareId);
  const padded = await aesGcmOpen(encKey, nonce, ciphertext.subarray(1), aad);
  const jsonBytes = unpadJson(padded);
  const parsed: unknown = JSON.parse(utf8Decode(jsonBytes));
  if (typeof parsed !== 'object' || parsed === null) {
    throw new Error('Invalid share payload');
  }
  const record = parsed as Record<string, unknown>;
  const kind = record['kind'];
  if (record['v'] !== 1 || !isShareKind(kind)) {
    throw new Error('Unsupported share payload');
  }
  const payload: SharePayload = {
    v: 1,
    kind,
    text: optionalString(record['text']),
    name: optionalString(record['name']),
    mime: optionalString(record['mime']),
    data: optionalString(record['data']),
    touches: optionalStringList(record['touches']),
    manifest: optionalString(record['manifest']),
    entry: optionalString(record['entry']),
  };
  if (kind === 'tool' && (payload.name === undefined || payload.manifest === undefined || payload.entry === undefined)) {
    throw new Error('Unsupported share payload');
  }
  return payload;
}

function isShareKind(value: unknown): value is ShareKind {
  return value === 'text' || value === 'image' || value === 'tool';
}

function optionalString(value: unknown): string | undefined {
  return typeof value === 'string' ? value : undefined;
}

function optionalStringList(value: unknown): readonly string[] | undefined {
  if (value === undefined) {
    return undefined;
  }
  if (!Array.isArray(value) || value.some((item) => typeof item !== 'string')) {
    throw new Error('Unsupported share payload');
  }
  return value.filter((item): item is string => typeof item === 'string');
}

export async function sealPush(
  jsonBytes: Uint8Array,
  accountId: Uint8Array,
  deviceId: Uint8Array,
  pushKey: Uint8Array,
  salt: Uint8Array = randomBytes(32)
): Promise<Uint8Array<ArrayBuffer>> {
  const info = frame(utf8Encode('yank-sync/1/push'), deviceId);
  const okm = await hkdfDerive(pushKey, salt, info, 44);
  const key = okm.subarray(0, 32);
  const nonce = okm.subarray(32, 44);
  const aad = frame(utf8Encode('yank-sync/1/push-aad'), accountId, deviceId, salt);
  const sealed = await aesGcmSeal(key, nonce, jsonBytes, aad);
  return concatBytes(new Uint8Array([PROTOCOL_VERSION]), salt, sealed);
}

export async function openPush(
  payload: Uint8Array,
  accountId: Uint8Array,
  deviceId: Uint8Array,
  pushKey: Uint8Array
): Promise<Uint8Array<ArrayBuffer>> {
  if (payload.byteLength < 1 + 32 + GCM_TAG_SIZE || payload[0] !== PROTOCOL_VERSION) {
    throw new Error('Invalid push payload');
  }
  const salt = payload.subarray(1, 33);
  const ct = payload.subarray(33);
  const info = frame(utf8Encode('yank-sync/1/push'), deviceId);
  const okm = await hkdfDerive(pushKey, salt, info, 44);
  const key = okm.subarray(0, 32);
  const nonce = okm.subarray(32, 44);
  const aad = frame(utf8Encode('yank-sync/1/push-aad'), accountId, deviceId, salt);
  return aesGcmOpen(key, nonce, ct, aad);
}

export async function openLibraryMeta(
  writeSalt: Uint8Array,
  ciphertext: Uint8Array,
  libraryId: Uint8Array,
  epoch: number,
  key: Uint8Array
): Promise<string> {
  if (writeSalt.byteLength !== 32 || ciphertext.byteLength < 1 + GCM_TAG_SIZE || ciphertext[0] !== LIBRARY_FORMAT) {
    throw new Error('Invalid library metadata');
  }
  const info = frame(utf8Encode('yank-sync/1/library-meta'), libraryId, u64be(epoch));
  const aad = frame(
    utf8Encode('yank-sync/1/library-meta-aad'),
    u64be(LIBRARY_FORMAT),
    libraryId,
    u64be(epoch),
    writeSalt
  );
  const okm = await hkdfDerive(key, writeSalt, info, 44);
  const padded = await aesGcmOpen(okm.subarray(0, 32), okm.subarray(32, 44), ciphertext.subarray(1), aad)
    .finally(() => okm.fill(0));
  let json: Uint8Array | undefined;
  try {
    json = unpadJson(padded);
    const parsed: unknown = JSON.parse(utf8Decode(json));
    if (typeof parsed !== 'object' || parsed === null || !('v' in parsed) || parsed.v !== LIBRARY_FORMAT
      || !('name' in parsed) || typeof parsed.name !== 'string' || !parsed.name) {
      throw new Error('Invalid library metadata payload');
    }
    return parsed.name;
  } finally {
    json?.fill(0);
    padded.fill(0);
  }
}

export async function openLibrarySnippet(
  writeSalt: Uint8Array,
  ciphertext: Uint8Array,
  libraryId: Uint8Array,
  epoch: number,
  snippetId: Uint8Array,
  key: Uint8Array
): Promise<Uint8Array<ArrayBuffer>> {
  if (writeSalt.byteLength !== 32 || ciphertext.byteLength < 1 + GCM_TAG_SIZE || ciphertext[0] !== LIBRARY_FORMAT) {
    throw new Error('Invalid library snippet');
  }
  const info = frame(utf8Encode('yank-sync/1/library-snippet'), libraryId, u64be(epoch), snippetId);
  const aad = frame(
    utf8Encode('yank-sync/1/library-snippet-aad'),
    u64be(LIBRARY_FORMAT),
    libraryId,
    u64be(epoch),
    snippetId,
    writeSalt
  );
  const okm = await hkdfDerive(key, writeSalt, info, 44);
  const padded = await aesGcmOpen(okm.subarray(0, 32), okm.subarray(32, 44), ciphertext.subarray(1), aad)
    .finally(() => okm.fill(0));
  try {
    return unpadJson(padded);
  } finally {
    padded.fill(0);
  }
}

export interface OpenedInboxItem {
  readonly text: string;
  readonly title?: string;
  readonly sender?: string;
  readonly source?: string;
  readonly kind?: string;
  readonly receivedAt: number;
  readonly attachments: readonly OpenedInboxAttachment[];
}

export interface OpenedInboxAttachment {
  readonly name: string;
  readonly mime: string;
  readonly data: string;
}

export async function openInboxItem(
  enc: Uint8Array,
  ciphertext: Uint8Array,
  inboxPrivateKey: Uint8Array,
  xwingSeed: Uint8Array,
  accountId: Uint8Array,
  itemId: Uint8Array
): Promise<OpenedInboxItem> {
  let padded: Uint8Array<ArrayBuffer>;
  if (enc.byteLength === 32) {
    const info = frame(utf8Encode('yank-sync/1/inbox'), accountId, itemId);
    padded = await hpkeBaseOpen(enc, ciphertext, inboxPrivateKey, info);
  } else if (enc.byteLength === XWING_ENCAPSULATED_SIZE) {
    const info = frame(utf8Encode('yank-sync/1/inbox-pq'), accountId, itemId);
    padded = await openXWingMessage(xwingSeed, enc, ciphertext, info);
  } else {
    throw new Error('Invalid inbox item');
  }
  const json = unpadJson(padded);
  const parsed = JSON.parse(utf8Decode(json)) as {
    readonly v?: unknown;
    readonly text?: unknown;
    readonly title?: unknown;
    readonly sender?: unknown;
    readonly source?: unknown;
    readonly kind?: unknown;
    readonly receivedAt?: unknown;
    readonly attachments?: unknown;
  };
  if (parsed.v !== 1 || typeof parsed.text !== 'string' || typeof parsed.receivedAt !== 'number') {
    throw new Error('Invalid inbox item');
  }
  const attachments: OpenedInboxAttachment[] = [];
  if (parsed.attachments !== undefined) {
    if (!Array.isArray(parsed.attachments)) {
      throw new Error('Invalid inbox item');
    }
    for (const entry of parsed.attachments) {
      if (typeof entry !== 'object' || entry === null) {
        throw new Error('Invalid inbox item');
      }
      const attachment = entry as { readonly name?: unknown; readonly mime?: unknown; readonly data?: unknown };
      if (typeof attachment.name !== 'string' || typeof attachment.mime !== 'string' || typeof attachment.data !== 'string') {
        throw new Error('Invalid inbox item');
      }
      attachments.push({ name: attachment.name, mime: attachment.mime, data: attachment.data });
    }
  }
  return {
    text: parsed.text,
    title: typeof parsed.title === 'string' ? parsed.title : undefined,
    sender: typeof parsed.sender === 'string' ? parsed.sender : undefined,
    source: typeof parsed.source === 'string' ? parsed.source : undefined,
    kind: typeof parsed.kind === 'string' ? parsed.kind : undefined,
    receivedAt: parsed.receivedAt,
    attachments,
  };
}
