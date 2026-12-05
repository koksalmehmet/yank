// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Component, OnDestroy, OnInit, ViewEncapsulation, inject, signal } from '@angular/core';
import { ActivatedRoute } from '@angular/router';
import { Subscription } from 'rxjs';
import { base64UrlDecode, base64UrlEncode, hexDecode, utf8Encode } from '../crypto/bytes';
import { ShareKind, SharePayload, openShare } from '../crypto/protocol';
import { formatByteSize } from '../models/sync.models';
import { ClipboardService } from '../services/clipboard.service';
import { ServerConfigService, parseServerOrigin } from '../services/server-config.service';
import { ApiError, SyncApiService } from '../services/sync-api.service';

type ShareViewState = 'loading' | 'gate' | 'content' | 'invalid' | 'expired' | 'error' | 'open-uncertain';

const millisecondsPerSecond = 1000;

interface ParsedShareTarget {
  readonly serverOrigin: string;
  readonly idHex: string;
  readonly keyFragment: string;
}

function parseShareFragment(rawHash: string, fallbackServerOrigin: string | null): ParsedShareTarget | null {
  const hash = rawHash.startsWith('#') ? rawHash.slice(1) : rawHash;
  if (!hash) {
    return null;
  }
  let body = hash;
  if (body.startsWith('/s/')) {
    body = body.slice('/s/'.length);
  } else if (body.startsWith('s/')) {
    body = body.slice('s/'.length);
  } else if (body.startsWith('/s-legacy/')) {
    const rest = body.slice('/s-legacy/'.length).split('/');
    if (rest.length === 2 && fallbackServerOrigin) {
      const idHex = rest[0].toLowerCase();
      const keyFragment = rest[1];
      if (/^[0-9a-f]{32}$/.test(idHex) && keyFragment) {
        return { serverOrigin: fallbackServerOrigin, idHex, keyFragment };
      }
    }
    return null;
  }

  const lastSlash = body.lastIndexOf('/');
  if (lastSlash <= 0) {
    return null;
  }
  const keyFragment = body.slice(lastSlash + 1);
  const beforeKey = body.slice(0, lastSlash);
  const secondLastSlash = beforeKey.lastIndexOf('/');
  if (secondLastSlash <= 0) {
    return null;
  }
  const idHex = beforeKey.slice(secondLastSlash + 1).toLowerCase();
  const rawServer = beforeKey.slice(0, secondLastSlash);
  if (!/^[0-9a-f]{32}$/.test(idHex) || !keyFragment || !rawServer) {
    return null;
  }
  let decodedServer: string;
  try {
    decodedServer = decodeURIComponent(rawServer);
  } catch {
    return null;
  }
  const parsedServer = parseServerOrigin(decodedServer);
  if (!parsedServer.ok) {
    return null;
  }
  return { serverOrigin: parsedServer.origin, idHex, keyFragment };
}

@Component({
  selector: 'yank-share',
  standalone: true,
  encapsulation: ViewEncapsulation.None,
  template: `
    <div class="share-page">
      @if (state() === 'loading') {
        <main class="share-main centered" aria-label="Loading share">
          <p class="expired-note">Loading shared clip…</p>
        </main>
      } @else if (state() === 'gate') {
        <main class="share-main centered" aria-label="One-time share">
          <span class="expired-icon" aria-hidden="true">
            <svg width="20" height="20" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round">
              <path d="M1.8 8s2.3-4.2 6.2-4.2S14.2 8 14.2 8s-2.3 4.2-6.2 4.2S1.8 8 1.8 8Z" />
              <circle cx="8" cy="8" r="1.8" />
            </svg>
          </span>
          <h1 class="expired-title">This link works once</h1>
          <p class="expired-note">{{ oneTimeGateNote() }}</p>
          <div class="gate-action">
            <button type="button" class="btn primary" [disabled]="opening()" (click)="openOneTime()">
              {{ opening() ? 'Opening…' : 'Open' }}
            </button>
          </div>
        </main>
      } @else if (state() === 'content' && payload(); as item) {
        <main class="share-main" [attr.aria-label]="shareLabel(item.kind)">
          <div class="share-bar">
            <span class="share-status">
              @if (oneView()) {
                <svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                  <path d="M1.8 8s2.3-4.2 6.2-4.2S14.2 8 14.2 8s-2.3 4.2-6.2 4.2S1.8 8 1.8 8Z" />
                  <circle cx="8" cy="8" r="1.8" />
                </svg>
                <span>One-time view · Link used</span>
              } @else {
                <svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                  <circle cx="8" cy="8" r="5.5" />
                  <path d="M8 5v3.2l2 1.3" />
                </svg>
                <span>{{ expiryDisplay() }}</span>
              }
            </span>
            @if (item.kind === 'image') {
              <button type="button" class="btn primary" (click)="downloadImage()">Download</button>
            } @else if (item.kind === 'tool') {
              <button type="button" class="btn primary" (click)="openInYank()">Open in Yank</button>
            } @else {
              <button type="button" class="btn primary" (click)="copyText()">
                {{ copied() ? 'Copied' : 'Copy' }}
              </button>
            }
          </div>

          @if (copyError(); as err) {
            <p class="error-text auth-error" role="alert">{{ err }}</p>
          }

          @if (item.kind === 'image' && imageUrl()) {
            <div class="share-image-card">
              <img [src]="imageUrl()!" [alt]="item.name ?? 'Shared image'" (load)="onImageLoad($event)" />
              <div class="image-caption">
                <strong>{{ item.name ?? 'image.png' }}</strong>
                <span>{{ imageCaptionMeta() }}</span>
              </div>
            </div>
          } @else if (item.kind === 'tool') {
            <h1 class="share-tool-title">{{ item.name }}</h1>
            <p class="share-tool-meta">Uses · {{ touchText(item.touches) }}</p>
            <pre class="share-tool-code">{{ item.entry }}</pre>
          } @else {
            <div class="share-card">
              <p class="share-text">{{ item.text ?? '' }}</p>
            </div>
          }
        </main>
      } @else if (state() === 'invalid') {
        <main class="share-main centered" aria-label="Invalid share link">
          <span class="expired-icon" aria-hidden="true">
            <svg width="20" height="20" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round">
              <circle cx="8" cy="8" r="6" />
              <path d="M8 5v3.5m0 2.5h.01" />
            </svg>
          </span>
          <h1 class="expired-title">This share link is invalid</h1>
          <p class="expired-note">Check that you copied the full link, or ask the sender for a new one.</p>
        </main>
      } @else if (state() === 'error') {
        <main class="share-main centered" aria-label="Share load failed">
          <span class="expired-icon" aria-hidden="true">
            <svg width="20" height="20" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round">
              <circle cx="8" cy="8" r="6" />
              <path d="M8 5v3.5m0 2.5h.01" />
            </svg>
          </span>
          <h1 class="expired-title">Could not load this share</h1>
          <p class="expired-note">Could not reach the sync server. Check your connection and try again.</p>
          <div class="gate-action">
            <button type="button" class="btn primary" (click)="retryLoad()">Try again</button>
          </div>
        </main>
      } @else if (state() === 'open-uncertain') {
        <main class="share-main centered" aria-label="Share status uncertain">
          <span class="expired-icon" aria-hidden="true">
            <svg width="20" height="20" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round">
              <circle cx="8" cy="8" r="6" />
              <path d="M8 5v3.5m0 2.5h.01" />
            </svg>
          </span>
          <h1 class="expired-title">Could not confirm if this link opened</h1>
          <p class="expired-note">The connection was interrupted while opening this one-time link. It may already be used.</p>
          <div class="gate-action">
            <button type="button" class="btn primary" (click)="retryLoad()">Check link status</button>
          </div>
        </main>
      } @else {
        <main class="share-main centered" aria-label="Share unavailable">
          <span class="expired-icon" aria-hidden="true">
            <svg width="20" height="20" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round">
              <circle cx="8" cy="8" r="5.5" />
              <path d="M8 5v3.2l2 1.3" />
            </svg>
          </span>
          <h1 class="expired-title">Link no longer available</h1>
          <p class="expired-note">This share expired or was already opened.</p>
        </main>
      }

      <footer class="share-footer">
        <svg width="14" height="14" viewBox="0 0 20 20" fill="none" stroke="var(--secondary)" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
          <path d="M14.75 7H16a2.75 2.75 0 0 1 2.75 2.75V16A2.75 2.75 0 0 1 16 18.75H9.75A2.75 2.75 0 0 1 7 16v-1.25" />
          <rect x="1.25" y="1.25" width="12" height="12" rx="3" />
          <path d="M10 10 4.75 4.75m0 0h4m-4 0v4" stroke="var(--brand-arrow)" stroke-width="2" />
        </svg>
        <span>Shared with <span class="wordmark-inline">Yank<span class="dot">.</span></span></span>
      </footer>
      <span class="sr-only" role="status" aria-live="polite">{{ announcement() }}</span>
    </div>
  `,
})
export class ShareComponent implements OnInit, OnDestroy {
  private readonly route = inject(ActivatedRoute);
  private readonly api = inject(SyncApiService);
  private readonly clipboard = inject(ClipboardService);
  private readonly serverConfig = inject(ServerConfigService);

  readonly state = signal<ShareViewState>('loading');
  readonly oneView = signal(false);
  readonly expiresAt = signal(0);
  readonly nowSeconds = signal(Math.floor(Date.now() / millisecondsPerSecond));
  readonly opening = signal(false);
  readonly payload = signal<SharePayload | null>(null);
  readonly imageUrl = signal<string | null>(null);
  readonly imageDimensions = signal<{ readonly width: number; readonly height: number } | null>(null);
  readonly imageSizeBytes = signal(0);
  readonly copied = signal(false);
  readonly copyError = signal<string | null>(null);
  readonly announcement = signal('');

  private shareServerOrigin = '';
  private shareIdHex = '';
  private shareIdBytes: Uint8Array<ArrayBuffer> | null = null;
  private shareKeyBytes: Uint8Array<ArrayBuffer> | null = null;
  private loadGeneration = 0;
  private lastLoadedLocation = '';
  private urlSub: Subscription | null = null;
  private expiryTimer: ReturnType<typeof setInterval> | null = null;
  private readonly hashListener = () => {
    this.reloadIfLocationChanged();
  };
  private readonly visibilityListener = () => {
    if (typeof document !== 'undefined' && document.visibilityState === 'visible') {
      this.tickExpiryClock();
    }
  };

  ngOnInit(): void {
    this.urlSub = this.route.url.subscribe(() => {
      this.reloadIfLocationChanged();
    });
    window.addEventListener('hashchange', this.hashListener);
    document.addEventListener('visibilitychange', this.visibilityListener);
  }

  ngOnDestroy(): void {
    this.loadGeneration += 1;
    this.urlSub?.unsubscribe();
    window.removeEventListener('hashchange', this.hashListener);
    document.removeEventListener('visibilitychange', this.visibilityListener);
    this.clearLoadedState();
  }

  retryLoad(): void {
    this.lastLoadedLocation = '';
    void this.loadShare();
  }

  oneTimeGateNote(): string {
    const expiry = this.expiryDisplay();
    if (!expiry) {
      return 'Opens once.';
    }
    const lower = expiry.charAt(0).toLowerCase() + expiry.slice(1);
    return `Opens once · ${lower}`;
  }

  expiryDisplay(): string {
    const exp = this.expiresAt();
    if (!Number.isFinite(exp) || exp <= 0) {
      return '';
    }
    const remainingSec = exp - this.nowSeconds();
    let relative: string;
    if (remainingSec <= 0) {
      relative = 'Expired';
    } else if (remainingSec < 3600) {
      const mins = Math.max(1, Math.ceil(remainingSec / 60));
      relative = mins === 1 ? 'Expires in 1 minute' : `Expires in ${mins} minutes`;
    } else if (remainingSec < 48 * 3600) {
      const hours = Math.max(1, Math.round(remainingSec / 3600));
      relative = hours === 1 ? 'Expires in 1 hour' : `Expires in ${hours} hours`;
    } else {
      const days = Math.max(1, Math.round(remainingSec / 86400));
      relative = days === 1 ? 'Expires in 1 day' : `Expires in ${days} days`;
    }
    const date = new Date(exp * millisecondsPerSecond);
    if (Number.isNaN(date.getTime())) {
      return relative;
    }
    const exact = date.toLocaleString(undefined, { dateStyle: 'medium', timeStyle: 'short' });
    return `${relative} (${exact})`;
  }

  shareLabel(kind: ShareKind): string {
    if (kind === 'image') {
      return 'Shared image';
    }
    return kind === 'tool' ? 'Shared tool' : 'Shared clip';
  }

  touchText(touches: readonly string[] | undefined): string {
    return touches && touches.length > 0 ? touches.join(', ') : 'None';
  }

  openInYank(): void {
    const item = this.payload();
    if (!item || item.kind !== 'tool') {
      return;
    }
    const href = this.oneView()
      ? `yank://import?payload=${base64UrlEncode(utf8Encode(this.toolPayload(item)))}`
      : `yank://import?link=${encodeURIComponent(window.location.href)}`;
    window.location.assign(href);
  }

  imageCaptionMeta(): string {
    const dims = this.imageDimensions();
    const size = formatByteSize(this.imageSizeBytes());
    return dims ? `${dims.width} × ${dims.height} · ${size}` : size;
  }

  onImageLoad(event: Event): void {
    const img = event.target as HTMLImageElement;
    if (img.naturalWidth > 0 && img.naturalHeight > 0) {
      this.imageDimensions.set({ width: img.naturalWidth, height: img.naturalHeight });
    }
  }

  async openOneTime(): Promise<void> {
    if (this.opening() || !this.shareServerOrigin || !this.shareIdBytes || !this.shareKeyBytes) {
      return;
    }
    const exp = this.expiresAt();
    if (exp > 0 && Math.floor(Date.now() / millisecondsPerSecond) >= exp) {
      this.clearLoadedState();
      this.state.set('expired');
      return;
    }
    const gen = this.loadGeneration;
    this.opening.set(true);
    try {
      const ciphertextB64 = await this.api.openPublicShare(this.shareServerOrigin, this.shareIdHex);
      if (gen !== this.loadGeneration) {
        return;
      }
      await this.revealCiphertext(ciphertextB64, gen);
    } catch (err) {
      if (gen !== this.loadGeneration) {
        return;
      }
      if (err instanceof ApiError && (err.status === 404 || err.status === 410)) {
        this.state.set('expired');
      } else {
        this.state.set('open-uncertain');
      }
    } finally {
      if (gen === this.loadGeneration) {
        this.opening.set(false);
      }
    }
  }

  async copyText(): Promise<void> {
    const text = this.payload()?.text;
    if (text === undefined) {
      return;
    }
    this.copyError.set(null);
    const result = await this.clipboard.copyText(text);
    if (result.ok) {
      this.copied.set(true);
      this.announcement.set('Copied');
      setTimeout(() => this.copied.set(false), 1500);
    } else {
      this.copied.set(false);
      this.copyError.set(result.message);
    }
  }

  downloadImage(): void {
    const url = this.imageUrl();
    const item = this.payload();
    if (!url || !item) {
      return;
    }
    const anchor = document.createElement('a');
    anchor.href = url;
    anchor.download = item.name ?? 'shared-image.png';
    anchor.click();
  }

  private reloadIfLocationChanged(): void {
    const target = this.resolveTarget();
    const current = target
      ? `${target.serverOrigin}|${target.idHex}|${target.keyFragment}`
      : `invalid:${window.location.pathname}${window.location.hash}`;
    if (current === this.lastLoadedLocation) {
      return;
    }
    this.lastLoadedLocation = current;
    void this.loadShare();
  }

  private clearLoadedState(): void {
    this.stopExpiryClock();
    const url = this.imageUrl();
    if (url) {
      URL.revokeObjectURL(url);
    }
    this.shareKeyBytes?.fill(0);
    this.shareKeyBytes = null;
    this.shareIdBytes = null;
    this.shareServerOrigin = '';
    this.shareIdHex = '';
    this.payload.set(null);
    this.imageUrl.set(null);
    this.imageDimensions.set(null);
    this.imageSizeBytes.set(0);
    this.oneView.set(false);
    this.expiresAt.set(0);
    this.opening.set(false);
    this.copied.set(false);
    this.copyError.set(null);
  }

  private toolPayload(item: SharePayload): string {
    const body: {
      v: 1;
      kind: 'tool';
      name?: string;
      touches?: readonly string[];
      manifest?: string;
      entry?: string;
    } = {
      v: 1,
      kind: 'tool',
      name: item.name,
      manifest: item.manifest,
      entry: item.entry,
    };
    if (item.touches && item.touches.length > 0) {
      body.touches = item.touches;
    }
    return JSON.stringify(body);
  }

  private async loadShare(): Promise<void> {
    const gen = ++this.loadGeneration;
    this.clearLoadedState();
    this.state.set('loading');

    const target = this.resolveTarget();
    if (!target) {
      this.state.set('invalid');
      return;
    }
    try {
      this.shareServerOrigin = target.serverOrigin;
      this.shareIdHex = target.idHex;
      this.shareIdBytes = hexDecode(target.idHex);
      const key = base64UrlDecode(target.keyFragment);
      if (key.byteLength !== 32) {
        this.state.set('invalid');
        return;
      }
      this.shareKeyBytes = key;
    } catch {
      this.state.set('invalid');
      return;
    }

    try {
      const info = await this.api.getPublicShare(this.shareServerOrigin, this.shareIdHex);
      if (gen !== this.loadGeneration) {
        return;
      }
      const now = Math.floor(Date.now() / millisecondsPerSecond);
      this.nowSeconds.set(now);
      if (info.expiresAt > 0 && now >= info.expiresAt) {
        this.clearLoadedState();
        this.state.set('expired');
        return;
      }
      this.oneView.set(info.oneView);
      this.expiresAt.set(info.expiresAt);
      this.startExpiryClock();
      if (info.oneView) {
        this.state.set('gate');
        return;
      }
      if (!info.ciphertext) {
        this.state.set('expired');
        return;
      }
      await this.revealCiphertext(info.ciphertext, gen);
    } catch (err) {
      if (gen !== this.loadGeneration) {
        return;
      }
      if (err instanceof ApiError && (err.status === 404 || err.status === 410)) {
        this.state.set('expired');
      } else {
        this.state.set('error');
      }
    }
  }

  private resolveTarget(): ParsedShareTarget | null {
    const fromHash = parseShareFragment(window.location.hash, this.serverConfig.origin());
    if (fromHash) {
      return fromHash;
    }
    const rawId = (this.route.snapshot.paramMap.get('id') ?? '').toLowerCase();
    const fragment = window.location.hash.startsWith('#') ? window.location.hash.slice(1) : '';
    const fallbackServer = this.serverConfig.origin();
    if (/^[0-9a-f]{32}$/.test(rawId) && fragment && !fragment.includes('/') && fallbackServer) {
      return { serverOrigin: fallbackServer, idHex: rawId, keyFragment: fragment };
    }
    return null;
  }

  private async revealCiphertext(ciphertextB64: string, gen: number): Promise<void> {
    if (!this.shareIdBytes || !this.shareKeyBytes) {
      this.state.set('invalid');
      return;
    }
    let opened: SharePayload;
    try {
      const ct = base64UrlDecode(ciphertextB64);
      opened = await openShare(ct, this.shareIdBytes, this.shareKeyBytes);
    } catch {
      if (gen === this.loadGeneration) {
        this.state.set('invalid');
      }
      return;
    }
    if (gen !== this.loadGeneration) {
      return;
    }
    if (opened.kind === 'image') {
      if (!opened.data) {
        this.state.set('invalid');
        return;
      }
      const bytes = base64UrlDecode(opened.data);
      const mime = opened.mime && opened.mime.startsWith('image/') && !opened.mime.includes('svg') ? opened.mime : 'image/png';
      const blob = new Blob([bytes], { type: mime });
      const blobUrl = URL.createObjectURL(blob);
      this.imageSizeBytes.set(bytes.byteLength);
      this.imageUrl.set(blobUrl);
    }
    if (this.oneView()) {
      this.stopExpiryClock();
    }
    this.payload.set(opened);
    this.state.set('content');
  }

  private startExpiryClock(): void {
    this.stopExpiryClock();
    if (this.expiresAt() <= 0) {
      return;
    }
    this.expiryTimer = setInterval(() => {
      this.tickExpiryClock();
    }, millisecondsPerSecond);
  }

  private stopExpiryClock(): void {
    if (this.expiryTimer !== null) {
      clearInterval(this.expiryTimer);
      this.expiryTimer = null;
    }
  }

  private tickExpiryClock(): void {
    const now = Math.floor(Date.now() / millisecondsPerSecond);
    this.nowSeconds.set(now);
    const exp = this.expiresAt();
    if (exp <= 0 || now < exp) {
      return;
    }
    this.stopExpiryClock();
    if (this.state() === 'gate' && !this.opening()) {
      this.clearLoadedState();
      this.state.set('expired');
    }
  }
}
