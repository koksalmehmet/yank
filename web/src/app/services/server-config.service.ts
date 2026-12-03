// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Injectable, computed, signal } from '@angular/core';

const SERVER_ORIGIN_STORAGE_KEY = 'yank.syncServerOrigin';
const SEPARATE_HOST_ERROR =
  'This sync server is on the same site as this page, or on a subdomain of it. Enter a sync server on a different hostname. For example, if this page is web.example.com, the server can be sync.example.com, and not web.example.com or api.web.example.com.';

export type ParsedServerOrigin =
  | { readonly ok: true; readonly origin: string; readonly displayHost: string }
  | { readonly ok: false; readonly message: string };

export function normalizeHostname(hostname: string): string {
  return hostname.trim().toLowerCase().replace(/^\[|\]$/g, '').replace(/\.+$/, '');
}

export function isLoopbackHostname(hostname: string): boolean {
  const clean = normalizeHostname(hostname);
  return clean === 'localhost' || clean === '127.0.0.1' || clean === '::1';
}

export function isApiHostCoveredByClientRpId(apiOrigin: string, clientHostname?: string): boolean {
  const rawClient = clientHostname ?? (typeof window !== 'undefined' ? window.location.hostname : '');
  const clientHost = normalizeHostname(rawClient);
  if (!clientHost) {
    return false;
  }
  let apiHost: string;
  try {
    apiHost = normalizeHostname(new URL(apiOrigin).hostname);
  } catch {
    return true;
  }
  if (!apiHost) {
    return true;
  }
  return apiHost === clientHost || apiHost.endsWith(`.${clientHost}`);
}

export function parseServerOrigin(raw: string): ParsedServerOrigin {
  const trimmed = raw.trim();
  if (!trimmed) {
    return { ok: false, message: 'Enter your sync server address.' };
  }
  const withScheme = trimmed.includes('://') ? trimmed : `https://${trimmed}`;
  let parsed: URL;
  try {
    parsed = new URL(withScheme);
  } catch {
    return { ok: false, message: 'Enter a valid server address.' };
  }
  const scheme = parsed.protocol.toLowerCase();
  if (scheme !== 'https:' && scheme !== 'http:') {
    return { ok: false, message: 'Use an https address.' };
  }
  if (!parsed.hostname || parsed.username || parsed.password || parsed.search || parsed.hash) {
    return { ok: false, message: 'Enter the server address without a path or query.' };
  }
  if (parsed.pathname && parsed.pathname !== '/') {
    return { ok: false, message: 'Enter the server address without a path.' };
  }
  const host = parsed.hostname.toLowerCase();
  if (scheme === 'http:' && !isLoopbackHostname(host)) {
    return { ok: false, message: 'Use an https address.' };
  }
  let port = parsed.port;
  if ((scheme === 'https:' && port === '443') || (scheme === 'http:' && port === '80')) {
    port = '';
  }
  const formattedHost = host.includes(':') && !host.startsWith('[') ? `[${host}]` : host;
  const hostPort = port ? `${formattedHost}:${port}` : formattedHost;
  return {
    ok: true,
    origin: `${scheme}//${hostPort}`,
    displayHost: hostPort,
  };
}

export function validateSyncServerOrigin(raw: string): ParsedServerOrigin {
  const parsed = parseServerOrigin(raw);
  if (!parsed.ok) {
    return parsed;
  }
  if (isApiHostCoveredByClientRpId(parsed.origin)) {
    return { ok: false, message: SEPARATE_HOST_ERROR };
  }
  return parsed;
}

function isShareLocation(): boolean {
  const { pathname, hash } = window.location;
  if (pathname === '/s' || pathname.startsWith('/s/') || pathname === '/s-legacy' || pathname.startsWith('/s-legacy/')) {
    return true;
  }
  return (
    hash.startsWith('#/s/') ||
    hash.startsWith('#s/') ||
    hash.startsWith('#/s-legacy/') ||
    hash.startsWith('#s-legacy/')
  );
}

@Injectable({ providedIn: 'root' })
export class ServerConfigService {
  private readonly originState = signal<string | null>(this.loadSavedOrigin());
  private readonly suggestedOriginState = signal<string | null>(null);
  private readonly originChangeListeners = new Set<(next: string | null) => void>();

  readonly origin = this.originState.asReadonly();
  readonly suggestedOrigin = this.suggestedOriginState.asReadonly();
  readonly hasServer = computed(() => this.originState() !== null);
  readonly pendingSwitch = computed(() => {
    const current = this.originState();
    const suggested = this.suggestedOriginState();
    if (!current || !suggested || current === suggested) {
      return null;
    }
    return { current, suggested };
  });
  readonly displayHost = computed(() => {
    const current = this.originState();
    if (!current) {
      return '';
    }
    const parsed = parseServerOrigin(current);
    return parsed.ok ? parsed.displayHost : current;
  });

  constructor() {
    const suggested = this.extractSuggestedServerFromUrl();
    if (suggested && suggested !== this.originState()) {
      this.suggestedOriginState.set(suggested);
    }
  }

  onOriginChange(listener: (next: string | null) => void): void {
    this.originChangeListeners.add(listener);
  }

  setOrigin(raw: string): ParsedServerOrigin {
    const parsed = validateSyncServerOrigin(raw);
    if (!parsed.ok) {
      return parsed;
    }
    const previous = this.originState();
    this.saveOrigin(parsed.origin);
    this.suggestedOriginState.set(null);
    if (previous !== parsed.origin) {
      this.notifyOriginChange(parsed.origin);
    }
    return parsed;
  }

  dismissSuggestion(): void {
    this.suggestedOriginState.set(null);
  }

  clearOrigin(): void {
    const previous = this.originState();
    this.originState.set(null);
    this.suggestedOriginState.set(null);
    try {
      window.localStorage.removeItem(SERVER_ORIGIN_STORAGE_KEY);
    } catch {
      // Storage may be unavailable in restricted contexts.
    }
    if (previous !== null) {
      this.notifyOriginChange(null);
    }
  }

  requireOrigin(): string {
    const current = this.originState();
    if (!current) {
      throw new Error('Enter your sync server address first.');
    }
    const validated = validateSyncServerOrigin(current);
    if (!validated.ok) {
      throw new Error(validated.message);
    }
    return validated.origin;
  }

  private saveOrigin(origin: string): void {
    this.originState.set(origin);
    try {
      window.localStorage.setItem(SERVER_ORIGIN_STORAGE_KEY, origin);
    } catch {
      // Keep the address in memory when localStorage is blocked.
    }
  }

  private notifyOriginChange(next: string | null): void {
    for (const listener of this.originChangeListeners) {
      listener(next);
    }
  }

  private loadSavedOrigin(): string | null {
    try {
      const saved = window.localStorage.getItem(SERVER_ORIGIN_STORAGE_KEY);
      if (saved) {
        const parsed = validateSyncServerOrigin(saved);
        if (parsed.ok) {
          return parsed.origin;
        }
      }
    } catch {
      return null;
    }
    return null;
  }

  private extractSuggestedServerFromUrl(): string | null {
    if (isShareLocation()) {
      return null;
    }
    const searchParams = new URLSearchParams(window.location.search);
    const searchServer = searchParams.get('server');
    if (searchServer) {
      const parsed = validateSyncServerOrigin(searchServer);
      searchParams.delete('server');
      const remaining = searchParams.toString();
      const nextUrl = `${window.location.pathname}${remaining ? `?${remaining}` : ''}${window.location.hash}`;
      window.history.replaceState(null, '', nextUrl);
      if (parsed.ok) {
        return parsed.origin;
      }
      return null;
    }
    const hash = window.location.hash;
    const queryIdx = hash.indexOf('?');
    if (queryIdx !== -1) {
      const hashParams = new URLSearchParams(hash.slice(queryIdx + 1));
      const hashServer = hashParams.get('server');
      if (hashServer) {
        const parsed = validateSyncServerOrigin(hashServer);
        hashParams.delete('server');
        const remaining = hashParams.toString();
        const nextHash = `${hash.slice(0, queryIdx)}${remaining ? `?${remaining}` : ''}`;
        window.history.replaceState(null, '', `${window.location.pathname}${window.location.search}${nextHash}`);
        if (parsed.ok) {
          return parsed.origin;
        }
      }
    }
    return null;
  }
}
