// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Injectable, computed, inject, signal } from '@angular/core';
import {
  base64UrlDecode,
  hexEncode,
  normalizeServerAddress,
  randomBytes,
  toBuffer,
  utf8Decode,
  utf8Encode,
} from '../crypto/bytes';
import {
  attachPrfEval,
  buildCreationOptions,
  buildRequestOptions,
  clientRpId,
  extractPrfResult,
  passkeyPrfEvalInput,
  serializeCredential,
  signalAcceptedPasskeys,
  unwrapSeedWithPrf,
  wrapSeedWithPrf,
} from '../crypto/passkey';
import {
  AccountKeys,
  FIXED_RECORD_ID,
  FIXED_RECORD_ID_HEX,
  PairingAck,
  PairingHelloState,
  PairingRequestState,
  createPairingHello,
  createScanOffer,
  createPairingRequest,
  deriveAccountKeys,
  openPairingAck,
  openPairingResponse,
  openRecord,
  sealRecord,
} from '../crypto/protocol';
import { GrantScope, PasskeySummary, canonicalJsonString, detectBrowserName } from '../models/sync.models';
import { GrantService, type EstablishedGrant } from './grant.service';
import type { StoredGrant } from '../crypto/device-store';
import { KeyChainCollector } from './key-chain-collector.service';
import { OidcService } from './oidc.service';
import { WrapKeyService } from './wrap-key.service';
import { ServerConfigService, validateSyncServerOrigin } from './server-config.service';
import { AccountAuth, ApiError, SyncApiService } from './sync-api.service';

const insecureSignInMessage = 'Sign in needs HTTPS, or HTTP on this computer.';
const framedPageMessage = 'Open Yank in its own browser tab to sign in.';
const returnRouteStorageKey = 'yank.returnRoute';
const allowedReturnRoutes: ReadonlySet<string> = new Set(['/history', '/saved', '/devices']);
const pendingWritesBeforeRevokeMs = 5_000;

export function sanitizeReturnRoute(url: string | null | undefined): string | null {
  if (!url) {
    return null;
  }
  const path = url.split(/[?#]/, 1)[0];
  return allowedReturnRoutes.has(path) ? path : null;
}

export interface ActiveSession {
  readonly serverOrigin: string;
  readonly keys: AccountKeys;
  readonly grantId: string;
  readonly scope: GrantScope;
  readonly sessionName: string;
  readonly passkeyId?: string;
}

export interface PendingPasskeyUnlock {
  readonly serverOrigin: string;
  readonly reason: 'no-prf' | 'rotated' | 'unwrapped' | 'browser-no-prf';
  readonly accountId: string;
  readonly passkeyId: string;
  readonly credentialId: string;
  readonly hasPrf: boolean;
}

export type BoundPairingRequest = PairingRequestState & {
  readonly serverOrigin: string;
};

export type BoundPairingHello = PairingHelloState & {
  readonly serverOrigin: string;
};

export type BoundScanOffer = BoundPairingHello & {
  /** What the QR code holds: the sync server address and the code after `#`. */
  readonly link: string;
};

export type PairingProgress =
  | { readonly state: 'waiting' }
  | { readonly state: 'check'; readonly digits: string }
  | { readonly state: 'paired' };

export type PasskeySignInResult =
  | { readonly outcome: 'signed-in' }
  | { readonly outcome: 'cancelled' }
  | { readonly outcome: 'pairing-required'; readonly pending: PendingPasskeyUnlock };

export interface PasskeyRegisterResult {
  readonly passkey: PasskeySummary;
  readonly prfWrapped: boolean;
}

function bytesToStandardBase64(bytes: Uint8Array): string {
  let binary = '';
  for (let i = 0; i < bytes.byteLength; i++) {
    binary += String.fromCharCode(bytes[i]);
  }
  return btoa(binary);
}

@Injectable({ providedIn: 'root' })
export class AuthService {
  private readonly api = inject(SyncApiService);
  private readonly grants = inject(GrantService);
  private readonly collector = inject(KeyChainCollector);
  private readonly wrapKeys = inject(WrapKeyService);
  private readonly serverConfig = inject(ServerConfigService);
  private readonly oidc = inject(OidcService);
  private readonly sessionState = signal<ActiveSession | null>(null);
  private readonly readyState = signal(false);
  private readonly sessionNoticeState = signal<string | null>(null);
  private readonly suggestPasskeyState = signal(false);
  private returnRouteState: string | null = null;

  private pendingPasskey: PendingPasskeyUnlock | null = null;
  private pendingPrfOutput: Uint8Array<ArrayBuffer> | null = null;
  private signOutGeneration = 0;

  readonly session = this.sessionState.asReadonly();
  readonly ready = this.readyState.asReadonly();
  readonly isSignedIn = computed(() => this.sessionState() !== null);
  readonly sessionNotice = this.sessionNoticeState.asReadonly();
  readonly suggestPasskey = this.suggestPasskeyState.asReadonly();

  private readonly signOutChannel = openSignOutChannel();

  constructor() {
    this.signOutChannel?.addEventListener('message', (event: MessageEvent) => {
      this.onRemoteSignOut(event.data);
    });
    this.grants.setUpdated((address, grant) => {
      const active = this.sessionState();
      if (!active || normalizeServerAddress(active.serverOrigin) !== address) {
        return;
      }
      if (active.keys.accountHeader !== grant.accountId) {
        return;
      }
      if (
        active.grantId === grant.grantId &&
        active.scope === grant.scope &&
        (active.passkeyId ?? null) === grant.passkeyId &&
        active.sessionName === grant.name
      ) {
        return;
      }
      this.sessionState.set({
        ...active,
        grantId: grant.grantId,
        scope: grant.scope,
        sessionName: grant.name,
        passkeyId: grant.passkeyId ?? undefined,
      });
    });
    this.grants.setRejected((address, accountId) => {
      this.signOutMatching(address, accountId);
    });
    this.api.setMovedHandler((origin, accountId) => {
      const active = this.sessionState();
      if (active && active.serverOrigin === origin && active.keys.accountHeader === accountId) {
        void this.signOut(false, false, true, true, 'Your account key changed on another device. Sign in again to continue.');
      }
    });
    this.api.setOidcRequiredHandler(() => {
      this.oidc.clearToken();
      if (this.sessionState() !== null) {
        void this.signOut(false, false, false, false, 'Your single sign-on session expired. Sign in again to continue.');
      }
    });
    this.serverConfig.onOriginChange((_next, previous) => {
      if (previous !== null) {
        this.clearReturnUrl();
      }
      this.sessionNoticeState.set(null);
      void this.signOut(false, false, false, false);
    });
  }

  get authHeaders(): AccountAuth | null {
    const active = this.sessionState();
    if (!active || active.serverOrigin !== this.serverConfig.origin()) {
      return null;
    }
    return {
      serverOrigin: active.serverOrigin,
      accountId: active.keys.accountHeader,
    };
  }

  clearPendingPasskey(): void {
    this.pendingPasskey = null;
    if (this.pendingPrfOutput) {
      this.pendingPrfOutput.fill(0);
      this.pendingPrfOutput = null;
    }
  }

  setSessionNotice(message: string | null): void {
    this.sessionNoticeState.set(message);
  }

  dismissPasskeySuggestion(): void {
    this.suggestPasskeyState.set(false);
  }

  rememberReturnUrl(url: string | null | undefined): void {
    const clean = sanitizeReturnRoute(url);
    if (!clean) {
      return;
    }
    this.returnRouteState = clean;
    try {
      window.sessionStorage.setItem(returnRouteStorageKey, clean);
    } catch (err) {
      console.warn('Could not store return route.', err);
    }
  }

  peekReturnUrl(): string | null {
    if (this.returnRouteState) {
      return this.returnRouteState;
    }
    try {
      const stored = sanitizeReturnRoute(window.sessionStorage.getItem(returnRouteStorageKey));
      if (stored) {
        this.returnRouteState = stored;
      }
      return stored;
    } catch (err) {
      console.warn('Could not read return route.', err);
      return null;
    }
  }

  clearReturnUrl(): void {
    this.returnRouteState = null;
    try {
      window.sessionStorage.removeItem(returnRouteStorageKey);
    } catch (err) {
      console.warn('Could not clear return route.', err);
    }
  }

  consumeReturnUrl(): string {
    const target = this.peekReturnUrl() ?? '/history';
    this.clearReturnUrl();
    return target;
  }

  async restore(): Promise<boolean> {
    await this.oidc.handleCallbackIfPresent();
    this.readyState.set(true);
    return this.sessionState() !== null;
  }

  async signInWithPasskey(): Promise<PasskeySignInResult> {
    const signOutGeneration = this.signOutGeneration;
    const serverOrigin = this.requireSafeSignInOrigin();
    this.clearPendingPasskey();

    let begin;
    try {
      begin = await this.api.beginPasskeyLogin(serverOrigin);
    } catch (err) {
      throw this.mapSignInError(err, 'Could not start passkey sign-in.');
    }
    const rpId = clientRpId();
    const prfInput = await passkeyPrfEvalInput();
    const publicKey = buildRequestOptions(begin.publicKey, rpId, prfInput);

    let rawCredential: Credential | null;
    try {
      rawCredential = await navigator.credentials.get({ publicKey });
    } catch (err) {
      if (isWebAuthnCancel(err)) {
        return { outcome: 'cancelled' };
      }
      if (err instanceof DOMException && (err.name === 'NotSupportedError' || err.name === 'ConstraintError')) {
        throw new Error('This authenticator cannot verify your identity. Use a pairing code instead.');
      }
      if (err instanceof DOMException && err.name === 'SecurityError') {
        throw new Error('Passkeys require HTTPS or localhost.');
      }
      throw new Error('Could not complete passkey sign-in.');
    }
    if (!(rawCredential instanceof PublicKeyCredential)) {
      return { outcome: 'cancelled' };
    }

    const prf = extractPrfResult(rawCredential);
    const encoded = serializeCredential(rawCredential);
    const sessionName = detectBrowserName();

    let finish;
    const captured: {
      sessionGrant: StoredGrant | null;
      presented: { readonly grantId: string; readonly accessToken: string } | null;
    } = { sessionGrant: null, presented: null };
    try {
      finish = await this.grants.withGrantLock(serverOrigin, async () => {
        const done = await this.api.finishPasskeyLogin(serverOrigin, {
          challengeId: begin.challengeId,
          name: sessionName,
          credential: encoded,
        });
        if (done.status !== 'ok') {
          return done;
        }
        captured.presented = { grantId: done.grantId, accessToken: done.accessToken };
        if (!prf.output) {
          await this.revokePresented(serverOrigin, done.grantId, done.accessToken);
          this.oidc.clearToken();
          return done;
        }
        captured.sessionGrant = await this.grants.saveSessionHeld(
          serverOrigin,
          done.accountId,
          {
            accessToken: done.accessToken,
            refreshToken: done.refreshToken,
            expiresIn: done.expiresIn,
            grantId: done.grantId,
          },
          done.passkeyId,
          sessionName
        );
        return done;
      });
    } catch (err) {
      prf.output?.fill(0);
      if (captured.sessionGrant) {
        await this.revokeIssued(serverOrigin, captured.sessionGrant);
        this.oidc.clearToken();
      } else if (captured.presented) {
        await this.revokePresented(serverOrigin, captured.presented.grantId, captured.presented.accessToken);
        this.oidc.clearToken();
      }
      throw this.mapSignInError(err, 'Could not verify passkey with the server.');
    }

    if (finish.status === 'pairing-required') {
      const pending: PendingPasskeyUnlock = {
        serverOrigin,
        reason: finish.reason,
        accountId: finish.accountId,
        passkeyId: finish.passkeyId,
        credentialId: finish.credentialId,
        hasPrf: finish.hasPrf,
      };
      this.pendingPasskey = pending;
      if (finish.hasPrf && prf.output) {
        this.pendingPrfOutput = prf.output;
      } else {
        prf.output?.fill(0);
      }
      return { outcome: 'pairing-required', pending };
    }

    if (!prf.output) {
      const pending: PendingPasskeyUnlock = {
        serverOrigin,
        reason: 'browser-no-prf',
        accountId: finish.accountId,
        passkeyId: finish.passkeyId,
        credentialId: finish.credentialId,
        hasPrf: false,
      };
      this.pendingPasskey = pending;
      return { outcome: 'pairing-required', pending };
    }

    const prfOutput = prf.output;
    const credentialId = base64UrlDecode(finish.credentialId);
    let keys: AccountKeys | null = null;
    let established: EstablishedGrant | null = null;
    let collectedChain = false;
    try {
      let seed: Uint8Array<ArrayBuffer>;
      try {
        seed = await unwrapSeedWithPrf(finish.wrappedSeed, finish.prfSalt, prfOutput, finish.accountId, credentialId);
      } catch {
        throw new Error('Could not unlock account keys with this passkey.');
      }
      keys = await deriveAccountKeys(seed);
      if (keys.accountHeader !== finish.accountId) {
        throw new Error('Could not unlock account keys with this passkey.');
      }
      try {
        await this.verifyAccountMarker(keys, { serverOrigin, accountId: keys.accountHeader });
      } catch {
        throw new Error('Could not verify your account with this passkey.');
      }
      const newChain = await this.collector.collect({ serverOrigin, accountId: keys.accountHeader }, keys);
      if (newChain) {
        const newKeys = await deriveAccountKeys(newChain);
        wipeKeys(keys);
        keys = newKeys;
        collectedChain = true;
      }
      if (this.serverConfig.origin() !== serverOrigin) {
        throw new Error('Sync server changed during sign-in.');
      }
      try {
        established = await this.grants.establish(serverOrigin, keys, sessionName, finish.passkeyId);
      } catch (err) {
        throw this.mapAuthorityError(err);
      }
      captured.sessionGrant = null;
      if (this.serverConfig.origin() !== serverOrigin) {
        throw new Error('Sync server changed during sign-in.');
      }
      const stored = established.grant;
      if (stored.accountId !== keys.accountHeader || stored.scope !== 'account') {
        throw new Error('Could not sign in.');
      }
      if (signOutGeneration !== this.signOutGeneration) {
        throw new Error('Sign-in was cancelled.');
      }
      this.sessionState.set({
        serverOrigin,
        keys,
        grantId: stored.grantId,
        scope: stored.scope,
        sessionName: stored.name,
        passkeyId: stored.passkeyId ?? finish.passkeyId,
      });
      this.sessionNoticeState.set(null);
      this.suggestPasskeyState.set(false);
      if (collectedChain) {
        await this.storeCollectedChain(finish.passkeyId, credentialId, keys, prfOutput);
      }
      return { outcome: 'signed-in' };
    } catch (err) {
      if (established?.issued) {
        await this.revokeIssued(serverOrigin, established.grant);
        this.oidc.clearToken();
      } else if (captured.sessionGrant) {
        await this.revokeIssued(serverOrigin, captured.sessionGrant);
        this.oidc.clearToken();
      } else {
        await this.revokePresented(serverOrigin, finish.grantId, finish.accessToken);
        this.oidc.clearToken();
      }
      if (keys) {
        wipeKeys(keys);
      }
      throw err instanceof Error ? err : new Error('Could not sign in.');
    } finally {
      prfOutput.fill(0);
    }
  }

  /** Puts the chain this sign-in collected under the passkey, so the next sign-in starts from it, then clears the wrap. */
  private async storeCollectedChain(
    passkeyId: string,
    credentialId: Uint8Array,
    keys: AccountKeys,
    prfOutput: Uint8Array
  ): Promise<void> {
    const headers = this.authHeaders;
    if (!headers) {
      return;
    }
    try {
      await this.uploadPasskeyChain(headers, passkeyId, credentialId, keys, prfOutput);
      await this.api.acknowledgeWrap(headers);
    } catch (err) {
      console.warn('Could not store the new account key under the passkey.', err);
    }
  }

  private async uploadPasskeyChain(
    headers: AccountAuth,
    passkeyId: string,
    credentialId: Uint8Array,
    keys: AccountKeys,
    prfOutput: Uint8Array
  ): Promise<void> {
    const wrapped = await wrapSeedWithPrf(keys.chain, prfOutput, keys.accountHeader, credentialId);
    await this.api.updatePasskeySeed(headers, passkeyId, wrapped.prfSalt, wrapped.wrappedSeed);
  }

  async registerPasskey(name: string): Promise<PasskeyRegisterResult | null> {
    const serverOrigin = this.requireSafeSignInOrigin();
    const active = this.sessionState();
    const headers = this.authHeaders;
    if (!active || !headers || active.serverOrigin !== serverOrigin) {
      throw new Error('Sign in before adding a passkey.');
    }

    const begin = await this.api.beginPasskeyRegister(headers);
    const rpId = clientRpId();
    const prfInput = await passkeyPrfEvalInput();
    const publicKey = buildCreationOptions(begin.publicKey, rpId, prfInput);

    let rawCredential: Credential | null;
    try {
      rawCredential = await navigator.credentials.create({ publicKey });
    } catch (err) {
      if (isWebAuthnCancel(err)) {
        return null;
      }
      if (err instanceof DOMException && err.name === 'InvalidStateError') {
        throw new Error('A passkey from this authenticator is already registered.');
      }
      if (err instanceof DOMException && (err.name === 'NotSupportedError' || err.name === 'ConstraintError')) {
        throw new Error('This authenticator cannot verify your identity. Use an authenticator with a PIN or biometrics.');
      }
      if (err instanceof DOMException && err.name === 'SecurityError') {
        throw new Error('Passkeys require HTTPS or localhost.');
      }
      throw new Error('Could not create passkey.');
    }
    if (!(rawCredential instanceof PublicKeyCredential)) {
      return null;
    }

    const prf = extractPrfResult(rawCredential);
    const encoded = serializeCredential(rawCredential);
    const encodedId = typeof encoded['id'] === 'string' ? encoded['id'] : rawCredential.id;
    const credentialIdBytes = new Uint8Array(rawCredential.rawId);

    let prfSalt: string | undefined;
    let wrappedSeed: string | undefined;
    let prfWrapped = false;

    if (prf.output) {
      try {
        const wrapped = await wrapSeedWithPrf(
          active.keys.chain,
          prf.output,
          active.keys.accountHeader,
          credentialIdBytes
        );
        prfSalt = wrapped.prfSalt;
        wrappedSeed = wrapped.wrappedSeed;
        prfWrapped = true;
      } finally {
        prf.output.fill(0);
      }
    }

    let passkey: PasskeySummary | null = null;
    try {
      passkey = await this.api.finishPasskeyRegister(headers, {
        challengeId: begin.challengeId,
        name,
        hasPrf: prf.enabled || prfWrapped,
        prfSalt,
        wrappedSeed,
        credential: encoded,
      });
    } catch (err) {
      if (err instanceof ApiError && err.status === 409) {
        throw new Error('This passkey is already registered.');
      }
      let reconciled: PasskeySummary | undefined;
      try {
        const list = await this.api.listPasskeys(headers);
        reconciled = list.passkeys.find((item) => item.credentialId === encodedId);
        await this.reconcileManagerPasskeys(list.userId, list.passkeys);
      } catch {
        throw new Error('Could not confirm passkey registration with the server. Refresh and try again.');
      }
      if (reconciled) {
        passkey = reconciled;
        prfWrapped = reconciled.hasWrappedSeed;
      } else {
        if (err instanceof ApiError) {
          if (err.status === 429) {
            throw new Error('Passkey limit reached. Revoke an unused passkey first.');
          }
          if (err.status === 423) {
            throw new Error('This account is temporarily frozen.');
          }
          if (err.status === 413) {
            throw new Error('This authenticator response is too large to store.');
          }
        }
        throw new Error('Could not register passkey on the server.');
      }
    }

    if (!prfWrapped && prf.enabled) {
      const followUpOutput = await this.evaluatePrfOnCredential(rawCredential.rawId, rpId, prfInput);
      if (followUpOutput) {
        try {
          const wrapped = await wrapSeedWithPrf(
            active.keys.chain,
            followUpOutput,
            active.keys.accountHeader,
            credentialIdBytes
          );
          await this.api.updatePasskeySeed(headers, passkey.id, wrapped.prfSalt, wrapped.wrappedSeed);
          prfWrapped = true;
          passkey = { ...passkey, hasPrf: true, hasWrappedSeed: true, seedInvalidated: false };
        } catch (wrapErr) {
          console.warn('Could not store wrapped key for passkey.', wrapErr);
        } finally {
          followUpOutput.fill(0);
        }
      }
    }

    this.suggestPasskeyState.set(false);
    return { passkey, prfWrapped };
  }

  async beginPairing(pairingCodeText: string): Promise<BoundPairingRequest> {
    const serverOrigin = this.requireSafeSignInOrigin();
    const serverAddress = normalizeServerAddress(serverOrigin);
    const nowSeconds = Math.floor(Date.now() / 1000);
    const request = await createPairingRequest(pairingCodeText, serverAddress, nowSeconds);
    try {
      await this.api.postPairingRequest(serverOrigin, request.pairingIdHex, request.message);
    } catch (err) {
      request.mlkemSeed.fill(0);
      throw this.mapSignInError(err, 'Could not start pairing.');
    }
    return { ...request, serverOrigin };
  }

  async pollPairing(request: BoundPairingRequest, signal?: AbortSignal): Promise<'waiting' | 'paired'> {
    const messages = await this.fetchOpenPairing(request, signal);
    if (messages.length === 0) {
      return 'waiting';
    }
    if (messages.length !== 1) {
      throw new Error('Unexpected pairing response.');
    }
    const seed = await openPairingResponse(messages[0], request, Math.floor(Date.now() / 1000));
    await this.completePairing(request.serverOrigin, seed, request.requestHash);
    return 'paired';
  }

  async beginPairing2(linkCode: string): Promise<BoundPairingHello> {
    const serverOrigin = this.requireSafeSignInOrigin();
    const serverAddress = normalizeServerAddress(serverOrigin);
    const nowSeconds = Math.floor(Date.now() / 1000);
    const thumbprint = await this.grants.deviceKeyThumbprint(serverOrigin);
    const wrapKey = (await this.wrapKeys.pair(serverOrigin)).publicKeyBytes;
    const hello = await createPairingHello(linkCode, serverAddress, nowSeconds, thumbprint, 'web', detectBrowserName(), wrapKey);
    return this.postHello(serverOrigin, hello);
  }

  async beginScanSignIn(): Promise<BoundScanOffer> {
    const serverOrigin = this.requireSafeSignInOrigin();
    const serverAddress = normalizeServerAddress(serverOrigin);
    const nowSeconds = Math.floor(Date.now() / 1000);
    const thumbprint = await this.grants.deviceKeyThumbprint(serverOrigin);
    const wrapKey = (await this.wrapKeys.pair(serverOrigin)).publicKeyBytes;
    const offer = await createScanOffer(serverAddress, nowSeconds, thumbprint, 'web', detectBrowserName(), wrapKey);
    const bound = await this.postHello(serverOrigin, offer.hello);
    return { ...bound, link: `${serverOrigin}/pair#${offer.code}` };
  }

  private async postHello(serverOrigin: string, hello: PairingHelloState): Promise<BoundPairingHello> {
    try {
      await this.api.postPairingRequest(serverOrigin, hello.pairingIdHex, hello.message);
    } catch (err) {
      hello.mlkemSeed.fill(0);
      throw this.mapSignInError(err, 'Could not start pairing.');
    }
    return { ...hello, serverOrigin };
  }

  async pollPairing2(hello: BoundPairingHello, signal?: AbortSignal): Promise<PairingProgress> {
    const messages = await this.fetchOpenPairing(hello, signal);
    const nowSeconds = Math.floor(Date.now() / 1000);
    let ack: PairingAck | null = null;
    const others: Uint8Array<ArrayBuffer>[] = [];
    for (const message of messages) {
      const found = await openPairingAck(message, hello, nowSeconds);
      if (found === null) {
        others.push(message);
      } else {
        ack = found;
      }
    }
    if (ack === null) {
      return { state: 'waiting' };
    }
    if (others.length === 0) {
      return { state: 'check', digits: ack.digits };
    }
    if (others.length !== 1) {
      throw new Error('Unexpected pairing response.');
    }
    const trustedSender = hello.codeMaker === 'guest' ? ack.hostPublicKey : undefined;
    const seed = await openPairingResponse(others[0], hello, nowSeconds, trustedSender);
    await this.completePairing(hello.serverOrigin, seed, hello.requestHash);
    return { state: 'paired' };
  }

  private async fetchOpenPairing(
    request: { readonly serverOrigin: string; readonly expires: number; readonly pairingIdHex: string },
    signal?: AbortSignal
  ): Promise<Uint8Array<ArrayBuffer>[]> {
    const serverOrigin = this.requireSafeSignInOrigin();
    if (request.serverOrigin !== serverOrigin) {
      throw new Error('Sync server changed during pairing.');
    }
    if (Math.floor(Date.now() / 1000) >= request.expires) {
      throw new Error('Pairing code expired.');
    }
    const messages = await this.api.fetchPairing(serverOrigin, 'response', request.pairingIdHex, signal);
    return messages.map((message) => base64UrlDecode(message));
  }

  private async completePairing(serverOrigin: string, seed: Uint8Array<ArrayBuffer>, requestHash: Uint8Array): Promise<void> {
    const hadPendingPasskey = this.pendingPasskey !== null;
    await this.unlockWithSeed(serverOrigin, seed, requestHash);
    await this.rewrapPendingPasskeyIfReady();
    this.sessionNoticeState.set(null);
    if (!hadPendingPasskey) {
      this.suggestPasskeyState.set(true);
    }
  }

  async signOut(
    revokeOnServer = true,
    clearOidc = false,
    discardStored = true,
    notifyTabs = true,
    notice?: string,
    afterPendingWrites?: Promise<unknown>
  ): Promise<void> {
    this.signOutGeneration += 1;
    this.clearPendingPasskey();
    this.suggestPasskeyState.set(false);
    if (notice !== undefined) {
      this.sessionNoticeState.set(notice);
    }
    const active = this.sessionState();
    const oidcToken = active ? this.oidc.currentToken(active.serverOrigin) : null;
    const detached =
      active && revokeOnServer ? this.api.snapshotDetachedAuth(active.serverOrigin, active.grantId) : null;
    this.sessionState.set(null);
    if (active) {
      wipeKeys(active.keys);
    }
    if (clearOidc) {
      this.oidc.clearToken();
    }
    if (active && notifyTabs) {
      this.announceSignOut(active.serverOrigin, active.grantId, clearOidc);
    }
    let revokeGrant: StoredGrant | null = null;
    if (active && revokeOnServer) {
      try {
        const stored = await this.grants.current(active.serverOrigin);
        if (stored && stored.grantId === active.grantId) {
          revokeGrant = stored;
        }
      } catch (err) {
        console.warn('Could not read the stored sign-in before revoking.', err);
      }
    }
    if (active && discardStored) {
      try {
        await this.grants.discard(active.serverOrigin, active.grantId);
      } catch (err) {
        console.warn('Could not clear the stored sign-in.', err);
      }
    }
    if (active && revokeOnServer) {
      const origin = active.serverOrigin;
      const grantId = active.grantId;
      const revokeAuth = revokeGrant
        ? { serverOrigin: origin, accessToken: revokeGrant.accessToken, oidcToken }
        : detached;
      void (async () => {
        if (afterPendingWrites) {
          let timer: ReturnType<typeof setTimeout> | undefined;
          try {
            await Promise.race([
              afterPendingWrites,
              new Promise<void>((resolve) => {
                timer = setTimeout(() => {
                  console.warn('Timed out waiting for pending writes before revoking session.');
                  resolve();
                }, pendingWritesBeforeRevokeMs);
              }),
            ]);
          } catch {
            console.warn('Could not finish pending writes before revoking session.');
          } finally {
            clearTimeout(timer);
          }
        }
        if (!revokeAuth) {
          return;
        }
        try {
          await this.api.revokeGrantDetached(revokeAuth, grantId, revokeGrant);
        } catch {
          console.warn('Could not end the web session on the server.');
        }
      })();
    }
  }

  private mapSignInError(err: unknown, fallback: string): Error {
    if (err instanceof ApiError) {
      if (err.status === 401 && err.code === 'oidc-required') {
        return new Error('Sign in with your identity provider first.');
      }
      if (err.status === 403 && err.code === 'forbidden') {
        if (this.oidc.config() !== null) {
          this.oidc.clearToken('Your account is not allowed to use this server.');
          return new Error('Your account is not allowed to use this server.');
        }
        return new Error('This client origin is not allowed by the sync server.');
      }
      if (err.status === 403 && err.code === 'device-not-approved') {
        return new Error('This account only lets approved devices in. Approve this browser from Devices on one of your devices.');
      }
      if (err.status === 429) {
        return new Error('Too many attempts. Wait a moment and try again.');
      }
      if (err.status === 423) {
        return new Error('This account is temporarily frozen.');
      }
      if (err.status === 410) {
        return new Error('This account has moved to a new account key.');
      }
      if (err.code === 'invalid_dpop_proof' || err.code === 'use_dpop_nonce') {
        return new Error('Could not prove this browser to the server. Try again.');
      }
      if (err.status === 401) {
        return new Error('Passkey sign-in failed. This passkey may have been revoked or does not match.');
      }
    }
    return err instanceof Error ? err : new Error(fallback);
  }

  private async reconcileManagerPasskeys(
    defaultUserId: string,
    list: readonly PasskeySummary[]
  ): Promise<void> {
    const byUser = new Map<string, string[]>();
    if (defaultUserId) {
      byUser.set(defaultUserId, []);
    }
    for (const pk of list) {
      const bucket = byUser.get(pk.userId) ?? [];
      bucket.push(pk.credentialId);
      byUser.set(pk.userId, bucket);
    }
    for (const [userId, ids] of byUser.entries()) {
      await signalAcceptedPasskeys(userId, ids);
    }
  }

  private async evaluatePrfOnCredential(
    credentialRawId: ArrayBuffer,
    rpId: string,
    prfInput: Uint8Array
  ): Promise<Uint8Array<ArrayBuffer> | null> {
    const requestOptions: PublicKeyCredentialRequestOptions = {
      challenge: toBuffer(randomBytes(32)),
      rpId,
      allowCredentials: [{ type: 'public-key', id: credentialRawId }],
      userVerification: 'required',
    };
    attachPrfEval(requestOptions, prfInput);
    try {
      const assertion = await navigator.credentials.get({ publicKey: requestOptions });
      if (!(assertion instanceof PublicKeyCredential)) {
        return null;
      }
      return extractPrfResult(assertion).output;
    } catch {
      return null;
    }
  }

  /**
   * Switches this tab to a longer key chain that was just made or collected, and stores it under the passkey that
   * signed this tab in. Returns false when that passkey still holds the old chain, which can no longer sign in.
   */
  async adoptKeyChain(chain: Uint8Array<ArrayBuffer>): Promise<boolean> {
    const active = this.sessionState();
    if (!active) {
      return true;
    }
    const keys = await deriveAccountKeys(chain);
    if (keys.accountHeader !== active.keys.accountHeader) {
      wipeKeys(keys);
      throw new Error('The new key belongs to another account.');
    }
    this.sessionState.set({ ...active, keys });
    active.keys.chain.fill(0);
    return this.rewrapActivePasskey(active.passkeyId, keys);
  }

  private async rewrapActivePasskey(passkeyId: string | undefined, keys: AccountKeys): Promise<boolean> {
    const headers = this.authHeaders;
    if (!passkeyId || !headers) {
      return true;
    }
    try {
      const list = await this.api.listPasskeys(headers);
      const passkey = list.passkeys.find((item) => item.id === passkeyId);
      if (!passkey?.hasPrf) {
        return true;
      }
      const credentialId = base64UrlDecode(passkey.credentialId);
      const output = await this.evaluatePrfOnCredential(
        toBuffer(credentialId),
        clientRpId(),
        await passkeyPrfEvalInput()
      );
      if (!output) {
        return false;
      }
      try {
        await this.uploadPasskeyChain(headers, passkey.id, credentialId, keys, output);
        return true;
      } finally {
        output.fill(0);
      }
    } catch (err) {
      console.warn('Could not update the passkey for the new key.', err);
      return false;
    }
  }

  private async rewrapPendingPasskeyIfReady(): Promise<void> {
    const pending = this.pendingPasskey;
    const prfOutput = this.pendingPrfOutput;
    this.pendingPasskey = null;
    this.pendingPrfOutput = null;
    if (!pending || !prfOutput) {
      return;
    }
    try {
      const active = this.sessionState();
      const headers = this.authHeaders;
      if (
        !active ||
        !headers ||
        active.serverOrigin !== pending.serverOrigin ||
        active.keys.accountHeader !== pending.accountId
      ) {
        return;
      }
      const wrapped = await wrapSeedWithPrf(
        active.keys.chain,
        prfOutput,
        active.keys.accountHeader,
        base64UrlDecode(pending.credentialId)
      );
      await this.api.updatePasskeySeed(headers, pending.passkeyId, wrapped.prfSalt, wrapped.wrappedSeed);
    } catch (err) {
      console.warn('Could not re-wrap passkey after pairing.', err);
    } finally {
      prfOutput.fill(0);
    }
  }

  private async unlockWithSeed(
    serverOrigin: string,
    seed: Uint8Array<ArrayBuffer>,
    pairingRequestHash: Uint8Array | null
  ): Promise<void> {
    const signOutGeneration = this.signOutGeneration;
    const currentOrigin = this.requireSafeSignInOrigin();
    if (currentOrigin !== serverOrigin) {
      seed.fill(0);
      throw new Error('Sync server changed during sign-in.');
    }
    const keys = await deriveAccountKeys(seed);
    const sessionName = detectBrowserName();
    let established: EstablishedGrant | null = null;
    try {
      try {
        established = await this.grants.establish(serverOrigin, keys, sessionName, null);
      } catch (err) {
        throw this.mapAuthorityError(err);
      }
      const auth: AccountAuth = { serverOrigin, accountId: keys.accountHeader };
      try {
        await this.verifyAccountMarker(keys, auth);
      } catch {
        throw new Error('No account was found for this key on this server.');
      }
      if (pairingRequestHash) {
        try {
          await this.registerPairedDevice(keys, auth, sessionName, pairingRequestHash);
        } catch (err) {
          throw registerFailure(err);
        }
      }
      if (this.serverConfig.origin() !== serverOrigin) {
        throw new Error('Sync server changed during sign-in.');
      }
      const stored = established.grant;
      if (stored.accountId !== keys.accountHeader || stored.scope !== 'account') {
        throw new Error('Could not sign in.');
      }
      if (signOutGeneration !== this.signOutGeneration) {
        throw new Error('Sign-in was cancelled.');
      }
      this.sessionState.set({
        serverOrigin,
        keys,
        grantId: stored.grantId,
        scope: stored.scope,
        sessionName: stored.name,
      });
    } catch (err) {
      if (established?.issued) {
        await this.revokeIssued(serverOrigin, established.grant);
        this.oidc.clearToken();
      }
      wipeKeys(keys);
      throw err;
    }
  }

  private requireSafeSignInOrigin(): string {
    if (isFramedPage()) {
      throw new Error(framedPageMessage);
    }
    if (!signInPageAllowed()) {
      throw new Error(insecureSignInMessage);
    }
    const serverOrigin = this.serverConfig.origin();
    if (!serverOrigin) {
      throw new Error('Enter your sync server address first.');
    }
    const validated = validateSyncServerOrigin(serverOrigin);
    if (!validated.ok) {
      throw new Error(validated.message);
    }
    return validated.origin;
  }

  private signOutMatching(address: string, accountId: string): void {
    const active = this.sessionState();
    if (!active || normalizeServerAddress(active.serverOrigin) !== address || active.keys.accountHeader !== accountId) {
      return;
    }
    void this.signOut(false, true, false, true, 'This browser was signed out. Sign in again to continue.');
  }

  private onRemoteSignOut(data: unknown): void {
    if (!isRecord(data)) {
      return;
    }
    const address = data['address'];
    const grantId = data['grantId'];
    if (typeof address !== 'string' || typeof grantId !== 'string') {
      return;
    }
    const active = this.sessionState();
    if (!active) {
      this.signOutGeneration += 1;
      return;
    }
    if (normalizeServerAddress(active.serverOrigin) !== address || active.grantId !== grantId) {
      return;
    }
    void this.signOut(false, data['clearOidc'] === true, false, false, 'You signed out in another tab.');
  }

  private announceSignOut(serverOrigin: string, grantId: string, clearOidc: boolean): void {
    this.signOutChannel?.postMessage({
      address: normalizeServerAddress(serverOrigin),
      grantId,
      clearOidc,
    });
  }

  private async revokeIssued(serverOrigin: string, grant: StoredGrant): Promise<void> {
    try {
      await this.api.revokePresented(serverOrigin, grant.grantId, grant.accessToken);
    } catch (err) {
      console.warn('Could not end the unused web session.', err);
    }
    try {
      await this.grants.forget(serverOrigin, grant);
    } catch (err) {
      console.warn('Could not clear the stored sign-in.', err);
    }
  }

  private async revokePresented(serverOrigin: string, grantId: string, accessToken: string): Promise<void> {
    try {
      await this.api.revokePresented(serverOrigin, grantId, accessToken);
    } catch (err) {
      console.warn('Could not end the unused web session.', err);
    }
  }

  private mapAuthorityError(err: unknown): Error {
    if (err instanceof ApiError) {
      if (err.status === 401 && err.code === 'oidc-required') {
        return new Error('Sign in with your identity provider first.');
      }
      if (err.status === 403 && err.code === 'forbidden') {
        if (this.oidc.config() !== null) {
          this.oidc.clearToken('Your account is not allowed to use this server.');
          return new Error('Your account is not allowed to use this server.');
        }
        return new Error('This client origin is not allowed by the sync server.');
      }
      if (err.code === 'invalid_dpop_proof' || err.code === 'use_dpop_nonce') {
        return new Error('Could not prove this browser to the server. Try again.');
      }
      if ((err.status === 400 && err.code === 'invalid_grant') || err.status === 401 || err.status === 404) {
        return new Error('No account was found for this key on this server.');
      }
      if (err.status === 410) {
        return new Error('This account has moved to a new account key.');
      }
      if (err.status === 429) {
        return new Error('Too many attempts. Wait a moment and try again.');
      }
      if (err.status === 423) {
        return new Error('This account is temporarily frozen.');
      }
    }
    return err instanceof Error ? err : new Error('Could not reach the sync server.');
  }

  private async verifyAccountMarker(keys: AccountKeys, auth: AccountAuth): Promise<void> {
    const markerRecord = await this.api.getRecord(auth, 'account', FIXED_RECORD_ID_HEX);
    if (markerRecord.position <= 0) {
      throw new Error('Invalid account marker');
    }
    const plain = await openRecord(
      base64UrlDecode(markerRecord.salt),
      base64UrlDecode(markerRecord.ciphertext),
      keys.accountId,
      keys.dataKeys,
      'account',
      FIXED_RECORD_ID
    );
    const parsed = JSON.parse(utf8Decode(plain)) as { readonly v?: unknown };
    if (parsed.v !== 1) {
      throw new Error('Unsupported account marker version');
    }
  }

  private async registerPairedDevice(
    keys: AccountKeys,
    auth: AccountAuth,
    name: string,
    requestHash: Uint8Array
  ): Promise<void> {
    const deviceId = randomBytes(16);
    const nowSec = Math.floor(Date.now() / 1000);
    const platform = 'web';
    const item = {
      v: 1,
      id: bytesToStandardBase64(deviceId),
      name: { value: name, changedAt: nowSec },
      platform: { value: platform, changedAt: nowSec },
      pushHandle: { value: null, changedAt: nowSec },
      requestHash: { value: bytesToStandardBase64(requestHash), changedAt: nowSec },
    };
    const envelope = { files: {}, item, v: 1 };
    const sealed = await sealRecord(
      utf8Encode(canonicalJsonString(envelope)),
      keys.accountId,
      keys.dataKey,
      'devices',
      deviceId
    );
    await this.api.putRecord(auth, 'devices', hexEncode(deviceId), sealed.writeSalt, sealed.ciphertext, null);
  }
}

function isFramedPage(): boolean {
  try {
    return window.top !== window.self;
  } catch {
    return true;
  }
}

function isWebAuthnCancel(err: unknown): boolean {
  return err instanceof DOMException && (err.name === 'NotAllowedError' || err.name === 'AbortError');
}

function wipeKeys(keys: AccountKeys): void {
  keys.chain.fill(0);
  keys.authorityKey.fill(0);
  for (const dataKey of keys.dataKeys) {
    dataKey.fill(0);
  }
  keys.pushKey.fill(0);
  keys.inboxKey.fill(0);
  keys.xwingSeed.fill(0);
}

function signInPageAllowed(): boolean {
  const protocol = window.location.protocol;
  if (protocol === 'https:') {
    return true;
  }
  if (protocol !== 'http:') {
    return false;
  }
  const host = window.location.hostname.toLowerCase().replace(/^\[|\]$/g, '');
  return host === 'localhost' || host === '127.0.0.1' || host === '::1';
}

function registerFailure(err: unknown): Error {
  if (err instanceof ApiError) {
    if (err.status === 401 || err.status === 404) {
      return new Error('No account was found for this key on this server.');
    }
    if (err.status === 410) {
      return new Error('This account has moved to a new account key.');
    }
    if (err.status === 429) {
      return new Error('Too many attempts. Wait a moment and try again.');
    }
    if (err.status === 423) {
      return new Error('This account is temporarily frozen.');
    }
    return new Error('Could not register this browser.');
  }
  if (err instanceof Error) {
    return err;
  }
  return new Error('Could not register this browser.');
}

function openSignOutChannel(): BroadcastChannel | null {
  if (typeof BroadcastChannel === 'undefined') {
    return null;
  }
  try {
    return new BroadcastChannel('yank-sign-out');
  } catch {
    return null;
  }
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}
