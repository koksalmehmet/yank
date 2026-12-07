// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import {
  concatBytes,
  frame,
  hexEncode,
  randomBytes,
  u64be,
  unframeAny,
  utf8Decode,
  utf8Encode,
} from './bytes';
import { PAIRING_2_CAPABILITY, encodePairingCode } from './codes';
import { HYBRID_CAPABILITY, MLKEM_PUBLIC_SIZE, mlkemEncapsulate, mlkemWorks } from './post-quantum';
import {
  GCM_NONCE_SIZE,
  GCM_TAG_SIZE,
  HpkeSender,
  PAIRING_WINDOW_SECONDS,
  PROTOCOL_VERSION,
  deriveAckKey,
  derivePairingKeys,
  hpkeAuthSeal,
  hpkeAuthSenderExport,
  isKeyChainSize,
  pairingCommitment,
  pairingProof,
  pairingTranscript,
} from './protocol';
import {
  aesGcmOpen,
  aesGcmSeal,
  hkdfExpand,
  hkdfExtract,
  sha256,
  x25519GenerateKeyPair,
  x25519SharedSecret,
} from './primitives';

const KEY_SIZE = 32;
const RANDOM_SIZE = 16;
const HELLO_FIELD_COUNT = 6;
const MAX_PLATFORM_BYTES = 32;
const MAX_NAME_BYTES = 64;
const FIRST_PRINTABLE = 0x20;
const DELETE_CONTROL = 0x7f;

/** The existing device's side of pairing 2: it made the code and waits for a new device to say hello. */
export interface PairingHost {
  readonly pairingId: Uint8Array<ArrayBuffer>;
  readonly pairingIdHex: string;
  /** The code for `<server address>/pair#<code>`, without separators. */
  readonly code: string;
  readonly address: string;
  readonly capability: number;
  readonly expires: number;
  readonly publicKey: Uint8Array<ArrayBuffer>;
  readonly random: Uint8Array<ArrayBuffer>;
  readonly commitment: Uint8Array<ArrayBuffer>;
  readonly requestKey: Uint8Array<ArrayBuffer>;
  readonly responseKey: Uint8Array<ArrayBuffer>;
  readonly ackKey: Uint8Array<ArrayBuffer>;
  readonly privateKey: CryptoKey;
}

/** A new device that asked to join through the host's code. */
export interface PairingGuest {
  readonly requestHash: Uint8Array<ArrayBuffer>;
  readonly publicKey: Uint8Array<ArrayBuffer>;
  /** Empty when the guest cannot run ML-KEM. */
  readonly mlkemPublicKey: Uint8Array<ArrayBuffer>;
  readonly thumbprint: Uint8Array<ArrayBuffer>;
  /** The guest's long-term key for receiving a new account key. */
  readonly wrapKey: Uint8Array<ArrayBuffer>;
  readonly platform: string;
  readonly name: string;
}

export interface PairingAnswer {
  /** The ack to post as the first response. */
  readonly message: Uint8Array<ArrayBuffer>;
  /** The six digits both devices show. */
  readonly digits: string;
}

/** Makes a pairing 2 code that offers ML-KEM whenever this browser can run it. */
export async function createPairingHost(address: string, nowSeconds: number): Promise<PairingHost> {
  const keyPair = await x25519GenerateKeyPair();
  const random = randomBytes(RANDOM_SIZE);
  const capability = PAIRING_2_CAPABILITY | ((await mlkemWorks()) ? HYBRID_CAPABILITY : 0);
  const commitment = await pairingCommitment(keyPair.publicKeyBytes, random, capability);
  const keys = await derivePairingKeys(commitment);
  return {
    pairingId: keys.pairingId,
    pairingIdHex: hexEncode(keys.pairingId),
    code: (await encodePairingCode(commitment, capability)).replace(/-/g, ''),
    address,
    capability,
    expires: nowSeconds + PAIRING_WINDOW_SECONDS,
    publicKey: keyPair.publicKeyBytes,
    random,
    commitment,
    requestKey: keys.requestKey,
    responseKey: keys.responseKey,
    ackKey: await deriveAckKey(commitment),
    privateKey: keyPair.privateKey,
  };
}

export function wipePairingHost(host: PairingHost): void {
  host.requestKey.fill(0);
  host.responseKey.fill(0);
  host.ackKey.fill(0);
}

/** Every hello in the mailbox that was sealed under this host's code. Anything else is skipped. */
export async function openHellos(
  host: PairingHost,
  messages: readonly Uint8Array[],
  nowSeconds: number
): Promise<PairingGuest[]> {
  if (nowSeconds >= host.expires) {
    throw new Error('Pairing expired');
  }
  const guests: PairingGuest[] = [];
  const seen = new Set<string>();
  for (const message of messages) {
    const guest = await openHello(host, message);
    if (guest === null) {
      continue;
    }
    const key = hexEncode(guest.requestHash);
    if (!seen.has(key)) {
      seen.add(key);
      guests.push(guest);
    }
  }
  return guests;
}

async function openHello(host: PairingHost, message: Uint8Array): Promise<PairingGuest | null> {
  if (message.byteLength < 1 + GCM_NONCE_SIZE + GCM_TAG_SIZE || message[0] !== PROTOCOL_VERSION) {
    return null;
  }
  const aad = frame(utf8Encode('yank-sync/1/pairing-hello'), host.pairingId, utf8Encode(host.address));
  let plaintext: Uint8Array<ArrayBuffer>;
  try {
    plaintext = await aesGcmOpen(
      host.requestKey,
      message.subarray(1, 1 + GCM_NONCE_SIZE),
      message.subarray(1 + GCM_NONCE_SIZE),
      aad
    );
  } catch {
    return null;
  }
  let publicKey: Uint8Array<ArrayBuffer>;
  let mlkemPublicKey: Uint8Array<ArrayBuffer>;
  let thumbprint: Uint8Array<ArrayBuffer>;
  let platformBytes: Uint8Array<ArrayBuffer>;
  let nameBytes: Uint8Array<ArrayBuffer>;
  let wrapKey: Uint8Array<ArrayBuffer>;
  try {
    [publicKey, mlkemPublicKey, thumbprint, platformBytes, nameBytes, wrapKey] = unframeAny(plaintext, HELLO_FIELD_COUNT);
  } catch {
    return null;
  }
  if (
    publicKey.byteLength !== KEY_SIZE ||
    thumbprint.byteLength !== KEY_SIZE ||
    wrapKey.byteLength !== KEY_SIZE ||
    !validMlkemKey(host, mlkemPublicKey) ||
    platformBytes.byteLength < 1 ||
    platformBytes.byteLength > MAX_PLATFORM_BYTES ||
    nameBytes.byteLength < 1 ||
    nameBytes.byteLength > MAX_NAME_BYTES
  ) {
    return null;
  }
  let platform: string;
  let name: string;
  try {
    platform = utf8Decode(platformBytes);
    name = utf8Decode(nameBytes);
  } catch {
    return null;
  }
  if (![...name].every((char) => isPrintable(char.codePointAt(0) ?? 0))) {
    return null;
  }
  return { requestHash: await sha256(message), publicKey, mlkemPublicKey, thumbprint, wrapKey, platform, name };
}

function hostSender(host: PairingHost): HpkeSender {
  return { privateKey: host.privateKey, publicKeyBytes: host.publicKey };
}

function validMlkemKey(host: PairingHost, key: Uint8Array): boolean {
  return key.byteLength === 0 || (key.byteLength === MLKEM_PUBLIC_SIZE && (host.capability & HYBRID_CAPABILITY) !== 0);
}

function isPrintable(codePoint: number): boolean {
  return codePoint >= FIRST_PRINTABLE && codePoint !== DELETE_CONTROL;
}

/** The host's answer to the one hello the person picked, with the six digits it shows. */
export async function makePairingAck(host: PairingHost, guest: PairingGuest, nowSeconds: number): Promise<PairingAnswer> {
  if (nowSeconds >= host.expires) {
    throw new Error('Pairing expired');
  }
  const shared = await x25519SharedSecret(host.privateKey, guest.publicKey);
  try {
    const transcript = pairingTranscript({
      pairingId: host.pairingId,
      address: host.address,
      hostPublicKey: host.publicKey,
      guestPublicKey: guest.publicKey,
      mlkemPublicKey: guest.mlkemPublicKey,
      requestHash: guest.requestHash,
      capability: host.capability,
    });
    const proof = await pairingProof(shared, transcript);
    const aad = frame(
      utf8Encode('yank-sync/1/pairing-ack'),
      host.pairingId,
      utf8Encode(host.address),
      guest.requestHash
    );
    const message = await sealEnvelope(host.ackKey, frame(host.publicKey, host.random, proof.mac), aad);
    return { message, digits: proof.digits };
  } finally {
    shared.fill(0);
  }
}

/** The seed response, sent only after the person confirmed the digits. */
export async function makeSeedResponse(
  host: PairingHost,
  guest: PairingGuest,
  seed: Uint8Array,
  nowSeconds: number
): Promise<Uint8Array<ArrayBuffer>> {
  if (nowSeconds >= host.expires) {
    throw new Error('Pairing expired');
  }
  if (!isKeyChainSize(seed.byteLength)) {
    throw new Error('Invalid seed length');
  }
  const plaintext = frame(seed, u64be(host.expires));
  const sealed =
    guest.mlkemPublicKey.byteLength === 0
      ? await sealClassicalSeed(host, guest, plaintext)
      : await sealHybridSeed(host, guest, plaintext);
  const aad = frame(
    utf8Encode('yank-sync/1/pairing-response'),
    host.pairingId,
    utf8Encode(host.address),
    guest.publicKey,
    guest.requestHash
  );
  return sealEnvelope(host.responseKey, frame(host.publicKey, host.random, sealed), aad);
}

async function sealClassicalSeed(
  host: PairingHost,
  guest: PairingGuest,
  plaintext: Uint8Array
): Promise<Uint8Array<ArrayBuffer>> {
  const info = frame(
    utf8Encode('yank-sync/1/pairing-seed'),
    host.pairingId,
    utf8Encode(host.address),
    guest.publicKey,
    host.publicKey,
    guest.requestHash
  );
  return hpkeAuthSeal(plaintext, guest.publicKey, hostSender(host), info);
}

/** HPKE authenticated export and an ML-KEM secret together key the seed, so neither alone opens it. */
async function sealHybridSeed(
  host: PairingHost,
  guest: PairingGuest,
  plaintext: Uint8Array
): Promise<Uint8Array<ArrayBuffer>> {
  const label = utf8Encode('yank-sync/1/pairing-pq');
  const info = frame(
    label,
    host.pairingId,
    utf8Encode(host.address),
    guest.publicKey,
    host.publicKey,
    guest.mlkemPublicKey,
    guest.requestHash
  );
  const { enc, exporter } = await hpkeAuthSenderExport(guest.publicKey, hostSender(host), info, label);
  const encapsulated = await mlkemEncapsulate(guest.mlkemPublicKey);
  const ikm = concatBytes(exporter, encapsulated.sharedSecret);
  exporter.fill(0);
  encapsulated.sharedSecret.fill(0);
  const aad = frame(
    utf8Encode('yank-sync/1/pairing-hybrid-aad'),
    host.pairingId,
    utf8Encode(host.address),
    guest.publicKey,
    host.publicKey,
    guest.mlkemPublicKey,
    encapsulated.ciphertext,
    enc,
    guest.requestHash,
    new Uint8Array([host.capability])
  );
  let prk: Uint8Array<ArrayBuffer>;
  try {
    prk = await hkdfExtract(utf8Encode('yank-sync/1/pairing-hybrid'), ikm);
  } finally {
    ikm.fill(0);
  }
  try {
    const okm = await hkdfExpand(prk, frame(utf8Encode('yank-sync/1/pairing-seed-key')), KEY_SIZE + GCM_NONCE_SIZE);
    try {
      const seedCiphertext = await aesGcmSeal(
        okm.subarray(0, KEY_SIZE),
        okm.subarray(KEY_SIZE),
        plaintext,
        aad
      );
      return concatBytes(enc, encapsulated.ciphertext, seedCiphertext);
    } finally {
      okm.fill(0);
    }
  } finally {
    prk.fill(0);
  }
}

async function sealEnvelope(key: Uint8Array, payload: Uint8Array, aad: Uint8Array): Promise<Uint8Array<ArrayBuffer>> {
  const nonce = randomBytes(GCM_NONCE_SIZE);
  return concatBytes(new Uint8Array([PROTOCOL_VERSION]), nonce, await aesGcmSeal(key, nonce, payload, aad));
}
