// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Injectable, computed, inject, signal } from '@angular/core';
import { base64UrlDecode, base64UrlEncode, randomBytes, toBuffer, utf8Decode, utf8Encode } from '../crypto/bytes';
import { sha256 } from '../crypto/primitives';
import { OidcServerConfig } from '../models/sync.models';
import { ServerConfigService, isLoopbackHostname } from './server-config.service';

const OIDC_TX_STORAGE_KEY = 'yank.oidc.tx';
const OIDC_TRUSTED_STORAGE_KEY = 'yank.oidc.trusted';
const OIDC_TX_TTL_MS = 10 * 60 * 1000;
const OIDC_EXPIRY_LEEWAY_SEC = 30;
const OIDC_CLOCK_SKEW_SEC = 60;

export interface TrustedOidcProvider {
  readonly serverOrigin: string;
  readonly issuer: string;
  readonly clientId: string;
  readonly authorizationOrigin: string;
  readonly tokenOrigin: string;
  readonly jwksOrigin: string;
}

export interface DiscoveredOidcProvider {
  readonly serverOrigin: string;
  readonly issuer: string;
  readonly clientId: string;
  readonly authorizationEndpoint: string;
  readonly tokenEndpoint: string;
  readonly jwksUri: string;
  readonly authorizationOrigin: string;
  readonly tokenOrigin: string;
  readonly jwksOrigin: string;
  readonly crossOriginHosts: readonly string[];
}

export type OidcTrustState =
  | 'none'
  | 'loading'
  | 'trusted'
  | 'untrusted-first-use'
  | 'changed'
  | 'error';

interface PendingOidcTx {
  readonly state: string;
  readonly challengeId: string;
  readonly nonce: string;
  readonly verifier: string;
  readonly issuer: string;
  readonly clientId: string;
  readonly tokenEndpoint: string;
  readonly jwksUri: string;
  readonly redirectUri: string;
  readonly serverOrigin: string;
  readonly createdAt: number;
}

interface DiscoveryDocument {
  readonly issuer?: unknown;
  readonly authorization_endpoint?: unknown;
  readonly token_endpoint?: unknown;
  readonly jwks_uri?: unknown;
}

interface JwkKey extends JsonWebKey {
  readonly kid?: string;
  readonly use?: string;
  readonly alg?: string;
  readonly crv?: string;
}

interface JwksDocument {
  readonly keys?: readonly unknown[];
}

function validateOidcIssuer(raw: unknown): { readonly issuer: string; readonly origin: string; readonly allowLoopbackHttp: boolean } | null {
  if (typeof raw !== 'string' || !raw.trim()) {
    return null;
  }
  const trimmed = raw.trim();
  let parsed: URL;
  try {
    parsed = new URL(trimmed);
  } catch {
    return null;
  }
  if (parsed.username || parsed.password || parsed.search || parsed.hash || trimmed.includes('#')) {
    return null;
  }
  const allowLoopbackHttp = parsed.protocol === 'http:' && isLoopbackHostname(parsed.hostname);
  if (parsed.protocol !== 'https:' && !allowLoopbackHttp) {
    return null;
  }
  return { issuer: trimmed, origin: parsed.origin, allowLoopbackHttp };
}

function validateOidcEndpoint(raw: unknown, allowLoopbackHttp: boolean): { readonly url: string; readonly origin: string } | null {
  if (typeof raw !== 'string' || !raw.trim()) {
    return null;
  }
  let parsed: URL;
  try {
    parsed = new URL(raw);
  } catch {
    return null;
  }
  if (parsed.username || parsed.password || parsed.hash) {
    return null;
  }
  if (parsed.protocol === 'https:') {
    return { url: parsed.toString(), origin: parsed.origin };
  }
  if (parsed.protocol === 'http:' && allowLoopbackHttp && isLoopbackHostname(parsed.hostname)) {
    return { url: parsed.toString(), origin: parsed.origin };
  }
  return null;
}

function decodeJwtSegment(segment: string): Record<string, unknown> | null {
  try {
    const bytes = base64UrlDecode(segment);
    const parsed = JSON.parse(utf8Decode(bytes)) as unknown;
    return typeof parsed === 'object' && parsed !== null && !Array.isArray(parsed)
      ? (parsed as Record<string, unknown>)
      : null;
  } catch {
    return null;
  }
}

async function fetchNoRedirect(url: string, init: RequestInit): Promise<Response> {
  const expectedOrigin = new URL(url).origin;
  const response = await fetch(url, {
    ...init,
    credentials: 'omit',
    cache: 'no-store',
    referrerPolicy: 'no-referrer',
    redirect: 'error',
  });
  if (response.redirected) {
    throw new Error('Unexpected redirect during identity request.');
  }
  if (response.url) {
    let actualOrigin: string;
    try {
      actualOrigin = new URL(response.url).origin;
    } catch {
      throw new Error('Unexpected response destination during identity request.');
    }
    if (actualOrigin !== expectedOrigin) {
      throw new Error('Unexpected redirect during identity request.');
    }
  }
  return response;
}

function jwsAlgorithmParams(alg: string): {
  readonly kty: string;
  readonly importAlgo: RsaHashedImportParams | EcKeyImportParams | AlgorithmIdentifier;
  readonly verifyAlgo: AlgorithmIdentifier | RsaPssParams | EcdsaParams;
  readonly curve?: string;
} | null {
  switch (alg) {
    case 'RS256':
      return { kty: 'RSA', importAlgo: { name: 'RSASSA-PKCS1-v1_5', hash: 'SHA-256' }, verifyAlgo: 'RSASSA-PKCS1-v1_5' };
    case 'RS384':
      return { kty: 'RSA', importAlgo: { name: 'RSASSA-PKCS1-v1_5', hash: 'SHA-384' }, verifyAlgo: 'RSASSA-PKCS1-v1_5' };
    case 'RS512':
      return { kty: 'RSA', importAlgo: { name: 'RSASSA-PKCS1-v1_5', hash: 'SHA-512' }, verifyAlgo: 'RSASSA-PKCS1-v1_5' };
    case 'PS256':
      return { kty: 'RSA', importAlgo: { name: 'RSA-PSS', hash: 'SHA-256' }, verifyAlgo: { name: 'RSA-PSS', saltLength: 32 } };
    case 'PS384':
      return { kty: 'RSA', importAlgo: { name: 'RSA-PSS', hash: 'SHA-384' }, verifyAlgo: { name: 'RSA-PSS', saltLength: 48 } };
    case 'PS512':
      return { kty: 'RSA', importAlgo: { name: 'RSA-PSS', hash: 'SHA-512' }, verifyAlgo: { name: 'RSA-PSS', saltLength: 64 } };
    case 'ES256':
      return { kty: 'EC', curve: 'P-256', importAlgo: { name: 'ECDSA', namedCurve: 'P-256' }, verifyAlgo: { name: 'ECDSA', hash: 'SHA-256' } };
    case 'ES384':
      return { kty: 'EC', curve: 'P-384', importAlgo: { name: 'ECDSA', namedCurve: 'P-384' }, verifyAlgo: { name: 'ECDSA', hash: 'SHA-384' } };
    case 'ES512':
      return { kty: 'EC', curve: 'P-521', importAlgo: { name: 'ECDSA', namedCurve: 'P-521' }, verifyAlgo: { name: 'ECDSA', hash: 'SHA-512' } };
    case 'EdDSA':
      return { kty: 'OKP', curve: 'Ed25519', importAlgo: 'Ed25519', verifyAlgo: 'Ed25519' };
    default:
      return null;
  }
}

async function verifyIdTokenJwt(
  jwt: string,
  expected: {
    readonly issuer: string;
    readonly clientId: string;
    readonly nonce: string;
    readonly jwksUri: string;
  }
): Promise<{ readonly exp: number }> {
  const parts = jwt.split('.');
  if (parts.length !== 3 || !parts[0] || !parts[1] || !parts[2]) {
    throw new Error('Identity token format is invalid.');
  }
  const header = decodeJwtSegment(parts[0]);
  const payload = decodeJwtSegment(parts[1]);
  if (!header || !payload) {
    throw new Error('Identity token could not be decoded.');
  }
  const alg = typeof header['alg'] === 'string' ? header['alg'] : '';
  const algoSpec = jwsAlgorithmParams(alg);
  if (!algoSpec) {
    throw new Error('Identity token uses an unsupported signature algorithm.');
  }
  const kid = typeof header['kid'] === 'string' ? header['kid'] : undefined;

  const jwksRes = await fetchNoRedirect(expected.jwksUri, { method: 'GET' });
  if (!jwksRes.ok) {
    throw new Error('Could not fetch identity provider signing keys.');
  }
  const jwks = (await jwksRes.json()) as JwksDocument;
  if (!Array.isArray(jwks.keys) || jwks.keys.length === 0) {
    throw new Error('Identity provider returned no signing keys.');
  }

  const candidates = jwks.keys.filter((item): item is JwkKey => {
    if (typeof item !== 'object' || item === null) {
      return false;
    }
    const key = item as JwkKey;
    if (key.kty !== algoSpec.kty) {
      return false;
    }
    if (key.use && key.use !== 'sig') {
      return false;
    }
    if (key.alg && key.alg !== alg) {
      return false;
    }
    if (algoSpec.curve && key.crv && key.crv !== algoSpec.curve) {
      return false;
    }
    if (kid !== undefined && key.kid !== undefined && key.kid !== kid) {
      return false;
    }
    return true;
  });
  const matchedCandidates = kid !== undefined
    ? candidates.filter((key) => key.kid === kid)
    : candidates;
  const keysToTry = matchedCandidates.length > 0 ? matchedCandidates : candidates;

  const signingInput = toBuffer(utf8Encode(`${parts[0]}.${parts[1]}`));
  const signature = toBuffer(base64UrlDecode(parts[2]));
  let verified = false;
  for (const jwk of keysToTry) {
    try {
      const cryptoKey = await crypto.subtle.importKey('jwk', jwk, algoSpec.importAlgo, false, ['verify']);
      const ok = await crypto.subtle.verify(algoSpec.verifyAlgo, cryptoKey, signature, signingInput);
      if (ok) {
        verified = true;
        break;
      }
    } catch {
      // Try next candidate signing key.
    }
  }
  if (!verified) {
    throw new Error('Identity token signature verification failed.');
  }

  if (payload['iss'] !== expected.issuer) {
    throw new Error('Identity token issuer did not match.');
  }
  if (typeof payload['sub'] !== 'string' || !payload['sub'].trim()) {
    throw new Error('Identity token is missing a subject.');
  }
  if (payload['nonce'] !== expected.nonce) {
    throw new Error('Identity token nonce did not match.');
  }

  const rawAud = payload['aud'];
  const audiences: string[] =
    typeof rawAud === 'string'
      ? [rawAud]
      : Array.isArray(rawAud) && rawAud.every((entry): entry is string => typeof entry === 'string')
        ? rawAud
        : [];
  if (audiences.length === 0 || !audiences.every((aud) => aud === expected.clientId)) {
    throw new Error('Identity token audience did not match.');
  }
  const azp = payload['azp'];
  if (audiences.length > 1 && azp !== expected.clientId) {
    throw new Error('Identity token authorized party did not match.');
  }
  if (azp !== undefined && azp !== expected.clientId) {
    throw new Error('Identity token authorized party did not match.');
  }

  const nowSec = Date.now() / 1000;
  const exp = payload['exp'];
  if (typeof exp !== 'number' || !Number.isFinite(exp) || nowSec >= exp) {
    throw new Error('Identity token is expired.');
  }
  const iat = payload['iat'];
  if (typeof iat !== 'number' || !Number.isFinite(iat) || iat > nowSec + OIDC_CLOCK_SKEW_SEC) {
    throw new Error('Identity token issue time is invalid.');
  }
  const nbf = payload['nbf'];
  if (nbf !== undefined && (typeof nbf !== 'number' || !Number.isFinite(nbf) || nowSec + OIDC_CLOCK_SKEW_SEC < nbf)) {
    throw new Error('Identity token is not active yet.');
  }
  return { exp };
}

function matchesTrusted(pinned: TrustedOidcProvider, discovered: DiscoveredOidcProvider): boolean {
  return (
    pinned.serverOrigin === discovered.serverOrigin &&
    pinned.issuer === discovered.issuer &&
    pinned.clientId === discovered.clientId &&
    pinned.authorizationOrigin === discovered.authorizationOrigin &&
    pinned.tokenOrigin === discovered.tokenOrigin &&
    pinned.jwksOrigin === discovered.jwksOrigin
  );
}

@Injectable({ providedIn: 'root' })
export class OidcService {
  private readonly serverConfig = inject(ServerConfigService);

  private readonly configState = signal<OidcServerConfig | null>(null);
  private readonly discoveredState = signal<DiscoveredOidcProvider | null>(null);
  private readonly pinnedState = signal<TrustedOidcProvider | null>(null);
  private readonly trustStateSignal = signal<OidcTrustState>('none');
  private readonly tokenState = signal<string | null>(null);
  private readonly tokenOriginState = signal<string | null>(null);
  private readonly expiresAtState = signal<number | null>(null);
  private readonly errorState = signal<string | null>(null);
  private readonly busyState = signal(false);
  private callbackHandled = false;
  private inspectGeneration = 0;

  readonly config = this.configState.asReadonly();
  readonly discovered = this.discoveredState.asReadonly();
  readonly pinned = this.pinnedState.asReadonly();
  readonly trustState = this.trustStateSignal.asReadonly();
  readonly error = this.errorState.asReadonly();
  readonly busy = this.busyState.asReadonly();

  readonly isAuthenticated = computed(() => {
    const token = this.tokenState();
    const boundOrigin = this.tokenOriginState();
    const activeOrigin = this.serverConfig.origin();
    if (!token || !boundOrigin || !activeOrigin || boundOrigin !== activeOrigin) {
      return false;
    }
    const exp = this.expiresAtState();
    return exp === null || Date.now() / 1000 < exp - OIDC_EXPIRY_LEEWAY_SEC;
  });

  readonly requiresSignIn = computed(() => {
    const state = this.trustStateSignal();
    if (state === 'none') {
      return false;
    }
    if (state !== 'trusted') {
      return true;
    }
    return !this.isAuthenticated();
  });

  constructor() {
    this.serverConfig.onOriginChange(() => {
      this.clearAll();
    });
  }

  currentToken(forServerOrigin: string): string | null {
    const token = this.tokenState();
    const boundOrigin = this.tokenOriginState();
    if (!token || !boundOrigin || boundOrigin !== forServerOrigin) {
      return null;
    }
    const exp = this.expiresAtState();
    if (exp !== null && Date.now() / 1000 >= exp - OIDC_EXPIRY_LEEWAY_SEC) {
      this.tokenState.set(null);
      this.tokenOriginState.set(null);
      this.expiresAtState.set(null);
      return null;
    }
    return token;
  }

  async inspectServerConfig(serverOrigin: string, config: OidcServerConfig | null): Promise<void> {
    const generation = ++this.inspectGeneration;
    const prev = this.configState();
    if (
      prev &&
      (!config || prev.issuer !== config.issuer || prev.clientId !== config.clientId || this.tokenOriginState() !== serverOrigin)
    ) {
      this.clearToken();
    }
    this.configState.set(config);
    this.discoveredState.set(null);
    const pinned = this.loadTrustedProvider(serverOrigin);
    this.pinnedState.set(pinned);

    if (!config) {
      this.trustStateSignal.set('none');
      this.errorState.set(null);
      return;
    }

    const issuerCheck = validateOidcIssuer(config.issuer);
    const clientId = typeof config.clientId === 'string' ? config.clientId.trim() : '';
    if (!issuerCheck || !clientId) {
      this.trustStateSignal.set('error');
      this.errorState.set('The sync server advertised an invalid identity provider configuration.');
      return;
    }

    this.trustStateSignal.set('loading');
    this.errorState.set(null);
    try {
      const discoveryUrl = `${issuerCheck.issuer.replace(/\/+$/, '')}/.well-known/openid-configuration`;
      const res = await fetchNoRedirect(discoveryUrl, { method: 'GET' });
      if (generation !== this.inspectGeneration) {
        return;
      }
      if (!res.ok) {
        throw new Error('Could not reach the identity provider.');
      }
      const doc = (await res.json()) as DiscoveryDocument;
      if (typeof doc.issuer !== 'string' || doc.issuer !== issuerCheck.issuer) {
        throw new Error('Identity provider issuer mismatch.');
      }
      const authEp = validateOidcEndpoint(doc.authorization_endpoint, issuerCheck.allowLoopbackHttp);
      const tokenEp = validateOidcEndpoint(doc.token_endpoint, issuerCheck.allowLoopbackHttp);
      const jwksEp = validateOidcEndpoint(doc.jwks_uri, issuerCheck.allowLoopbackHttp);
      if (!authEp || !tokenEp || !jwksEp) {
        throw new Error('Identity provider discovery document is incomplete.');
      }

      const crossOriginSet = new Set<string>();
      for (const epOrigin of [authEp.origin, tokenEp.origin, jwksEp.origin]) {
        if (epOrigin !== issuerCheck.origin) {
          crossOriginSet.add(epOrigin);
        }
      }
      const discovered: DiscoveredOidcProvider = {
        serverOrigin,
        issuer: issuerCheck.issuer,
        clientId,
        authorizationEndpoint: authEp.url,
        tokenEndpoint: tokenEp.url,
        jwksUri: jwksEp.url,
        authorizationOrigin: authEp.origin,
        tokenOrigin: tokenEp.origin,
        jwksOrigin: jwksEp.origin,
        crossOriginHosts: [...crossOriginSet],
      };

      if (generation !== this.inspectGeneration) {
        return;
      }
      this.discoveredState.set(discovered);
      if (!pinned) {
        this.trustStateSignal.set('untrusted-first-use');
      } else if (matchesTrusted(pinned, discovered)) {
        this.trustStateSignal.set('trusted');
      } else {
        this.clearToken();
        this.trustStateSignal.set('changed');
      }
    } catch (err) {
      if (generation !== this.inspectGeneration) {
        return;
      }
      this.trustStateSignal.set('error');
      this.errorState.set(err instanceof Error ? err.message : 'Could not verify the identity provider.');
    }
  }

  forgetTrustedProvider(serverOrigin: string): void {
    this.removeTrustedProvider(serverOrigin);
    this.pinnedState.set(null);
    this.clearToken();
    if (this.discoveredState()?.serverOrigin === serverOrigin) {
      this.trustStateSignal.set('untrusted-first-use');
    }
  }

  async approveAndStartLogin(serverOrigin: string): Promise<void> {
    const discovered = this.discoveredState();
    if (!discovered || discovered.serverOrigin !== serverOrigin) {
      throw new Error('Identity provider details are not ready.');
    }
    const trusted: TrustedOidcProvider = {
      serverOrigin,
      issuer: discovered.issuer,
      clientId: discovered.clientId,
      authorizationOrigin: discovered.authorizationOrigin,
      tokenOrigin: discovered.tokenOrigin,
      jwksOrigin: discovered.jwksOrigin,
    };
    this.saveTrustedProvider(trusted);
    this.pinnedState.set(trusted);
    this.trustStateSignal.set('trusted');
    await this.startLogin(serverOrigin);
  }

  clearToken(message?: string): void {
    this.tokenState.set(null);
    this.tokenOriginState.set(null);
    this.expiresAtState.set(null);
    if (message !== undefined) {
      this.errorState.set(message);
    }
  }

  clearAll(): void {
    this.inspectGeneration++;
    this.configState.set(null);
    this.discoveredState.set(null);
    this.pinnedState.set(null);
    this.trustStateSignal.set('none');
    this.tokenState.set(null);
    this.tokenOriginState.set(null);
    this.expiresAtState.set(null);
    this.errorState.set(null);
    this.busyState.set(false);
  }

  async startLogin(serverOrigin: string): Promise<void> {
    this.errorState.set(null);
    const pinned = this.loadTrustedProvider(serverOrigin);
    const discovered = this.discoveredState();
    if (
      this.trustStateSignal() !== 'trusted' ||
      !pinned ||
      !discovered ||
      !matchesTrusted(pinned, discovered)
    ) {
      const err = new Error('Confirm the identity provider before signing in.');
      this.errorState.set(err.message);
      throw err;
    }
    this.busyState.set(true);
    try {
      const challengeRes = await fetchNoRedirect(`${serverOrigin}/v1/web/oidc/challenge`, {
        method: 'POST',
      });
      if (!challengeRes.ok) {
        throw new Error('Could not start sign-in with the sync server.');
      }
      const challengeBody = (await challengeRes.json()) as {
        readonly challengeId?: unknown;
        readonly nonce?: unknown;
      };
      if (
        typeof challengeBody.challengeId !== 'string' ||
        !challengeBody.challengeId ||
        typeof challengeBody.nonce !== 'string' ||
        !challengeBody.nonce
      ) {
        throw new Error('The sync server returned an invalid sign-in challenge.');
      }

      const state = base64UrlEncode(randomBytes(32));
      const verifier = base64UrlEncode(randomBytes(32));
      const challenge = base64UrlEncode(await sha256(utf8Encode(verifier)));
      const redirectUri = `${window.location.origin}/`;

      const tx: PendingOidcTx = {
        state,
        challengeId: challengeBody.challengeId,
        nonce: challengeBody.nonce,
        verifier,
        issuer: discovered.issuer,
        clientId: discovered.clientId,
        tokenEndpoint: discovered.tokenEndpoint,
        jwksUri: discovered.jwksUri,
        redirectUri,
        serverOrigin,
        createdAt: Date.now(),
      };
      window.sessionStorage.setItem(OIDC_TX_STORAGE_KEY, JSON.stringify(tx));

      const authUrl = new URL(discovered.authorizationEndpoint);
      authUrl.searchParams.set('response_type', 'code');
      authUrl.searchParams.set('client_id', discovered.clientId);
      authUrl.searchParams.set('redirect_uri', redirectUri);
      authUrl.searchParams.set('scope', 'openid email profile');
      authUrl.searchParams.set('state', state);
      authUrl.searchParams.set('nonce', challengeBody.nonce);
      authUrl.searchParams.set('code_challenge', challenge);
      authUrl.searchParams.set('code_challenge_method', 'S256');
      window.location.assign(authUrl.toString());
    } catch (err) {
      this.busyState.set(false);
      this.errorState.set(err instanceof Error ? err.message : 'Could not start sign-in.');
      throw err;
    }
  }

  async handleCallbackIfPresent(): Promise<void> {
    if (this.callbackHandled) {
      return;
    }
    const params = new URLSearchParams(window.location.search);
    const code = params.get('code');
    const state = params.get('state');
    const error = params.get('error');
    const callbackIss = params.get('iss');
    if (!code && !state && !error) {
      this.callbackHandled = true;
      return;
    }
    this.callbackHandled = true;

    params.delete('code');
    params.delete('state');
    params.delete('error');
    params.delete('error_description');
    params.delete('iss');
    params.delete('session_state');
    const remaining = params.toString();
    const cleanedUrl = `${window.location.pathname}${remaining ? `?${remaining}` : ''}${window.location.hash}`;
    window.history.replaceState(null, '', cleanedUrl);

    const rawTx = window.sessionStorage.getItem(OIDC_TX_STORAGE_KEY);
    window.sessionStorage.removeItem(OIDC_TX_STORAGE_KEY);
    if (!rawTx) {
      this.errorState.set('Sign-in session expired. Try again.');
      return;
    }
    let tx: PendingOidcTx;
    try {
      tx = JSON.parse(rawTx) as PendingOidcTx;
    } catch {
      this.errorState.set('Sign-in session expired. Try again.');
      return;
    }
    if (
      error ||
      !code ||
      !state ||
      state !== tx.state ||
      !tx.challengeId ||
      !tx.nonce ||
      !tx.jwksUri ||
      Date.now() - tx.createdAt > OIDC_TX_TTL_MS
    ) {
      this.errorState.set('Single sign-on did not complete. Try again.');
      return;
    }
    if (callbackIss !== null && callbackIss !== tx.issuer) {
      this.errorState.set('Identity provider issuer did not match.');
      return;
    }
    if (this.serverConfig.origin() !== tx.serverOrigin) {
      this.errorState.set('Sync server changed during sign-in. Try again.');
      return;
    }
    const pinned = this.loadTrustedProvider(tx.serverOrigin);
    let tokenOrigin = '';
    let jwksOrigin = '';
    try {
      tokenOrigin = new URL(tx.tokenEndpoint).origin;
      jwksOrigin = new URL(tx.jwksUri).origin;
    } catch {
      this.errorState.set('Identity provider endpoints are invalid.');
      return;
    }
    if (
      !pinned ||
      pinned.issuer !== tx.issuer ||
      pinned.clientId !== tx.clientId ||
      pinned.tokenOrigin !== tokenOrigin ||
      pinned.jwksOrigin !== jwksOrigin
    ) {
      this.errorState.set('Identity provider trust changed. Sign in again.');
      return;
    }

    this.configState.set({ issuer: tx.issuer, clientId: tx.clientId });
    this.pinnedState.set(pinned);
    this.busyState.set(true);
    this.errorState.set(null);
    try {
      const form = new URLSearchParams({
        grant_type: 'authorization_code',
        code,
        redirect_uri: tx.redirectUri,
        client_id: tx.clientId,
        code_verifier: tx.verifier,
      });
      const res = await fetchNoRedirect(tx.tokenEndpoint, {
        method: 'POST',
        headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
        body: form.toString(),
      });
      if (!res.ok) {
        throw new Error('Could not complete sign-in with the identity provider.');
      }
      const tokenBody = (await res.json()) as { readonly id_token?: unknown };
      if (typeof tokenBody.id_token !== 'string' || !tokenBody.id_token) {
        throw new Error('Identity provider did not return an ID token.');
      }
      await verifyIdTokenJwt(tokenBody.id_token, {
        issuer: tx.issuer,
        clientId: tx.clientId,
        nonce: tx.nonce,
        jwksUri: tx.jwksUri,
      });

      const exchangeRes = await fetchNoRedirect(`${tx.serverOrigin}/v1/web/oidc/exchange`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          challengeId: tx.challengeId,
          idToken: tokenBody.id_token,
        }),
      });
      if (exchangeRes.status === 403) {
        throw new Error('Your account is not allowed to use this server.');
      }
      if (!exchangeRes.ok) {
        throw new Error('The sync server rejected the identity token.');
      }
      const grantBody = (await exchangeRes.json()) as {
        readonly token?: unknown;
        readonly expiresAt?: unknown;
      };
      if (
        typeof grantBody.token !== 'string' ||
        !grantBody.token ||
        typeof grantBody.expiresAt !== 'number' ||
        !Number.isFinite(grantBody.expiresAt)
      ) {
        throw new Error('The sync server returned an invalid sign-in grant.');
      }
      if (this.serverConfig.origin() !== tx.serverOrigin) {
        throw new Error('Sync server changed during sign-in. Try again.');
      }
      this.tokenState.set(grantBody.token);
      this.tokenOriginState.set(tx.serverOrigin);
      this.expiresAtState.set(grantBody.expiresAt);
    } catch (err) {
      this.tokenState.set(null);
      this.tokenOriginState.set(null);
      this.expiresAtState.set(null);
      this.errorState.set(err instanceof Error ? err.message : 'Could not complete sign-in.');
    } finally {
      this.busyState.set(false);
    }
  }

  private loadAllTrusted(): Record<string, TrustedOidcProvider> {
    try {
      const raw = window.localStorage.getItem(OIDC_TRUSTED_STORAGE_KEY);
      if (!raw) {
        return {};
      }
      const parsed = JSON.parse(raw) as unknown;
      if (typeof parsed !== 'object' || parsed === null || Array.isArray(parsed)) {
        return {};
      }
      const out: Record<string, TrustedOidcProvider> = {};
      for (const [key, value] of Object.entries(parsed as Record<string, unknown>)) {
        if (typeof value !== 'object' || value === null) {
          continue;
        }
        const entry = value as Record<string, unknown>;
        if (
          typeof entry['serverOrigin'] === 'string' &&
          entry['serverOrigin'] === key &&
          typeof entry['issuer'] === 'string' &&
          typeof entry['clientId'] === 'string' &&
          typeof entry['authorizationOrigin'] === 'string' &&
          typeof entry['tokenOrigin'] === 'string' &&
          typeof entry['jwksOrigin'] === 'string'
        ) {
          out[key] = {
            serverOrigin: entry['serverOrigin'],
            issuer: entry['issuer'],
            clientId: entry['clientId'],
            authorizationOrigin: entry['authorizationOrigin'],
            tokenOrigin: entry['tokenOrigin'],
            jwksOrigin: entry['jwksOrigin'],
          };
        }
      }
      return out;
    } catch {
      return {};
    }
  }

  private loadTrustedProvider(serverOrigin: string): TrustedOidcProvider | null {
    return this.loadAllTrusted()[serverOrigin] ?? null;
  }

  private saveTrustedProvider(provider: TrustedOidcProvider): void {
    const all = this.loadAllTrusted();
    all[provider.serverOrigin] = provider;
    try {
      window.localStorage.setItem(OIDC_TRUSTED_STORAGE_KEY, JSON.stringify(all));
    } catch {
      // Keep trust in memory when storage is blocked.
    }
  }

  private removeTrustedProvider(serverOrigin: string): void {
    const all = this.loadAllTrusted();
    if (!(serverOrigin in all)) {
      return;
    }
    delete all[serverOrigin];
    try {
      window.localStorage.setItem(OIDC_TRUSTED_STORAGE_KEY, JSON.stringify(all));
    } catch {
      // Ignore storage write errors.
    }
  }
}
