// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Injectable, inject } from '@angular/core';
import {
  base64UrlDecode,
  base64UrlEncode,
  hexEncode,
  normalizeServerAddress,
  utf8Decode,
  utf8Encode,
} from '../crypto/bytes';
import {
  deleteGrantRecord,
  loadDeviceKey,
  loadGrant,
  saveDeviceKey,
  saveGrant,
  withLock,
  type StoredGrant,
} from '../crypto/device-store';
import { authorityProof, dpopProof, jwkThumbprint, publicCoordinates, type DpopKey } from '../crypto/dpop';
import type { AccountKeys } from '../crypto/protocol';
import type { GrantScope } from '../models/sync.models';
import { OidcService } from './oidc.service';
import { ApiError, errorCode, formBody, readApiError, retryDelayMs, sleep, syncFetch } from './sync-http';

const refreshWindowSeconds = 30;
const grantRequestDeadlineMs = 15_000;
const maxExpiresInSeconds = 86400;
const authorityAttempts = 2;
const formContentType = 'application/x-www-form-urlencoded';
const authorityGrantType = 'urn:yank:params:oauth:grant-type:authority';

export type GrantUse = 'use' | 'refresh-only';

export interface EstablishedGrant {
  readonly grant: StoredGrant;
  readonly issued: boolean;
}

export interface IssuedToken {
  readonly accessToken: string;
  readonly refreshToken: string | null;
  readonly expiresIn: number;
  readonly grantId: string;
}

export interface ProofExchange {
  readonly origin: string;
  readonly method: string;
  readonly path: string;
  readonly query?: string;
  readonly body?: string | null;
  readonly contentType?: string;
  readonly token: string | null;
  readonly nonceRoute: boolean;
  readonly sendOidc: boolean;
  readonly deadlineMs?: number;
}

interface SeenGrant {
  readonly grantId: string;
  readonly scope: GrantScope;
  readonly passkeyId: string | null;
  readonly accessToken: string;
  readonly name: string;
}

@Injectable({ providedIn: 'root' })
export class GrantService {
  private readonly oidc = inject(OidcService);
  private readonly materials = new Map<string, DpopKey>();
  private readonly nonces = new Map<string, string>();
  private readonly seen = new Map<string, SeenGrant>();
  private updated: ((address: string, grant: StoredGrant) => void) | null = null;
  private rejected: ((address: string, accountId: string) => void) | null = null;

  setUpdated(listener: (address: string, grant: StoredGrant) => void): void {
    this.updated = listener;
  }

  setRejected(handler: (address: string, accountId: string) => void): void {
    this.rejected = handler;
  }

  async current(origin: string): Promise<StoredGrant | null> {
    return loadGrant(normalizeServerAddress(origin));
  }

  seenAccessToken(origin: string, grantId: string): string | null {
    const seen = this.seen.get(normalizeServerAddress(origin));
    if (!seen || seen.grantId !== grantId) {
      return null;
    }
    return seen.accessToken;
  }

  async refreshDetachedAccessToken(origin: string, stored: StoredGrant): Promise<string> {
    const grant = await this.refresh(origin, normalizeServerAddress(origin), stored, false);
    if (grant.grantId !== stored.grantId) {
      throw new ApiError(200, 'bad-response');
    }
    return grant.accessToken;
  }

  async discard(origin: string, grantId: string): Promise<void> {
    const address = normalizeServerAddress(origin);
    await withLock(grantLock(address), async () => {
      let removedId: string | null = null;
      await withLock(storeLock(address), async () => {
        const current = await loadGrant(address);
        if (current && current.grantId === grantId) {
          removedId = current.grantId;
          await deleteGrantRecord(address);
        }
      });
      this.forgetSeen(address, removedId);
    });
  }

  async forget(origin: string, grant: StoredGrant): Promise<void> {
    const address = normalizeServerAddress(origin);
    await withLock(grantLock(address), async () => {
      await this.deleteIfSame(address, grant);
    });
  }

  async deviceKeyThumbprint(origin: string): Promise<Uint8Array<ArrayBuffer>> {
    const address = normalizeServerAddress(origin);
    await this.ensureDevice(origin);
    const key = this.material(address);
    return jwkThumbprint(key.x, key.y);
  }

  async withGrantLock<T>(origin: string, body: () => Promise<T>): Promise<T> {
    const address = normalizeServerAddress(origin);
    await this.ensureDevice(origin);
    return withLock(grantLock(address), body);
  }

  async accessToken(origin: string, accountId: string, rejected: string | null, mode: GrantUse): Promise<string> {
    const address = normalizeServerAddress(origin);
    await this.ensureDevice(origin);
    try {
      return await withLock(grantLock(address), () => this.accessHeld(origin, address, accountId, rejected));
    } catch (err) {
      if (err instanceof GrantRejected) {
        if (mode === 'use') {
          this.rejected?.(address, accountId);
        }
        throw new ApiError(err.status, err.code);
      }
      throw err;
    }
  }

  async establish(
    origin: string,
    keys: AccountKeys,
    name: string,
    passkeyId: string | null
  ): Promise<EstablishedGrant> {
    const address = normalizeServerAddress(origin);
    await this.ensureDevice(origin);
    return withLock(grantLock(address), () =>
      this.establishHeld(origin, address, keys, name, cleanPasskey(passkeyId))
    );
  }

  async saveSessionHeld(
    origin: string,
    accountId: string,
    issued: IssuedToken,
    passkeyId: string,
    name: string
  ): Promise<StoredGrant> {
    if (!isHexId(accountId) || !issued.refreshToken) {
      throw new ApiError(200, 'bad-response');
    }
    const address = normalizeServerAddress(origin);
    const grant: StoredGrant = {
      accountId,
      accessToken: issued.accessToken,
      refreshToken: issued.refreshToken,
      expiresAt: expiry(issued.expiresIn),
      grantId: issued.grantId,
      scope: 'session',
      passkeyId: cleanPasskey(passkeyId),
      name: deviceLabel(name),
      thumbprint: await this.deviceThumbprint(address),
    };
    await this.writeGrant(address, grant);
    return grant;
  }

  async exchange(request: ProofExchange): Promise<Response> {
    await this.ensureDevice(request.origin);
    if (request.nonceRoute) {
      return this.nonceExchange(request);
    }
    return this.once(request);
  }

  async proofFor(origin: string, method: string, path: string, accessToken: string | null): Promise<string> {
    const address = normalizeServerAddress(origin);
    await this.ensureDevice(origin);
    return dpopProof(this.material(address), method, `${address}${requestPath(path)}`, accessToken, null);
  }

  private async authority(
    origin: string,
    address: string,
    keys: AccountKeys,
    name: string,
    passkeyId: string | null
  ): Promise<StoredGrant> {
    let last: unknown;
    for (let attempt = 0; attempt < authorityAttempts; attempt++) {
      try {
        return await this.authorityOnce(origin, address, keys, name, passkeyId);
      } catch (err) {
        last = err;
        if (!(err instanceof ApiError && err.status === 400 && err.code === 'invalid_grant')) {
          throw err;
        }
      }
    }
    if (last instanceof Error) {
      throw last;
    }
    throw new ApiError(400, 'invalid_grant');
  }

  private async authorityOnce(
    origin: string,
    address: string,
    keys: AccountKeys,
    name: string,
    passkeyId: string | null
  ): Promise<StoredGrant> {
    const label = deviceLabel(name);
    const challenge = await this.postForm(origin, '/v1/oauth/challenge', formBody([['account', keys.accountHeader]]), true);
    if (!challenge.ok) {
      throw await readApiError(challenge);
    }
    const parsed = readChallenge(await readJson(challenge));
    const thumbBytes = await jwkThumbprint(this.material(address).x, this.material(address).y);
    const proof = await authorityProof(
      keys.authorityKey,
      parsed.serverKey,
      keys.accountId,
      parsed.challengeId,
      thumbBytes,
      utf8Encode(address)
    );
    const token = await this.postForm(
      origin,
      '/v1/oauth/token',
      formBody([
        ['grant_type', authorityGrantType],
        ['challenge_id', parsed.challengeIdText],
        ['proof', base64UrlEncode(proof)],
        ['name', label],
        ['kind', 'browser'],
      ]),
      true
    );
    if (!token.ok) {
      throw await readApiError(token);
    }
    const issued = readTokenFields(await readJson(token), true);
    if (!issued.refreshToken) {
      throw new ApiError(200, 'bad-response');
    }
    const grant: StoredGrant = {
      accountId: keys.accountHeader,
      accessToken: issued.accessToken,
      refreshToken: issued.refreshToken,
      expiresAt: expiry(issued.expiresIn),
      grantId: issued.grantId,
      scope: 'account',
      passkeyId,
      name: label,
      thumbprint: hexEncode(thumbBytes),
    };
    await this.writeGrant(address, grant);
    return grant;
  }

  private async refresh(origin: string, address: string, stored: StoredGrant, persist = true): Promise<StoredGrant> {
    const response = await this.postForm(
      origin,
      '/v1/oauth/token',
      formBody([
        ['grant_type', 'refresh_token'],
        ['refresh_token', stored.refreshToken],
      ]),
      false
    );
    if (!response.ok) {
      throw await readApiError(response);
    }
    const issued = readTokenFields(await readJson(response), false);
    const grant: StoredGrant = {
      ...stored,
      accessToken: issued.accessToken,
      refreshToken: issued.refreshToken ?? stored.refreshToken,
      expiresAt: expiry(issued.expiresIn),
      grantId: issued.grantId,
    };
    if (persist) {
      await this.writeGrant(address, grant);
    }
    return grant;
  }

  private postForm(origin: string, path: string, body: string, sendOidc: boolean): Promise<Response> {
    return this.nonceExchange({
      origin,
      method: 'POST',
      path,
      body,
      contentType: formContentType,
      token: null,
      nonceRoute: true,
      sendOidc,
      deadlineMs: grantRequestDeadlineMs,
    });
  }

  private async nonceExchange(request: ProofExchange): Promise<Response> {
    const first = await this.noncePair(request);
    if (first.status !== 429) {
      return first;
    }
    const delay = retryDelayMs(first.headers.get('Retry-After'));
    if (delay === null) {
      return first;
    }
    await sleep(delay);
    return this.noncePair(request);
  }

  private async noncePair(request: ProofExchange): Promise<Response> {
    const first = await this.once(request);
    if (first.status !== 400) {
      return first;
    }
    const code = await errorCode(first.clone());
    if (code !== 'use_dpop_nonce') {
      return first;
    }
    return this.once(request);
  }

  private async once(request: ProofExchange): Promise<Response> {
    const address = normalizeServerAddress(request.origin);
    const path = requestPath(request.path);
    const nonce = request.nonceRoute ? (this.nonces.get(address) ?? null) : null;
    const proof = await dpopProof(
      this.material(address),
      request.method,
      `${address}${path}`,
      request.token,
      nonce
    );
    const headers: Record<string, string> = {};
    if (request.contentType) {
      headers['Content-Type'] = request.contentType;
    }
    headers['DPoP'] = proof;
    if (request.token) {
      headers['Authorization'] = `DPoP ${request.token}`;
    }
    if (request.sendOidc) {
      const oidcToken = this.oidc.currentToken(request.origin);
      if (oidcToken) {
        headers['Yank-OIDC'] = oidcToken;
      }
    }
    const query = request.query ? `?${request.query}` : '';
    const controller = request.deadlineMs === undefined ? null : new AbortController();
    const timer =
      controller === null || request.deadlineMs === undefined
        ? null
        : setTimeout(() => controller.abort(), request.deadlineMs);
    try {
      const response = await syncFetch(`${request.origin}${path}${query}`, request.origin, {
        method: request.method,
        headers,
        body: request.body ?? undefined,
        signal: controller?.signal,
      });
      if (request.nonceRoute) {
        this.rememberNonce(address, response);
      }
      return response;
    } finally {
      if (timer !== null) {
        clearTimeout(timer);
      }
    }
  }

  private async ensureDevice(origin: string): Promise<void> {
    const address = normalizeServerAddress(origin);
    if (this.materials.has(address)) {
      return;
    }
    await withLock(deviceLock(address), async () => {
      if (this.materials.has(address)) {
        return;
      }
      let stored = await loadDeviceKey(address);
      if (!stored) {
        const pair = await crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, false, ['sign']);
        stored = { privateKey: pair.privateKey, publicKey: pair.publicKey };
        await saveDeviceKey(address, stored);
        await deleteGrantRecord(address);
        this.seen.delete(address);
      }
      const coords = await publicCoordinates(stored.publicKey);
      this.materials.set(address, { privateKey: stored.privateKey, x: coords.x, y: coords.y });
    });
  }

  private material(address: string): DpopKey {
    const found = this.materials.get(address);
    if (!found) {
      throw new Error('Missing device key');
    }
    return found;
  }

  private async accessHeld(
    origin: string,
    address: string,
    accountId: string,
    rejected: string | null
  ): Promise<string> {
    const ready = await this.loadMatching(address, accountId);
    if (ready && this.tokenFresh(ready, rejected)) {
      this.note(address, ready);
      return ready.accessToken;
    }
    const stored = ready ?? (await this.loadMatching(address, accountId));
    if (!stored) {
      throw new GrantRejected(401, 'unauthorized');
    }
    try {
      const refreshed = await this.refresh(origin, address, stored);
      return refreshed.accessToken;
    } catch (err) {
      if (err instanceof ApiError && err.status === 410) {
        throw err;
      }
      if (!(err instanceof ApiError && err.status === 400 && err.code === 'invalid_grant')) {
        throw err;
      }
    }
    const current = await this.loadMatching(address, accountId);
    if (current && (current.grantId !== stored.grantId || current.refreshToken !== stored.refreshToken)) {
      if (this.tokenFresh(current, rejected)) {
        this.note(address, current);
        return current.accessToken;
      }
      try {
        const refreshed = await this.refresh(origin, address, current);
        return refreshed.accessToken;
      } catch (err) {
        if (err instanceof ApiError && err.status === 410) {
          throw err;
        }
        if (!(err instanceof ApiError && err.status === 400 && err.code === 'invalid_grant')) {
          throw err;
        }
        await this.rejectStored(address, current);
        throw new GrantRejected(400, 'invalid_grant', current.grantId);
      }
    }
    await this.rejectStored(address, stored);
    throw new GrantRejected(400, 'invalid_grant', stored.grantId);
  }

  private async establishHeld(
    origin: string,
    address: string,
    keys: AccountKeys,
    name: string,
    passkeyId: string | null
  ): Promise<EstablishedGrant> {
    const reused = await this.reuseAccountGrant(origin, address, keys.accountHeader);
    if (reused) {
      return { grant: reused, issued: false };
    }
    const grant = await this.authority(origin, address, keys, name, passkeyId);
    return { grant, issued: true };
  }

  private async reuseAccountGrant(origin: string, address: string, accountId: string): Promise<StoredGrant | null> {
    if (this.oidc.currentToken(origin)) {
      return null;
    }
    const stored = await this.loadMatching(address, accountId);
    if (!stored || stored.scope !== 'account') {
      return null;
    }
    if (this.tokenFresh(stored, null)) {
      this.note(address, stored);
      return stored;
    }
    try {
      return await this.refresh(origin, address, stored);
    } catch (err) {
      if (err instanceof ApiError && err.status === 410) {
        throw err;
      }
      if (!(err instanceof ApiError && err.status === 400 && err.code === 'invalid_grant')) {
        throw err;
      }
    }
    const current = await this.loadMatching(address, accountId);
    if (
      current &&
      current.scope === 'account' &&
      (current.grantId !== stored.grantId || current.refreshToken !== stored.refreshToken)
    ) {
      if (this.tokenFresh(current, null)) {
        this.note(address, current);
        return current;
      }
      try {
        return await this.refresh(origin, address, current);
      } catch (err) {
        if (err instanceof ApiError && err.status === 410) {
          throw err;
        }
        if (!(err instanceof ApiError && err.status === 400 && err.code === 'invalid_grant')) {
          throw err;
        }
        await this.deleteIfSame(address, current);
        return null;
      }
    }
    await this.deleteIfSame(address, stored);
    return null;
  }

  private async loadMatching(address: string, accountId: string): Promise<StoredGrant | null> {
    const stored = await loadGrant(address);
    if (!stored) {
      return null;
    }
    if (stored.thumbprint !== (await this.deviceThumbprint(address))) {
      await this.deleteIfSame(address, stored);
      return null;
    }
    if (stored.accountId !== accountId) {
      return null;
    }
    return stored;
  }

  private tokenFresh(stored: StoredGrant, rejected: string | null): boolean {
    if (rejected !== null && stored.accessToken === rejected) {
      return false;
    }
    const now = Math.floor(Date.now() / 1000);
    return stored.expiresAt > now + refreshWindowSeconds;
  }

  private async deviceThumbprint(address: string): Promise<string> {
    const key = this.material(address);
    return hexEncode(await jwkThumbprint(key.x, key.y));
  }

  private async writeGrant(address: string, grant: StoredGrant): Promise<void> {
    await withLock(storeLock(address), async () => {
      await saveGrant(address, grant);
    });
    this.note(address, grant);
  }

  private async rejectStored(address: string, grant: StoredGrant): Promise<void> {
    try {
      await this.deleteIfSame(address, grant);
    } catch (err) {
      console.warn('Could not clear the rejected sign-in.', err);
    }
  }

  private async deleteIfSame(address: string, expected: StoredGrant): Promise<void> {
    let removed = false;
    await withLock(storeLock(address), async () => {
      const current = await loadGrant(address);
      if (!current) {
        return;
      }
      if (current.grantId === expected.grantId && current.refreshToken === expected.refreshToken) {
        await deleteGrantRecord(address);
        removed = true;
      }
    });
    if (removed) {
      this.forgetSeen(address, expected.grantId);
    }
  }

  private forgetSeen(address: string, grantId: string | null): void {
    if (!grantId) {
      return;
    }
    const seen = this.seen.get(address);
    if (seen && seen.grantId === grantId) {
      this.seen.delete(address);
    }
  }

  private note(address: string, grant: StoredGrant): void {
    const previous = this.seen.get(address);
    if (
      previous &&
      previous.grantId === grant.grantId &&
      previous.scope === grant.scope &&
      previous.passkeyId === grant.passkeyId &&
      previous.accessToken === grant.accessToken &&
      previous.name === grant.name
    ) {
      return;
    }
    this.seen.set(address, {
      grantId: grant.grantId,
      scope: grant.scope,
      passkeyId: grant.passkeyId,
      accessToken: grant.accessToken,
      name: grant.name,
    });
    this.updated?.(address, grant);
  }

  private rememberNonce(address: string, response: Response): void {
    const value = response.headers.get('DPoP-Nonce');
    if (!value) {
      return;
    }
    try {
      if (base64UrlDecode(value).byteLength === 32) {
        this.nonces.set(address, value);
      }
    } catch {
      return;
    }
  }
}

export function readTokenFields(value: unknown, refreshRequired: boolean): IssuedToken {
  if (!isRecord(value)) {
    throw new ApiError(200, 'bad-response');
  }
  const tokenType = value['token_type'];
  const expiresIn = value['expires_in'];
  const accessToken = value['access_token'];
  const grantId = value['grant_id'];
  const refreshValue = value['refresh_token'];
  if (
    tokenType !== 'DPoP' ||
    typeof expiresIn !== 'number' ||
    !Number.isInteger(expiresIn) ||
    expiresIn < 1 ||
    expiresIn > maxExpiresInSeconds ||
    typeof accessToken !== 'string' ||
    !isRawToken(accessToken) ||
    !isHexId(grantId)
  ) {
    throw new ApiError(200, 'bad-response');
  }
  if (refreshValue === undefined || refreshValue === null || refreshValue === '') {
    if (refreshRequired) {
      throw new ApiError(200, 'bad-response');
    }
    return { accessToken, refreshToken: null, expiresIn, grantId };
  }
  if (typeof refreshValue !== 'string' || !isRawToken(refreshValue)) {
    throw new ApiError(200, 'bad-response');
  }
  return { accessToken, refreshToken: refreshValue, expiresIn, grantId };
}

function readChallenge(value: unknown): {
  readonly challengeIdText: string;
  readonly challengeId: Uint8Array<ArrayBuffer>;
  readonly serverKey: Uint8Array<ArrayBuffer>;
} {
  if (!isRecord(value)) {
    throw new ApiError(200, 'bad-response');
  }
  const challengeIdText = value['challengeId'];
  const serverKeyText = value['serverKey'];
  const expiresAt = value['expiresAt'];
  if (
    typeof challengeIdText !== 'string' ||
    typeof serverKeyText !== 'string' ||
    typeof expiresAt !== 'number' ||
    !Number.isFinite(expiresAt) ||
    expiresAt < 0
  ) {
    throw new ApiError(200, 'bad-response');
  }
  return {
    challengeIdText,
    challengeId: decodeFixed(challengeIdText, 16),
    serverKey: decodeFixed(serverKeyText, 32),
  };
}

async function readJson(response: Response): Promise<unknown> {
  try {
    return await response.json();
  } catch {
    throw new ApiError(response.status, 'bad-response');
  }
}

function requestPath(path: string): string {
  if (!path.startsWith('/') || path.includes('?') || path.includes('#') || path.includes('%')) {
    throw new Error('Invalid request path');
  }
  const parts = path.split('/');
  for (let i = 1; i < parts.length; i++) {
    const part = parts[i];
    if (part === undefined || part === '' || part === '.' || part === '..') {
      throw new Error('Invalid request path');
    }
  }
  return path;
}

function expiry(expiresIn: number): number {
  const at = Math.floor(Date.now() / 1000) + expiresIn;
  if (!Number.isSafeInteger(at)) {
    throw new ApiError(200, 'bad-response');
  }
  return at;
}

function deviceLabel(name: string): string {
  let cleaned = '';
  for (const char of name) {
    const code = char.codePointAt(0) ?? 0;
    if (code >= 0x20 && code !== 0x7f) {
      cleaned += char;
    }
  }
  cleaned = cleaned.trim();
  if (!cleaned) {
    cleaned = 'Browser';
  }
  const bytes = utf8Encode(cleaned);
  if (bytes.byteLength <= 64) {
    return cleaned;
  }
  let end = 64;
  while (end > 0 && (bytes[end] & 0xc0) === 0x80) {
    end -= 1;
  }
  const sliced = utf8Decode(bytes.subarray(0, end)).trim();
  return sliced || 'Browser';
}

function cleanPasskey(id: string | null | undefined): string | null {
  return id && isHexId(id) ? id : null;
}

function decodeFixed(text: string, size: number): Uint8Array<ArrayBuffer> {
  try {
    const raw = base64UrlDecode(text);
    if (raw.byteLength !== size) {
      throw new ApiError(200, 'bad-response');
    }
    return raw;
  } catch (err) {
    if (err instanceof ApiError) {
      throw err;
    }
    throw new ApiError(200, 'bad-response');
  }
}

function isRawToken(value: string): boolean {
  try {
    return base64UrlDecode(value).byteLength === 32;
  } catch {
    return false;
  }
}

function isHexId(value: unknown): value is string {
  return typeof value === 'string' && /^[0-9a-f]{32}$/.test(value);
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

function grantLock(address: string): string {
  return `yank-grant:${address}`;
}

class GrantRejected extends Error {
  constructor(
    readonly status: number,
    readonly code: 'invalid_grant' | 'unauthorized',
    readonly grantId: string | null = null
  ) {
    super(code);
  }
}

function storeLock(address: string): string {
  return `yank-grant-store:${address}`;
}

function deviceLock(address: string): string {
  return `yank-device:${address}`;
}
