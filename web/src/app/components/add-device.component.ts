// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Component, OnDestroy, OnInit, ViewEncapsulation, computed, inject, output, signal } from '@angular/core';
import { base64UrlDecode, base64UrlEncode, normalizeServerAddress } from '../crypto/bytes';
import {
  PairingGuest,
  PairingHost,
  createPairingHost,
  makePairingAck,
  makeSeedResponse,
  openHellos,
  wipePairingHost,
} from '../crypto/pairing-host';
import { deviceMac } from '../crypto/key-rotation';
import { QrCode, encodeQr } from '../qr/qr-code';
import { AuthService } from '../services/auth.service';
import { ClipboardService } from '../services/clipboard.service';
import { KeyRotationService } from '../services/key-rotation.service';
import { AccountAuth, SyncApiService } from '../services/sync-api.service';
import { sleep } from '../services/sync-http';
import { ModalDialogDirective } from './modal-dialog.directive';
import { QrImageComponent } from './qr-image.component';

const POLL_INTERVAL_MS = 2000;
const MS_PER_SECOND = 1000;
const SECONDS_PER_MINUTE = 60;
const CHECK_GROUP_SIZE = 3;
const COPIED_LABEL_MS = 1500;

type Phase = 'starting' | 'waiting' | 'choosing' | 'confirming' | 'sending' | 'failed';

@Component({
  selector: 'yank-add-device',
  standalone: true,
  imports: [ModalDialogDirective, QrImageComponent],
  encapsulation: ViewEncapsulation.None,
  template: `
    <dialog class="scrim" yankDialog="dlg-title-add-device" (cancel)="onCancel($event)">
      <section class="sheet" (click)="$event.stopPropagation()">
        @switch (phase()) {
          @case ('confirming') {
            @if (chosen(); as guest) {
              <h2 id="dlg-title-add-device">Add “{{ guest.name }}”?</h2>
              <div class="confirm-block" role="status">
                <p class="confirm-code" [attr.aria-label]="'Number ' + spacedDigits()">{{ spacedDigits() }}</p>
                <p class="confirm-caption">Check that it shows the same number.</p>
              </div>
              <div class="sheet-actions">
                <button type="button" class="btn" (click)="close()">Don’t add</button>
                <button type="button" class="btn primary" autofocus (click)="confirm(guest)">Add device</button>
              </div>
            }
          }
          @case ('sending') {
            <h2 id="dlg-title-add-device">Add device</h2>
            <div class="list-state" role="status">
              <span class="spinner" aria-hidden="true"></span>
              <span>Adding {{ chosen()?.name }}…</span>
            </div>
          }
          @case ('choosing') {
            <h2 id="dlg-title-add-device">Add device</h2>
            @for (guest of guests(); track guestKey(guest)) {
              <div class="item-row">
                <div class="item-main">
                  <span class="item-name">{{ guest.name }}</span>
                </div>
                <button type="button" class="btn" [attr.aria-label]="'Add ' + guest.name" (click)="choose(guest)">Choose</button>
              </div>
            }
            <div class="sheet-actions">
              <button type="button" class="btn" (click)="close()">Cancel</button>
            </div>
          }
          @case ('failed') {
            <h2 id="dlg-title-add-device">Add device</h2>
            <p class="error-text sheet-error" role="alert">{{ error() }}</p>
            <div class="sheet-actions">
              <button type="button" class="btn" (click)="close()">Close</button>
              <button type="button" class="btn primary" autofocus (click)="restart()">Try again</button>
            </div>
          }
          @default {
            <h2 id="dlg-title-add-device">Add device</h2>
            <p class="sheet-note">Scan it with Yank on the other device, or open the link there.</p>
            @if (qr(); as code) {
              <yank-qr-image [code]="code" />
              <button type="button" class="btn scan-alt" (click)="copyLink()">
                {{ linkCopied() ? 'Copied' : 'Copy link' }}
              </button>
              @if (copyError(); as message) {
                <p class="error-text sheet-error" role="alert">{{ message }}</p>
              }
            }
            <div class="waiting-row">
              <span class="waiting-status" role="status">
                <i class="status-dot" aria-hidden="true"></i>
                {{ qr() ? 'Waiting for the other device · expires in ' + remaining() : 'Preparing code…' }}
              </span>
              <button type="button" class="btn" (click)="close()">Cancel</button>
            </div>
          }
        }
      </section>
    </dialog>
  `,
})
export class AddDeviceComponent implements OnInit, OnDestroy {
  private readonly api = inject(SyncApiService);
  private readonly auth = inject(AuthService);
  private readonly clipboard = inject(ClipboardService);
  private readonly rotation = inject(KeyRotationService);

  /** Fires with the new device's name once it has signed in. */
  readonly added = output<void>();
  readonly closed = output<void>();

  readonly phase = signal<Phase>('starting');
  readonly qr = signal<QrCode | null>(null);
  readonly error = signal<string | null>(null);
  readonly guests = signal<readonly PairingGuest[]>([]);
  readonly chosen = signal<PairingGuest | null>(null);
  readonly digits = signal('');
  readonly linkCopied = signal(false);
  readonly copyError = signal<string | null>(null);
  private readonly secondsLeft = signal(0);

  readonly spacedDigits = computed(
    () => `${this.digits().slice(0, CHECK_GROUP_SIZE)} ${this.digits().slice(CHECK_GROUP_SIZE)}`
  );

  readonly remaining = computed(() => {
    const total = this.secondsLeft();
    const seconds = String(total % SECONDS_PER_MINUTE).padStart(2, '0');
    return `${Math.floor(total / SECONDS_PER_MINUTE)}:${seconds}`;
  });

  private abort: AbortController | null = null;
  private host: PairingHost | null = null;
  private link = '';
  private ticker: ReturnType<typeof setInterval> | null = null;

  ngOnInit(): void {
    this.begin();
  }

  ngOnDestroy(): void {
    this.stop();
  }

  guestKey(guest: PairingGuest): string {
    return base64UrlEncode(guest.requestHash);
  }

  restart(): void {
    this.stop();
    this.begin();
  }

  close(): void {
    this.stop();
    this.closed.emit();
  }

  onCancel(event: Event): void {
    event.preventDefault();
    if (this.phase() !== 'sending') {
      this.close();
    }
  }

  async copyLink(): Promise<void> {
    this.copyError.set(null);
    const result = await this.clipboard.copyText(this.link);
    if (!result.ok) {
      this.copyError.set(result.message);
      return;
    }
    this.linkCopied.set(true);
    setTimeout(() => {
      this.linkCopied.set(false);
    }, COPIED_LABEL_MS);
  }

  async choose(guest: PairingGuest): Promise<void> {
    const host = this.host;
    const controller = this.abort;
    if (!host || !controller) {
      return;
    }
    try {
      const answer = await makePairingAck(host, guest, nowSeconds());
      await this.api.postPairingResponse(this.originOrThrow(), host.pairingIdHex, answer.message);
      if (controller.signal.aborted) {
        return;
      }
      this.chosen.set(guest);
      this.digits.set(answer.digits);
      this.phase.set('confirming');
    } catch (err) {
      this.fail(controller.signal, err, 'Could not answer the other device.');
    }
  }

  async confirm(guest: PairingGuest): Promise<void> {
    const host = this.host;
    const controller = this.abort;
    if (!host || !controller || !this.auth.session()) {
      return;
    }
    this.phase.set('sending');
    try {
      // A browser that missed a key change would vouch for the new device under a key the account no longer accepts.
      // Collecting the new key replaces the session's keys, so they are read only afterwards.
      await this.rotation.ensureCurrent();
      const headers = this.auth.authHeaders;
      const session = this.auth.session();
      if (!headers || !session) {
        throw new Error('Sign in again, then add the device.');
      }
      const kind = guest.platform === 'web' ? 'browser' : 'app';
      const mac = await deviceMac(
        session.keys.dataKey,
        session.keys.accountId,
        guest.thumbprint,
        guest.wrapKey,
        guest.name,
        kind
      );
      await this.api.approveDevice(headers, {
        thumbprint: guest.thumbprint,
        name: guest.name,
        kind,
        requestHash: guest.requestHash,
        wrapKey: guest.wrapKey,
        mac,
      });
      const response = await makeSeedResponse(host, guest, session.keys.chain, nowSeconds());
      await this.api.postPairingResponse(headers.serverOrigin, host.pairingIdHex, response);
      await this.waitForSignIn(headers, host, guest, controller.signal);
    } catch (err) {
      this.fail(controller.signal, err, 'Could not add the device.');
    }
  }

  private begin(): void {
    this.error.set(null);
    this.qr.set(null);
    this.guests.set([]);
    this.chosen.set(null);
    this.digits.set('');
    this.phase.set('starting');
    const controller = new AbortController();
    this.abort = controller;
    void this.run(controller.signal);
  }

  private stop(): void {
    this.abort?.abort();
    this.abort = null;
    if (this.ticker !== null) {
      clearInterval(this.ticker);
      this.ticker = null;
    }
    if (this.host) {
      wipePairingHost(this.host);
      this.host = null;
    }
  }

  private originOrThrow(): string {
    const origin = this.auth.authHeaders?.serverOrigin;
    if (!origin) {
      throw new Error('Sign in again, then add the device.');
    }
    return origin;
  }

  private async run(signal: AbortSignal): Promise<void> {
    let host: PairingHost;
    try {
      const origin = this.originOrThrow();
      host = await createPairingHost(normalizeServerAddress(origin), nowSeconds());
      this.link = `${origin}/pair#${host.code}`;
      const code = encodeQr(this.link);
      if (signal.aborted) {
        wipePairingHost(host);
        return;
      }
      this.host = host;
      this.qr.set(code);
    } catch (err) {
      this.fail(signal, err, 'Could not prepare the code.');
      return;
    }
    this.startCountdown(host.expires);
    this.phase.set('waiting');
    await this.listen(host, signal);
  }

  private startCountdown(expires: number): void {
    const tick = (): void => {
      this.secondsLeft.set(Math.max(0, expires - nowSeconds()));
    };
    tick();
    this.ticker = setInterval(tick, MS_PER_SECOND);
  }

  private async listen(host: PairingHost, signal: AbortSignal): Promise<void> {
    while (!signal.aborted && this.phase() !== 'confirming' && this.phase() !== 'sending') {
      if (nowSeconds() >= host.expires) {
        this.fail(signal, new Error('The code expired.'), 'The code expired.');
        return;
      }
      try {
        const origin = this.originOrThrow();
        const messages = (await this.api.fetchPairing(origin, 'request', host.pairingIdHex, signal)).map((text) =>
          base64UrlDecode(text)
        );
        const found = await openHellos(host, messages, nowSeconds());
        if (signal.aborted) {
          return;
        }
        if (found.length === 1) {
          this.guests.set(found);
          await this.choose(found[0]);
          return;
        }
        if (found.length > 1) {
          this.guests.set(found);
          this.phase.set('choosing');
          return;
        }
      } catch (err) {
        this.fail(signal, err, 'Could not look for the other device.');
        return;
      }
      await sleep(POLL_INTERVAL_MS);
    }
  }

  private async waitForSignIn(
    headers: AccountAuth,
    host: PairingHost,
    guest: PairingGuest,
    signal: AbortSignal
  ): Promise<void> {
    const hash = base64UrlEncode(guest.requestHash);
    while (!signal.aborted) {
      if (nowSeconds() >= host.expires) {
        throw new Error(`${guest.name} did not finish signing in.`);
      }
      const { devices } = await this.api.listDevices(headers);
      if (devices.some((device) => device.requestHash === hash && device.lastUsedAt > 0)) {
        this.added.emit();
        this.closed.emit();
        return;
      }
      await sleep(POLL_INTERVAL_MS);
    }
  }

  private fail(signal: AbortSignal, err: unknown, fallback: string): void {
    if (signal.aborted) {
      return;
    }
    console.warn(fallback, err);
    this.error.set(err instanceof Error ? err.message : fallback);
    this.phase.set('failed');
  }
}

function nowSeconds(): number {
  return Math.floor(Date.now() / MS_PER_SECOND);
}
