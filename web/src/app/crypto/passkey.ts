// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import {
  asUint8Array,
  base64UrlDecode,
  base64UrlEncode,
  concatBytes,
  frame,
  hexDecode,
  randomBytes,
  toBuffer,
  utf8Encode,
} from './bytes';
import { aesGcmOpen, aesGcmSeal, hkdfDerive, sha256 } from './primitives';

const PRF_EVAL_LABEL = 'yank-sync/1/passkey-prf';
const PRF_WRAP_INFO = 'yank-sync/1/passkey-wrap';
const PRF_SEED_AAD_LABEL = 'yank-sync/1/passkey-seed';
const PRF_SALT_BYTES = 32;
const WRAP_NONCE_BYTES = 12;
const SEED_BYTES = 20;
const GCM_TAG_BYTES = 16;
const WRAPPED_SEED_BYTES = WRAP_NONCE_BYTES + SEED_BYTES + GCM_TAG_BYTES;
const MIN_CHALLENGE_BYTES = 16;
const MAX_CHALLENGE_BYTES = 128;
const DEFAULT_CEREMONY_TIMEOUT_MS = 60_000;
const MIN_CEREMONY_TIMEOUT_MS = 30_000;
const MAX_CEREMONY_TIMEOUT_MS = 300_000;
const RP_DISPLAY_NAME = 'Yank';
const ALLOWED_TRANSPORTS: ReadonlySet<AuthenticatorTransport> = new Set([
  'usb',
  'nfc',
  'ble',
  'hybrid',
  'internal',
]);
const ALLOWED_COSE_ALGS: ReadonlySet<number> = new Set([-7, -8, -35, -36, -37, -38, -39, -257, -258, -259]);

let cachedPrfInput: Promise<Uint8Array<ArrayBuffer>> | null = null;

export function passkeyPrfEvalInput(): Promise<Uint8Array<ArrayBuffer>> {
  if (!cachedPrfInput) {
    cachedPrfInput = sha256(utf8Encode(PRF_EVAL_LABEL));
  }
  return cachedPrfInput;
}

export function clientRpId(): string {
  if (typeof window === 'undefined') {
    throw new Error('Passkeys are unavailable outside a browser.');
  }
  const host = window.location.hostname.toLowerCase().replace(/^\[|\]$/g, '').replace(/\.+$/, '');
  if (!host) {
    throw new Error('Could not determine the client hostname for passkeys.');
  }
  return host;
}

export interface WrappedSeedPayload {
  readonly prfSalt: string;
  readonly wrappedSeed: string;
}

export async function wrapSeedWithPrf(
  seed: Uint8Array,
  prfOutput: Uint8Array,
  accountIdHex: string,
  credentialIdBytes: Uint8Array
): Promise<WrappedSeedPayload> {
  if (seed.byteLength !== SEED_BYTES) {
    throw new Error('Invalid account seed length.');
  }
  const prfSalt = randomBytes(PRF_SALT_BYTES);
  const nonce = randomBytes(WRAP_NONCE_BYTES);
  const wrappingKey = await hkdfDerive(prfOutput, prfSalt, utf8Encode(PRF_WRAP_INFO), 32);
  try {
    const aad = frame(utf8Encode(PRF_SEED_AAD_LABEL), hexDecode(accountIdHex), credentialIdBytes);
    const ciphertext = await aesGcmSeal(wrappingKey, nonce, seed, aad);
    return {
      prfSalt: base64UrlEncode(prfSalt),
      wrappedSeed: base64UrlEncode(concatBytes(nonce, ciphertext)),
    };
  } finally {
    wrappingKey.fill(0);
  }
}

export async function unwrapSeedWithPrf(
  wrappedSeedB64: string,
  prfSaltB64: string,
  prfOutput: Uint8Array,
  accountIdHex: string,
  credentialIdBytes: Uint8Array
): Promise<Uint8Array<ArrayBuffer>> {
  const wrapped = base64UrlDecode(wrappedSeedB64);
  const prfSalt = base64UrlDecode(prfSaltB64);
  if (wrapped.byteLength !== WRAPPED_SEED_BYTES || prfSalt.byteLength !== PRF_SALT_BYTES) {
    throw new Error('Stored passkey key data is invalid.');
  }
  const nonce = asUint8Array(wrapped.subarray(0, WRAP_NONCE_BYTES));
  const ciphertext = asUint8Array(wrapped.subarray(WRAP_NONCE_BYTES));
  const wrappingKey = await hkdfDerive(prfOutput, prfSalt, utf8Encode(PRF_WRAP_INFO), 32);
  try {
    const aad = frame(utf8Encode(PRF_SEED_AAD_LABEL), hexDecode(accountIdHex), credentialIdBytes);
    const seed = await aesGcmOpen(wrappingKey, nonce, ciphertext, aad);
    if (seed.byteLength !== SEED_BYTES) {
      seed.fill(0);
      throw new Error('Unwrapped account seed has unexpected length.');
    }
    return seed;
  } finally {
    wrappingKey.fill(0);
  }
}

interface PublicKeyCredentialStaticExtras {
  getClientCapabilities?: () => Promise<Record<string, boolean | undefined>>;
  signalUnknownCredential?: (options: { rpId: string; credentialId: string }) => Promise<void>;
  signalAllAcceptedCredentials?: (options: {
    rpId: string;
    userId: string;
    allAcceptedCredentialIds: string[];
  }) => Promise<void>;
}

function getCredentialStatic(): PublicKeyCredentialStaticExtras | null {
  if (typeof window === 'undefined' || typeof window.PublicKeyCredential === 'undefined') {
    return null;
  }
  return window.PublicKeyCredential as unknown as PublicKeyCredentialStaticExtras;
}

export interface PasskeyCapabilities {
  readonly supported: boolean;
  readonly platformAuthenticator: boolean;
  readonly conditionalGet: boolean;
}

export async function detectPasskeySupport(): Promise<PasskeyCapabilities> {
  const ctor = getCredentialStatic();
  if (!ctor || typeof navigator === 'undefined' || !navigator.credentials) {
    return { supported: false, platformAuthenticator: false, conditionalGet: false };
  }
  if (typeof ctor.getClientCapabilities === 'function') {
    try {
      const caps = await ctor.getClientCapabilities();
      return {
        supported: true,
        platformAuthenticator:
          caps['passkeyPlatformAuthenticator'] === true || caps['userVerifyingPlatformAuthenticator'] === true,
        conditionalGet: caps['conditionalGet'] === true,
      };
    } catch {
      return { supported: true, platformAuthenticator: false, conditionalGet: false };
    }
  }
  return { supported: true, platformAuthenticator: false, conditionalGet: false };
}

export function attachPrfEval(
  options: PublicKeyCredentialCreationOptions | PublicKeyCredentialRequestOptions,
  prfInput: Uint8Array
): void {
  options.extensions = {
    prf: { eval: { first: toBuffer(prfInput) } },
  };
}

function decodeChallenge(raw: unknown): ArrayBuffer {
  if (typeof raw !== 'string' || !isValidBase64Url(raw)) {
    throw new Error('The sync server sent an invalid passkey challenge.');
  }
  const bytes = base64UrlDecode(raw);
  if (bytes.byteLength < MIN_CHALLENGE_BYTES || bytes.byteLength > MAX_CHALLENGE_BYTES) {
    throw new Error('The sync server sent an invalid passkey challenge.');
  }
  return toBuffer(bytes);
}

function clampTimeout(raw: unknown): number {
  if (typeof raw !== 'number' || !Number.isFinite(raw)) {
    return DEFAULT_CEREMONY_TIMEOUT_MS;
  }
  return Math.min(MAX_CEREMONY_TIMEOUT_MS, Math.max(MIN_CEREMONY_TIMEOUT_MS, Math.round(raw)));
}

function parseCredentialDescriptors(raw: unknown): PublicKeyCredentialDescriptor[] {
  if (!Array.isArray(raw)) {
    return [];
  }
  const result: PublicKeyCredentialDescriptor[] = [];
  for (const item of raw) {
    if (typeof item !== 'object' || item === null) {
      continue;
    }
    const entry = item as Record<string, unknown>;
    if (entry['type'] !== 'public-key' || typeof entry['id'] !== 'string' || !isValidBase64Url(entry['id'])) {
      continue;
    }
    const descriptor: PublicKeyCredentialDescriptor = {
      type: 'public-key',
      id: toBuffer(base64UrlDecode(entry['id'])),
    };
    if (Array.isArray(entry['transports'])) {
      const transports = entry['transports'].filter(
        (value): value is AuthenticatorTransport =>
          typeof value === 'string' && ALLOWED_TRANSPORTS.has(value as AuthenticatorTransport)
      );
      if (transports.length > 0) {
        descriptor.transports = transports;
      }
    }
    result.push(descriptor);
  }
  return result;
}

function parseKeyParams(raw: unknown): PublicKeyCredentialParameters[] {
  const defaults: PublicKeyCredentialParameters[] = [
    { type: 'public-key', alg: -7 },
    { type: 'public-key', alg: -257 },
  ];
  if (!Array.isArray(raw)) {
    return defaults;
  }
  const result: PublicKeyCredentialParameters[] = [];
  for (const item of raw) {
    if (typeof item !== 'object' || item === null) {
      continue;
    }
    const entry = item as Record<string, unknown>;
    if (entry['type'] === 'public-key' && typeof entry['alg'] === 'number' && ALLOWED_COSE_ALGS.has(entry['alg'])) {
      result.push({ type: 'public-key', alg: entry['alg'] });
    }
  }
  return result.length > 0 ? result : defaults;
}

function assertMatchingServerRpId(rawRpId: unknown, expectedRpId: string): void {
  if (rawRpId === undefined || rawRpId === null) {
    return;
  }
  if (typeof rawRpId !== 'string') {
    throw new Error('The sync server requested an unexpected passkey domain.');
  }
  const normalized = rawRpId.trim().toLowerCase().replace(/^\[|\]$/g, '').replace(/\.+$/, '');
  if (normalized !== expectedRpId) {
    throw new Error('The sync server requested an unexpected passkey domain.');
  }
}

export function buildCreationOptions(
  json: Record<string, unknown>,
  expectedRpId: string,
  prfInput: Uint8Array
): PublicKeyCredentialCreationOptions {
  const rawRp = json['rp'];
  if (typeof rawRp === 'object' && rawRp !== null) {
    assertMatchingServerRpId((rawRp as Record<string, unknown>)['id'], expectedRpId);
  }
  const rawUser = json['user'];
  if (typeof rawUser !== 'object' || rawUser === null) {
    throw new Error('The sync server sent incomplete passkey registration options.');
  }
  const userObj = rawUser as Record<string, unknown>;
  if (
    typeof userObj['id'] !== 'string' ||
    !isValidBase64Url(userObj['id']) ||
    typeof userObj['name'] !== 'string' ||
    !userObj['name'].trim() ||
    typeof userObj['displayName'] !== 'string' ||
    !userObj['displayName'].trim()
  ) {
    throw new Error('The sync server sent incomplete passkey registration options.');
  }
  const options: PublicKeyCredentialCreationOptions = {
    rp: {
      id: expectedRpId,
      name: RP_DISPLAY_NAME,
    },
    user: {
      id: toBuffer(base64UrlDecode(userObj['id'])),
      name: userObj['name'],
      displayName: userObj['displayName'],
    },
    challenge: decodeChallenge(json['challenge']),
    pubKeyCredParams: parseKeyParams(json['pubKeyCredParams']),
    timeout: clampTimeout(json['timeout']),
    excludeCredentials: parseCredentialDescriptors(json['excludeCredentials']),
    authenticatorSelection: {
      residentKey: 'required',
      requireResidentKey: true,
      userVerification: 'required',
    },
    attestation: 'none',
  };
  attachPrfEval(options, prfInput);
  return options;
}

export function buildRequestOptions(
  json: Record<string, unknown>,
  expectedRpId: string,
  prfInput: Uint8Array
): PublicKeyCredentialRequestOptions {
  assertMatchingServerRpId(json['rpId'], expectedRpId);
  const options: PublicKeyCredentialRequestOptions = {
    challenge: decodeChallenge(json['challenge']),
    timeout: clampTimeout(json['timeout']),
    rpId: expectedRpId,
    allowCredentials: parseCredentialDescriptors(json['allowCredentials']),
    userVerification: 'required',
  };
  attachPrfEval(options, prfInput);
  return options;
}

function bufferSourceToBytes(source: BufferSource): Uint8Array<ArrayBuffer> {
  if (source instanceof ArrayBuffer) {
    return asUint8Array(source);
  }
  return asUint8Array(new Uint8Array(source.buffer, source.byteOffset, source.byteLength));
}

export interface PrfEvaluationResult {
  readonly enabled: boolean;
  readonly output: Uint8Array<ArrayBuffer> | null;
}

export function extractPrfResult(credential: PublicKeyCredential): PrfEvaluationResult {
  const prf = credential.getClientExtensionResults().prf;
  if (!prf) {
    return { enabled: false, output: null };
  }
  const first = prf.results?.first;
  if (first) {
    const bytes = bufferSourceToBytes(first);
    if (bytes.byteLength > 0) {
      return { enabled: true, output: bytes };
    }
  }
  return { enabled: prf.enabled === true, output: null };
}

export function serializeCredential(credential: PublicKeyCredential): Record<string, unknown> {
  if (typeof credential.toJSON === 'function') {
    const json = { ...(credential.toJSON() as unknown as Record<string, unknown>) };
    // Never send client extension outputs (such as PRF secrets) to the server.
    json['clientExtensionResults'] = {};
    return json;
  }
  const response = credential.response;
  if (response instanceof AuthenticatorAttestationResponse) {
    return {
      id: credential.id,
      rawId: base64UrlEncode(new Uint8Array(credential.rawId)),
      type: credential.type,
      authenticatorAttachment: credential.authenticatorAttachment ?? undefined,
      response: {
        clientDataJSON: base64UrlEncode(new Uint8Array(response.clientDataJSON)),
        attestationObject: base64UrlEncode(new Uint8Array(response.attestationObject)),
        transports: typeof response.getTransports === 'function' ? response.getTransports() : undefined,
      },
      clientExtensionResults: {},
    };
  }
  if (response instanceof AuthenticatorAssertionResponse) {
    return {
      id: credential.id,
      rawId: base64UrlEncode(new Uint8Array(credential.rawId)),
      type: credential.type,
      authenticatorAttachment: credential.authenticatorAttachment ?? undefined,
      response: {
        clientDataJSON: base64UrlEncode(new Uint8Array(response.clientDataJSON)),
        authenticatorData: base64UrlEncode(new Uint8Array(response.authenticatorData)),
        signature: base64UrlEncode(new Uint8Array(response.signature)),
        userHandle: response.userHandle ? base64UrlEncode(new Uint8Array(response.userHandle)) : null,
      },
      clientExtensionResults: {},
    };
  }
  throw new Error('Unsupported WebAuthn credential response.');
}

function isValidBase64Url(value: string): boolean {
  return value.length > 0 && value.length % 4 !== 1 && /^[A-Za-z0-9_-]+$/.test(value);
}

export async function signalUnknownPasskey(credentialId: string): Promise<void> {
  const ctor = getCredentialStatic();
  if (!ctor || typeof ctor.signalUnknownCredential !== 'function') {
    return;
  }
  if (!isValidBase64Url(credentialId)) {
    return;
  }
  try {
    await ctor.signalUnknownCredential({ rpId: clientRpId(), credentialId });
  } catch (err) {
    console.warn('Could not sync removed passkey with password manager.', err);
  }
}

export async function signalAcceptedPasskeys(
  userId: string,
  credentialIds: readonly string[]
): Promise<void> {
  const ctor = getCredentialStatic();
  if (!ctor || typeof ctor.signalAllAcceptedCredentials !== 'function') {
    return;
  }
  if (!isValidBase64Url(userId) || !credentialIds.every(isValidBase64Url)) {
    return;
  }
  try {
    await ctor.signalAllAcceptedCredentials({
      rpId: clientRpId(),
      userId,
      allAcceptedCredentialIds: [...credentialIds],
    });
  } catch (err) {
    console.warn('Could not sync passkey list with password manager.', err);
  }
}
