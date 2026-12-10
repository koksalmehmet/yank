// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Injectable, inject } from '@angular/core';
import { base64UrlEncode, toBuffer } from '../crypto/bytes';
import { SEALED_CHUNK_BYTES } from '../crypto/file-stream';
import type { StoredGrant } from '../crypto/device-store';
import {
  ChangePage,
  CreatedInboxToken,
  AccountRotation,
  DeviceEntry,
  DeviceList,
  DeviceWrap,
  InboxListItem,
  InboxPage,
  InboxToken,
  InboxTokenKind,
  LibraryChangesPage,
  LibrarySummary,
  PasskeyBeginResponse,
  PasskeyListResponse,
  PasskeyLoginFinishResponse,
  PasskeySummary,
  PublicShareInfo,
  NewRecovery,
  RecoveryData,
  RecordListPage,
  RemoteRecord,
  ServerInfo,
} from '../models/sync.models';
import { GrantService, readTokenFields, type GrantUse } from './grant.service';
import { OidcService } from './oidc.service';
import { ServerConfigService } from './server-config.service';
import { ApiError, isTransientFailure, readApiError, sleep, syncFetch } from './sync-http';

export { ApiError } from './sync-http';

const UPLOAD_OFFSET_HEADER = 'Yank-Upload-Offset';
const UPLOAD_OFFSET_CONFLICT = 409;
const UPLOAD_VERSION_BYTES = 1;
const UPLOAD_MAX_PATCH_BYTES = 4 * 1024 * 1024;
const UPLOAD_CHUNKS_PER_PATCH = Math.floor((UPLOAD_MAX_PATCH_BYTES - UPLOAD_VERSION_BYTES) / SEALED_CHUNK_BYTES);
const UPLOAD_RETRIES = 3;
const UPLOAD_RETRY_BASE_MS = 500;

interface UploadProgress {
  readonly offset: number;
  readonly done: boolean;
}

function nextUploadEnd(offset: number, length: number): number {
  const piece = UPLOAD_CHUNKS_PER_PATCH * SEALED_CHUNK_BYTES + (offset === 0 ? UPLOAD_VERSION_BYTES : 0);
  return Math.min(length, offset + piece);
}

function readUploadProgress(value: unknown, length: number): UploadProgress {
  const offset: unknown = typeof value === 'object' && value !== null && 'offset' in value ? value.offset : undefined;
  if (typeof offset !== 'number' || !Number.isInteger(offset) || offset < 0 || offset > length) {
    throw new Error('The sync server sent an upload offset that cannot be used.');
  }
  const onBoundary = offset === 0 || offset === length || (offset - UPLOAD_VERSION_BYTES) % SEALED_CHUNK_BYTES === 0;
  if (!onBoundary) {
    throw new Error('The sync server sent an upload offset that is not on a chunk boundary.');
  }
  return { offset, done: offset === length };
}

export interface AccountAuth {
  readonly serverOrigin: string;
  readonly accountId: string;
}

export type PairingMessageKind = 'request' | 'response';

export interface DeviceApproval {
  readonly thumbprint: Uint8Array;
  readonly name: string;
  readonly kind: 'app' | 'browser';
  readonly requestHash: Uint8Array;
  readonly wrapKey: Uint8Array;
  /** Vouches for `wrapKey` under the account's data key. */
  readonly mac: Uint8Array;
}

export interface DetachedAccountAuth {
  readonly serverOrigin: string;
  readonly accessToken: string;
  readonly oidcToken: string | null;
}

@Injectable({ providedIn: 'root' })
export class SyncApiService {
  private readonly serverConfig = inject(ServerConfigService);
  private readonly oidc = inject(OidcService);
  private readonly grants = inject(GrantService);

  private oidcRequiredHandler: (() => void) | null = null;
  private readonly resumableUploadByOrigin = new Map<string, boolean>();

  setOidcRequiredHandler(handler: () => void): void {
    this.oidcRequiredHandler = handler;
  }

  async getInfo(): Promise<ServerInfo> {
    return this.getInfoForServer(this.serverConfig.requireOrigin());
  }

  async getInfoForServer(serverOrigin: string): Promise<ServerInfo> {
    return this.publicJson<ServerInfo>('GET', `${serverOrigin}/v1/info`, serverOrigin);
  }

  async listRecords(auth: AccountAuth, after?: string): Promise<RecordListPage> {
    const params = new URLSearchParams();
    if (after) {
      params.set('after', after);
    }
    const query = params.toString();
    return this.accountJson<RecordListPage>(auth, 'GET', query ? `/v1/records?${query}` : '/v1/records');
  }

  async getRecord(auth: AccountAuth, collection: string, id: string): Promise<RemoteRecord> {
    return this.accountJson<RemoteRecord>(auth, 'GET', `/v1/records/${collection}/${id}`);
  }

  async putRecord(
    auth: AccountAuth,
    collection: string,
    id: string,
    writeSalt: Uint8Array,
    ciphertext: Uint8Array,
    basedOnPosition: number | null
  ): Promise<number> {
    const headers: Record<string, string> = {
      'Yank-Salt': base64UrlEncode(writeSalt),
      'Content-Type': 'application/octet-stream',
    };
    if (basedOnPosition === null) {
      headers['If-None-Match'] = '*';
    } else {
      headers['If-Match'] = `"${basedOnPosition}"`;
    }
    const res = await this.accountJson<{ readonly position: number }>(auth, 'PUT', `/v1/records/${collection}/${id}`, {
      headers,
      body: toBuffer(ciphertext),
    });
    return res.position;
  }

  snapshotDetachedAuth(serverOrigin: string, grantId: string): DetachedAccountAuth | null {
    const accessToken = this.grants.seenAccessToken(serverOrigin, grantId);
    if (!accessToken) {
      return null;
    }
    return {
      serverOrigin,
      accessToken,
      oidcToken: this.oidc.currentToken(serverOrigin),
    };
  }

  async putRecordDetached(
    detached: DetachedAccountAuth,
    collection: string,
    id: string,
    writeSalt: Uint8Array,
    ciphertext: Uint8Array,
    basedOnPosition: number | null
  ): Promise<number> {
    const headers: Record<string, string> = {
      'Yank-Salt': base64UrlEncode(writeSalt),
      'Content-Type': 'application/octet-stream',
    };
    if (basedOnPosition === null) {
      headers['If-None-Match'] = '*';
    } else {
      headers['If-Match'] = `"${basedOnPosition}"`;
    }
    const response = await this.sendDetached(detached, 'PUT', `/v1/records/${collection}/${id}`, {
      headers,
      body: toBuffer(ciphertext),
    });
    if (!response.ok) {
      throw await readApiError(response);
    }
    const parsed: unknown = await response.json();
    if (!isRecord(parsed) || typeof parsed['position'] !== 'number' || !Number.isFinite(parsed['position'])) {
      throw new ApiError(response.status, 'bad-response');
    }
    return parsed['position'];
  }

  async deleteFileDetached(detached: DetachedAccountAuth, fileIdHex: string): Promise<void> {
    const response = await this.sendDetached(detached, 'DELETE', `/v1/files/${fileIdHex}`, {});
    if (!response.ok && response.status !== 404) {
      throw await readApiError(response);
    }
  }

  async revokeGrantDetached(
    detached: DetachedAccountAuth,
    grantId: string,
    stored: StoredGrant | null
  ): Promise<void> {
    if (!isHexId(grantId)) {
      throw new Error('Invalid grant id');
    }
    const path = `/v1/grants/${grantId}`;
    const response = await this.sendDetached(detached, 'DELETE', path, {});
    if (!response.ok && response.status !== 404) {
      const error = await readApiError(response);
      if (error.status !== 401 || error.code !== 'unauthorized' || stored?.grantId !== grantId) {
        throw error;
      }
      const accessToken = await this.grants.refreshDetachedAccessToken(detached.serverOrigin, stored);
      const retry = await this.sendDetached({ ...detached, accessToken }, 'DELETE', path, {});
      if (!retry.ok && retry.status !== 404) {
        throw await readApiError(retry);
      }
    }
  }

  async prepareKeepalivePutRecord(
    auth: AccountAuth,
    collection: string,
    id: string,
    writeSalt: Uint8Array,
    ciphertext: Uint8Array,
    basedOnPosition: number
  ): Promise<() => Promise<Response>> {
    const origin = this.assertBoundOrigin(auth.serverOrigin);
    const path = `/v1/records/${collection}/${id}`;
    const token = await this.accessTokenFor(origin, auth.accountId, null, 'use');
    const proof = await this.grants.proofFor(origin, 'PUT', path, token);
    const headers: Record<string, string> = {
      'Authorization': `DPoP ${token}`,
      'DPoP': proof,
      'Yank-Salt': base64UrlEncode(writeSalt),
      'Content-Type': 'application/octet-stream',
      'If-Match': `"${basedOnPosition}"`,
    };
    const oidcToken = this.oidc.currentToken(origin);
    if (oidcToken) {
      headers['Yank-OIDC'] = oidcToken;
    }
    const body = toBuffer(ciphertext);
    const url = `${origin}${path}`;
    return () =>
      fetch(url, {
        method: 'PUT',
        headers,
        body,
        keepalive: true,
        credentials: 'omit',
        cache: 'no-store',
        referrerPolicy: 'no-referrer',
        redirect: 'error',
      });
  }

  async prepareKeepaliveDeleteFile(auth: AccountAuth, fileIdHex: string): Promise<() => Promise<Response>> {
    const origin = this.assertBoundOrigin(auth.serverOrigin);
    const path = `/v1/files/${fileIdHex}`;
    const token = await this.accessTokenFor(origin, auth.accountId, null, 'use');
    const proof = await this.grants.proofFor(origin, 'DELETE', path, token);
    const headers: Record<string, string> = {
      'Authorization': `DPoP ${token}`,
      'DPoP': proof,
    };
    const oidcToken = this.oidc.currentToken(origin);
    if (oidcToken) {
      headers['Yank-OIDC'] = oidcToken;
    }
    const url = `${origin}${path}`;
    return () =>
      fetch(url, {
        method: 'DELETE',
        headers,
        keepalive: true,
        credentials: 'omit',
        cache: 'no-store',
        referrerPolicy: 'no-referrer',
        redirect: 'error',
      });
  }

  async getChanges(auth: AccountAuth, after: number, waitSeconds: number, signal?: AbortSignal): Promise<ChangePage> {
    const params = new URLSearchParams({
      after: String(after),
      wait: String(waitSeconds),
    });
    return this.accountJson<ChangePage>(auth, 'GET', `/v1/changes?${params.toString()}`, { signal });
  }

  async getFile(auth: AccountAuth, fileIdHex: string): Promise<Uint8Array<ArrayBuffer>> {
    const response = await this.accountFetch(auth, 'GET', `/v1/files/${fileIdHex}`, {}, 'use');
    if (!response.ok) {
      await this.fail(response);
    }
    return new Uint8Array(await response.arrayBuffer());
  }

  async putFile(
    auth: AccountAuth,
    fileIdHex: string,
    stored: Blob | Uint8Array,
    onProgress?: (doneBytes: number, totalBytes: number) => void
  ): Promise<void> {
    const body = stored instanceof Blob ? stored : new Blob([toBuffer(stored)]);
    if (await this.supportsResumableUpload(auth.serverOrigin)) {
      await this.uploadResumable(auth, fileIdHex, body, onProgress);
      return;
    }
    const response = await this.accountFetch(auth, 'PUT', `/v1/files/${fileIdHex}`, {
      headers: { 'Content-Type': 'application/octet-stream' },
      body,
    }, 'use');
    if (!response.ok) {
      await this.fail(response);
    }
    onProgress?.(body.size, body.size);
  }

  async putFileResuming(
    auth: AccountAuth,
    fileIdHex: string,
    storedLength: number,
    sealFrom: (chunk: number) => Promise<Blob>,
    onProgress?: (doneBytes: number, totalBytes: number) => void
  ): Promise<void> {
    if (!(await this.supportsResumableUpload(auth.serverOrigin))) {
      await this.putFile(auth, fileIdHex, await sealFrom(0), onProgress);
      return;
    }
    const first = await this.startUpload(auth, `/v1/files/${fileIdHex}/upload`, storedLength);
    if (first.done) {
      onProgress?.(storedLength, storedLength);
      return;
    }
    const chunk = Math.floor(first.offset / SEALED_CHUNK_BYTES);
    const base = chunk === 0 ? 0 : first.offset;
    await this.uploadResumable(auth, fileIdHex, await sealFrom(chunk), onProgress, base, storedLength, first);
  }

  async cancelUpload(auth: AccountAuth, fileIdHex: string): Promise<void> {
    const response = await this.accountFetch(auth, 'DELETE', `/v1/files/${fileIdHex}/upload`, {}, 'use');
    if (!response.ok && response.status !== 404) {
      await this.fail(response);
    }
  }

  /** Reads stored bytes `start` to `endInclusive` of a file, so a download can resume. */
  async getFileRange(
    auth: AccountAuth,
    fileIdHex: string,
    start: number,
    endInclusive: number,
    signal?: AbortSignal
  ): Promise<Uint8Array<ArrayBuffer>> {
    const response = await this.accountFetch(auth, 'GET', `/v1/files/${fileIdHex}`, {
      headers: { Range: `bytes=${start}-${endInclusive}` },
      signal,
    }, 'use');
    if (!response.ok) {
      await this.fail(response);
    }
    const bytes = new Uint8Array(await response.arrayBuffer());
    return response.status === 206 ? bytes : bytes.slice(start, endInclusive + 1);
  }

  async deleteFile(auth: AccountAuth, fileIdHex: string): Promise<void> {
    const response = await this.accountFetch(auth, 'DELETE', `/v1/files/${fileIdHex}`, {}, 'use');
    if (!response.ok && response.status !== 404) {
      await this.fail(response);
    }
  }

  async postPairingRequest(serverOrigin: string, pairingIdHex: string, message: Uint8Array): Promise<void> {
    await this.postPairing(serverOrigin, 'request', pairingIdHex, message);
  }

  async postPairingResponse(serverOrigin: string, pairingIdHex: string, message: Uint8Array): Promise<void> {
    await this.postPairing(serverOrigin, 'response', pairingIdHex, message);
  }

  private async postPairing(
    serverOrigin: string,
    kind: PairingMessageKind,
    pairingIdHex: string,
    message: Uint8Array
  ): Promise<void> {
    const origin = this.assertBoundOrigin(serverOrigin);
    const response = await syncFetch(`${origin}/v1/pairing/${kind}`, origin, {
      method: 'POST',
      headers: this.withOidcHeader({ 'Content-Type': 'application/json' }, origin),
      body: JSON.stringify({ id: pairingIdHex, message: base64UrlEncode(message) }),
    });
    if (!response.ok) {
      await this.fail(response);
    }
  }

  async fetchPairing(
    serverOrigin: string,
    kind: PairingMessageKind,
    pairingIdHex: string,
    signal?: AbortSignal
  ): Promise<readonly string[]> {
    const origin = this.assertBoundOrigin(serverOrigin);
    const res = await this.publicJson<{ readonly messages: readonly string[] }>(
      'POST',
      `${origin}/v1/pairing/fetch`,
      origin,
      {
        headers: this.withOidcHeader({ 'Content-Type': 'application/json' }, origin),
        body: JSON.stringify({ id: pairingIdHex, kind }),
        signal,
      }
    );
    return res.messages;
  }

  /** Lets a device that proved its key sign in. `requestHash` is the hash of the pairing request it came through. */
  async approveDevice(auth: AccountAuth, device: DeviceApproval): Promise<void> {
    const response = await this.accountFetch(
      auth,
      'POST',
      '/v1/devices/approve',
      {
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          thumbprint: base64UrlEncode(device.thumbprint),
          name: device.name,
          kind: device.kind,
          requestHash: base64UrlEncode(device.requestHash),
          wrapKey: base64UrlEncode(device.wrapKey),
          mac: base64UrlEncode(device.mac),
        }),
      },
      'use'
    );
    if (!response.ok) {
      await this.fail(response);
    }
  }

  async listDevices(auth: AccountAuth): Promise<DeviceList> {
    const page = await this.accountJson<unknown>(auth, 'GET', '/v1/devices');
    return parseDeviceList(page);
  }

  /** Stores this device's wrap key with the mac that vouches for it. */
  async setWrapKey(auth: AccountAuth, wrapKey: Uint8Array, mac: Uint8Array): Promise<void> {
    await this.accountSend(auth, 'POST', '/v1/devices/wrap-key', {
      wrapKey: base64UrlEncode(wrapKey),
      mac: base64UrlEncode(mac),
    });
  }

  /** The wrap of a newer key that another device made for this one, or null when none waits. */
  async fetchWrap(auth: AccountAuth): Promise<DeviceWrap | null> {
    const response = await this.accountFetch(auth, 'GET', '/v1/devices/self/wrap', {}, 'use');
    if (response.status === 404) {
      return null;
    }
    if (!response.ok) {
      await this.fail(response);
    }
    return parseDeviceWrap(await response.json());
  }

  async acknowledgeWrap(auth: AccountAuth): Promise<void> {
    await this.accountSend(auth, 'DELETE', '/v1/devices/self/wrap');
  }

  /** Switches the account to its next key and ends the removed and dropped devices. */
  async rotateAccount(auth: AccountAuth, rotation: AccountRotation): Promise<void> {
    await this.accountSend(auth, 'POST', '/v1/account/rotate', rotation);
  }

  /** Stores the first recovery data of an account that has none. */
  async setRecovery(auth: AccountAuth, recovery: NewRecovery): Promise<void> {
    await this.accountSend(auth, 'POST', '/v1/recovery', recovery);
  }

  /** Replaces the recovery data with data made from a new recovery key; `epoch` is the epoch of the chain the blob seals. */
  async replaceRecovery(auth: AccountAuth, recovery: NewRecovery, epoch: number): Promise<void> {
    await this.accountSend(auth, 'POST', '/v1/recovery/replace', { ...recovery, epoch });
  }

  private async accountSend(auth: AccountAuth, method: string, path: string, body?: unknown): Promise<void> {
    const init: RequestInit =
      body === undefined
        ? {}
        : { headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body) };
    const response = await this.accountFetch(auth, method, path, init, 'use');
    if (!response.ok) {
      await this.fail(response);
    }
  }

  async revokePresented(serverOrigin: string, grantId: string, accessToken: string): Promise<void> {
    if (!isHexId(grantId)) {
      throw new Error('Invalid grant id');
    }
    const response = await this.sendAccount(serverOrigin, 'DELETE', `/v1/grants/${grantId}`, '', {}, accessToken);
    if (!response.ok && response.status !== 404) {
      await this.fail(response);
    }
  }

  async listPasskeys(auth: AccountAuth): Promise<PasskeyListResponse> {
    return this.accountJson<PasskeyListResponse>(auth, 'GET', '/v1/web/passkeys');
  }

  async beginPasskeyRegister(auth: AccountAuth): Promise<PasskeyBeginResponse> {
    return this.accountJson<PasskeyBeginResponse>(auth, 'POST', '/v1/web/passkeys/register/begin');
  }

  async finishPasskeyRegister(
    auth: AccountAuth,
    payload: {
      readonly challengeId: string;
      readonly name: string;
      readonly hasPrf: boolean;
      readonly prfSalt?: string;
      readonly wrappedSeed?: string;
      readonly credential: Record<string, unknown>;
    }
  ): Promise<PasskeySummary> {
    return this.accountJson<PasskeySummary>(auth, 'POST', '/v1/web/passkeys/register/finish', {
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(payload),
    });
  }

  async updatePasskeySeed(auth: AccountAuth, passkeyId: string, prfSalt: string, wrappedSeed: string): Promise<void> {
    const response = await this.accountFetch(auth, 'PUT', `/v1/web/passkeys/${passkeyId}/seed`, {
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ prfSalt, wrappedSeed }),
    }, 'use');
    if (!response.ok) {
      await this.fail(response);
    }
  }

  async deletePasskey(auth: AccountAuth, passkeyId: string): Promise<void> {
    const response = await this.accountFetch(auth, 'DELETE', `/v1/web/passkeys/${passkeyId}`, {}, 'use');
    if (!response.ok && response.status !== 404) {
      await this.fail(response);
    }
  }

  async beginPasskeyLogin(serverOrigin: string): Promise<PasskeyBeginResponse> {
    const origin = this.assertBoundOrigin(serverOrigin);
    const response = await this.grants.exchange({
      origin,
      method: 'POST',
      path: '/v1/web/passkeys/login/begin',
      token: null,
      nonceRoute: true,
      sendOidc: true,
    });
    if (!response.ok) {
      await this.fail(response);
    }
    let parsed: unknown;
    try {
      parsed = await response.json();
    } catch {
      throw new ApiError(response.status, 'bad-response');
    }
    if (!isRecord(parsed)) {
      throw new ApiError(response.status, 'bad-response');
    }
    const challengeId = parsed['challengeId'];
    const publicKey = parsed['publicKey'];
    if (typeof challengeId !== 'string' || challengeId.length === 0 || !isRecord(publicKey)) {
      throw new ApiError(response.status, 'bad-response');
    }
    return { challengeId, publicKey };
  }

  async finishPasskeyLogin(
    serverOrigin: string,
    payload: {
      readonly challengeId: string;
      readonly name: string;
      readonly credential: Record<string, unknown>;
    }
  ): Promise<PasskeyLoginFinishResponse> {
    const origin = this.assertBoundOrigin(serverOrigin);
    const response = await this.grants.exchange({
      origin,
      method: 'POST',
      path: '/v1/web/passkeys/login/finish',
      body: JSON.stringify(payload),
      contentType: 'application/json',
      token: null,
      nonceRoute: false,
      sendOidc: true,
      deadlineMs: 15_000,
    });
    if (!response.ok) {
      await this.fail(response);
    }
    let parsed: unknown;
    try {
      parsed = await response.json();
    } catch {
      throw new ApiError(response.status, 'bad-response');
    }
    return parsePasskeyFinish(parsed);
  }

  async listInboxTokens(auth: AccountAuth): Promise<readonly InboxToken[]> {
    const res = await this.accountJson<{ readonly tokens: readonly InboxToken[] }>(auth, 'GET', '/v1/inbox/tokens');
    return res.tokens;
  }

  async createInboxToken(auth: AccountAuth, name: string, kind: InboxTokenKind): Promise<CreatedInboxToken> {
    return this.accountJson<CreatedInboxToken>(auth, 'POST', '/v1/inbox/tokens', {
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ name, kind }),
    });
  }

  async listInbox(auth: AccountAuth, after?: string): Promise<InboxPage> {
    const params = new URLSearchParams();
    if (after) {
      params.set('after', after);
    }
    const query = params.toString();
    const page = await this.accountJson<unknown>(auth, 'GET', query ? `/v1/inbox?${query}` : '/v1/inbox');
    return parseInboxPage(page);
  }

  async deleteInboxItem(auth: AccountAuth, id: string): Promise<void> {
    const response = await this.accountFetch(auth, 'DELETE', `/v1/inbox/${id}`, {}, 'use');
    if (!response.ok && response.status !== 404) {
      await this.fail(response);
    }
  }

  async deleteInboxToken(auth: AccountAuth, tokenId: string): Promise<void> {
    const response = await this.accountFetch(auth, 'DELETE', `/v1/inbox/tokens/${tokenId}`, {}, 'use');
    if (!response.ok && response.status !== 404) {
      await this.fail(response);
    }
  }

  async createShare(
    auth: AccountAuth,
    idHex: string,
    ciphertext: Uint8Array,
    expiresAtSeconds: number,
    oneView: boolean
  ): Promise<string> {
    const res = await this.accountJson<{ readonly id: string }>(auth, 'POST', '/v1/shares', {
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        id: idHex,
        ciphertext: base64UrlEncode(ciphertext),
        expiresAt: expiresAtSeconds,
        oneView,
      }),
    });
    return res.id;
  }

  async getPublicShare(serverOrigin: string, idHex: string): Promise<PublicShareInfo> {
    return this.publicJson<PublicShareInfo>('GET', `${serverOrigin}/v1/shares/${idHex}`, serverOrigin);
  }

  async openPublicShare(serverOrigin: string, idHex: string): Promise<string> {
    const res = await this.publicJson<{ readonly ciphertext: string }>(
      'POST',
      `${serverOrigin}/v1/shares/${idHex}/open`,
      serverOrigin
    );
    return res.ciphertext;
  }

  async listLibraries(auth: AccountAuth): Promise<readonly LibrarySummary[]> {
    const res = await this.accountJson<{ readonly libraries: readonly LibrarySummary[] }>(auth, 'GET', '/v1/libraries');
    return res.libraries;
  }

  async getLibraryHistory(auth: AccountAuth, libraryId: string): Promise<unknown> {
    return this.accountJson<unknown>(auth, 'GET', `/v1/libraries/${libraryId}/history`);
  }

  async getLibraryChanges(auth: AccountAuth, libraryId: string, after: number): Promise<LibraryChangesPage> {
    const params = new URLSearchParams({ after: String(after) });
    return this.accountJson<LibraryChangesPage>(auth, 'GET', `/v1/libraries/${libraryId}/changes?${params.toString()}`);
  }

  private async supportsResumableUpload(serverOrigin: string): Promise<boolean> {
    const known = this.resumableUploadByOrigin.get(serverOrigin);
    if (known !== undefined) {
      return known;
    }
    const info = await this.getInfoForServer(serverOrigin);
    const supported = info.resumableUpload === true;
    this.resumableUploadByOrigin.set(serverOrigin, supported);
    return supported;
  }

  private async uploadResumable(
    auth: AccountAuth,
    fileIdHex: string,
    stored: Blob,
    onProgress?: (doneBytes: number, totalBytes: number) => void,
    base = 0,
    total = stored.size,
    first: UploadProgress | null = null
  ): Promise<void> {
    const path = `/v1/files/${fileIdHex}/upload`;
    let progress: UploadProgress | null = first;
    let failures = 0;
    for (;;) {
      try {
        progress ??= await this.startUpload(auth, path, total);
        while (!progress.done) {
          onProgress?.(progress.offset, total);
          const sentFrom = progress.offset;
          if (sentFrom < base) {
            throw new Error('The sync server went back past the part that was sealed again.');
          }
          const end = nextUploadEnd(sentFrom, total);
          progress = await this.appendUpload(auth, path, sentFrom, stored.slice(sentFrom - base, end - base), total);
          failures = progress.offset > sentFrom ? 0 : failures + 1;
          if (failures > UPLOAD_RETRIES) {
            throw new Error('The sync server is not taking the upload.');
          }
        }
        onProgress?.(total, total);
        return;
      } catch (err) {
        if (!isTransientFailure(err) || failures >= UPLOAD_RETRIES) {
          throw err;
        }
        await sleep(UPLOAD_RETRY_BASE_MS * 2 ** failures);
        failures += 1;
        progress = null;
      }
    }
  }

  private async startUpload(auth: AccountAuth, path: string, length: number): Promise<UploadProgress> {
    const response = await this.accountFetch(auth, 'POST', path, {
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ length }),
    }, 'use');
    if (!response.ok) {
      await this.fail(response);
    }
    return readUploadProgress(await response.json(), length);
  }

  private async appendUpload(
    auth: AccountAuth,
    path: string,
    offset: number,
    piece: Blob,
    length: number
  ): Promise<UploadProgress> {
    const response = await this.accountFetch(auth, 'PATCH', path, {
      headers: { 'Content-Type': 'application/octet-stream', [UPLOAD_OFFSET_HEADER]: String(offset) },
      body: piece,
    }, 'use');
    if (!response.ok && response.status !== UPLOAD_OFFSET_CONFLICT) {
      await this.fail(response);
    }
    return readUploadProgress(await response.json(), length);
  }

  private assertBoundOrigin(expectedOrigin: string): string {
    const current = this.serverConfig.requireOrigin();
    if (current !== expectedOrigin) {
      throw new Error('Sync server changed. Sign in again.');
    }
    return current;
  }

  private withOidcHeader(headers: Record<string, string>, targetOrigin: string): Record<string, string> {
    const token = this.oidc.currentToken(targetOrigin);
    if (!token) {
      return headers;
    }
    return { ...headers, 'Yank-OIDC': token };
  }

  private async accountJson<T>(auth: AccountAuth, method: string, path: string, init?: RequestInit): Promise<T> {
    const response = await this.accountFetch(auth, method, path, init ?? {}, 'use');
    if (!response.ok) {
      await this.fail(response);
    }
    return (await response.json()) as T;
  }

  private async accountFetch(
    auth: AccountAuth,
    method: string,
    pathAndQuery: string,
    init: RequestInit,
    mode: GrantUse
  ): Promise<Response> {
    const origin = this.assertBoundOrigin(auth.serverOrigin);
    const { path, query } = splitQuery(pathAndQuery);
    const token = await this.accessTokenFor(origin, auth.accountId, null, mode);
    const first = await this.sendAccount(origin, method, path, query, init, token);
    if (first.status !== 401) {
      return first;
    }
    const failure = await readApiError(first);
    if (failure.code === 'oidc-required' || failure.code === 'invalid_dpop_proof') {
      if (failure.code === 'oidc-required') {
        this.oidcRequiredHandler?.();
      }
      throw failure;
    }
    const next = await this.accessTokenFor(origin, auth.accountId, token, mode);
    if (next === token) {
      throw failure;
    }
    return this.sendAccount(origin, method, path, query, init, next);
  }

  private async accessTokenFor(
    origin: string,
    accountId: string,
    rejected: string | null,
    mode: GrantUse
  ): Promise<string> {
    try {
      return await this.grants.accessToken(origin, accountId, rejected, mode);
    } catch (err) {
      if (err instanceof ApiError && err.status === 401 && err.code === 'oidc-required') {
        this.oidcRequiredHandler?.();
      }
      throw err;
    }
  }

  private async sendAccount(
    origin: string,
    method: string,
    path: string,
    query: string,
    init: RequestInit,
    token: string
  ): Promise<Response> {
    const proof = await this.grants.proofFor(origin, method, path, token);
    const headers = headersFrom(init.headers);
    headers['Authorization'] = `DPoP ${token}`;
    headers['DPoP'] = proof;
    const oidcToken = this.oidc.currentToken(origin);
    if (oidcToken) {
      headers['Yank-OIDC'] = oidcToken;
    }
    const suffix = query ? `?${query}` : '';
    return syncFetch(`${origin}${path}${suffix}`, origin, {
      ...init,
      method,
      headers,
    });
  }

  private async sendDetached(
    detached: DetachedAccountAuth,
    method: string,
    path: string,
    init: RequestInit
  ): Promise<Response> {
    const proof = await this.grants.proofFor(detached.serverOrigin, method, path, detached.accessToken);
    const headers = headersFrom(init.headers);
    headers['Authorization'] = `DPoP ${detached.accessToken}`;
    headers['DPoP'] = proof;
    if (detached.oidcToken) {
      headers['Yank-OIDC'] = detached.oidcToken;
    }
    return syncFetch(`${detached.serverOrigin}${path}`, detached.serverOrigin, {
      ...init,
      method,
      headers,
    });
  }

  private async publicJson<T>(method: string, url: string, expectedOrigin: string, init?: RequestInit): Promise<T> {
    const response = await syncFetch(url, expectedOrigin, { ...init, method });
    if (!response.ok) {
      await this.fail(response);
    }
    return (await response.json()) as T;
  }

  private async fail(response: Response): Promise<never> {
    const error = await readApiError(response);
    if (error.status === 401 && error.code === 'oidc-required') {
      this.oidcRequiredHandler?.();
    }
    throw error;
  }
}

function splitQuery(pathAndQuery: string): { readonly path: string; readonly query: string } {
  const mark = pathAndQuery.indexOf('?');
  if (mark < 0) {
    return { path: pathAndQuery, query: '' };
  }
  return { path: pathAndQuery.slice(0, mark), query: pathAndQuery.slice(mark + 1) };
}

function headersFrom(init: HeadersInit | undefined): Record<string, string> {
  const headers: Record<string, string> = {};
  if (!init) {
    return headers;
  }
  if (init instanceof Headers) {
    init.forEach((value, key) => {
      headers[key] = value;
    });
    return headers;
  }
  if (Array.isArray(init)) {
    for (const pair of init) {
      headers[pair[0]] = pair[1];
    }
    return headers;
  }
  for (const key of Object.keys(init)) {
    const value = init[key];
    if (value !== undefined) {
      headers[key] = value;
    }
  }
  return headers;
}

function parseDeviceList(value: unknown): DeviceList {
  if (!isRecord(value) || !Array.isArray(value['devices'])) {
    throw new Error('Invalid device list');
  }
  const devices: DeviceEntry[] = [];
  for (const entry of value['devices']) {
    const device = parseDeviceEntry(entry);
    if (device) {
      devices.push(device);
    }
  }
  const epoch = value['epoch'];
  const recoverySetAt = value['recoverySetAt'];
  return {
    epoch: typeof epoch === 'number' && Number.isInteger(epoch) && epoch >= 0 ? epoch : 0,
    recoveryData: parseRecoveryData(value['recoveryData']),
    recoverySetAt: isUnixTime(recoverySetAt) && recoverySetAt > 0 ? recoverySetAt : null,
    devices,
  };
}

function parseRecoveryData(value: unknown): RecoveryData | null {
  if (!isRecord(value)) {
    return null;
  }
  const { handle, key, sealKey, mac } = value;
  if (typeof handle !== 'string' || typeof key !== 'string' || typeof sealKey !== 'string' || typeof mac !== 'string') {
    return null;
  }
  return { handle, key, sealKey, mac };
}

function parseDeviceWrap(value: unknown): DeviceWrap {
  if (!isRecord(value) || typeof value['epoch'] !== 'number' || typeof value['wrapped'] !== 'string') {
    throw new ApiError(200, 'bad-response');
  }
  const sender = value['sender'];
  if (
    !isRecord(sender) ||
    typeof sender['thumbprint'] !== 'string' ||
    typeof sender['wrapKey'] !== 'string' ||
    !isStringArray(sender['macs']) ||
    typeof sender['name'] !== 'string' ||
    (sender['kind'] !== 'app' && sender['kind'] !== 'browser')
  ) {
    throw new ApiError(200, 'bad-response');
  }
  return {
    epoch: value['epoch'],
    wrapped: value['wrapped'],
    sender: {
      thumbprint: sender['thumbprint'],
      wrapKey: sender['wrapKey'],
      macs: sender['macs'],
      name: sender['name'],
      kind: sender['kind'],
    },
  };
}

function parseDeviceEntry(value: unknown): DeviceEntry | null {
  if (!isRecord(value)) {
    return null;
  }
  const id = value['id'];
  const name = value['name'];
  const kind = value['kind'];
  const createdAt = value['createdAt'];
  const lastUsedAt = value['lastUsedAt'];
  const lastSeenAt = value['lastSeenAt'];
  const current = value['current'];
  if (typeof id !== 'string' || id.length === 0 || typeof name !== 'string' || name.length === 0) {
    return null;
  }
  if (typeof kind !== 'string' || !isUnixTime(createdAt) || !isUnixTime(lastUsedAt) || !isUnixTime(lastSeenAt) || typeof current !== 'boolean') {
    return null;
  }
  return {
    id,
    name,
    kind,
    createdAt,
    lastUsedAt,
    lastSeenAt,
    current,
    requestHash: optionalString(value['requestHash']),
    thumbprint: optionalString(value['thumbprint']),
    wrapKey: optionalString(value['wrapKey']),
    mac: optionalString(value['mac']),
    wrapPending: value['wrapPending'] === true,
  };
}

function parsePasskeyFinish(value: unknown): PasskeyLoginFinishResponse {
  if (!isRecord(value)) {
    throw new ApiError(200, 'bad-response');
  }
  const status = value['status'];
  if (status === 'pairing-required') {
    const reason = value['reason'];
    const accountId = value['accountId'];
    const passkeyId = value['passkeyId'];
    const credentialId = value['credentialId'];
    const hasPrf = value['hasPrf'];
    if (
      (reason !== 'no-prf' && reason !== 'unwrapped') ||
      !isHexId(accountId) ||
      !isHexId(passkeyId) ||
      typeof credentialId !== 'string' ||
      credentialId.length === 0 ||
      typeof hasPrf !== 'boolean'
    ) {
      throw new ApiError(200, 'bad-response');
    }
    return { status, reason, accountId, passkeyId, credentialId, hasPrf };
  }
  if (status !== 'ok') {
    throw new ApiError(200, 'bad-response');
  }
  const accountId = value['accountId'];
  const passkeyId = value['passkeyId'];
  const credentialId = value['credentialId'];
  const prfSalt = value['prfSalt'];
  const wrappedSeed = value['wrappedSeed'];
  if (
    !isHexId(accountId) ||
    !isHexId(passkeyId) ||
    typeof credentialId !== 'string' ||
    credentialId.length === 0 ||
    typeof prfSalt !== 'string' ||
    prfSalt.length === 0 ||
    typeof wrappedSeed !== 'string' ||
    wrappedSeed.length === 0
  ) {
    throw new ApiError(200, 'bad-response');
  }
  const issued = readTokenFields(value, true);
  if (!issued.refreshToken) {
    throw new ApiError(200, 'bad-response');
  }
  return {
    status,
    accountId,
    passkeyId,
    credentialId,
    prfSalt,
    wrappedSeed,
    accessToken: issued.accessToken,
    refreshToken: issued.refreshToken,
    expiresIn: issued.expiresIn,
    grantId: issued.grantId,
  };
}

function isHexId(value: unknown): value is string {
  return typeof value === 'string' && /^[0-9a-f]{32}$/.test(value);
}

function isStringArray(value: unknown): value is readonly string[] {
  return Array.isArray(value) && value.every((item) => typeof item === 'string');
}

function optionalString(value: unknown): string | null {
  return typeof value === 'string' && value.length > 0 ? value : null;
}

function isUnixTime(value: unknown): value is number {
  return typeof value === 'number' && Number.isFinite(value);
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

function parseInboxPage(value: unknown): InboxPage {
  if (!isRecord(value)) {
    throw new Error('Invalid inbox page');
  }
  const itemsRaw = value['items'];
  const next = value['next'];
  const more = value['more'];
  if (!Array.isArray(itemsRaw) || typeof next !== 'string' || typeof more !== 'boolean') {
    throw new Error('Invalid inbox page');
  }
  const items: InboxListItem[] = [];
  for (const entry of itemsRaw) {
    const item = parseInboxListItem(entry);
    if (!item) {
      console.warn('Skipping an inbox listing entry that has no id.');
      continue;
    }
    items.push(item);
  }
  return { items, next, more };
}

function parseInboxListItem(value: unknown): InboxListItem | null {
  if (!isRecord(value)) {
    return null;
  }
  const id = value['id'];
  const enc = value['enc'];
  const ciphertext = value['ciphertext'];
  const receivedAt = value['receivedAt'];
  if (typeof id !== 'string' || id.length === 0 || typeof enc !== 'string' || typeof ciphertext !== 'string') {
    return null;
  }
  if (typeof receivedAt !== 'number' || !Number.isFinite(receivedAt)) {
    return null;
  }
  const item: InboxListItem = { id, enc, ciphertext, receivedAt };
  const source = listedInboxField(value, 'source');
  const kind = listedInboxField(value, 'kind');
  if (source === undefined && kind === undefined) {
    return item;
  }
  return {
    ...item,
    ...(source !== undefined ? { source } : {}),
    ...(kind !== undefined ? { kind } : {}),
  };
}

function listedInboxField(record: Record<string, unknown>, key: 'source' | 'kind'): string | undefined {
  if (!Object.prototype.hasOwnProperty.call(record, key)) {
    return undefined;
  }
  const value = record[key];
  if (value === undefined || value === null) {
    return undefined;
  }
  return typeof value === 'string' ? value : '';
}
