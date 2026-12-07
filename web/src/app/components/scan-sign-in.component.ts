// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Component, OnDestroy, OnInit, ViewEncapsulation, computed, inject, signal } from '@angular/core';
import { Router } from '@angular/router';
import { QrCode, encodeQr } from '../qr/qr-code';
import { AuthService, BoundScanOffer } from '../services/auth.service';
import { sleep } from '../services/sync-http';

const POLL_INTERVAL_MS = 2000;
const CHECK_GROUP_SIZE = 3;
const QUIET_ZONE_MODULES = 4;

type ScanOutcome = 'paired' | 'expired' | 'stopped' | 'failed';

@Component({
  selector: 'yank-scan-sign-in',
  standalone: true,
  encapsulation: ViewEncapsulation.None,
  template: `
    <div class="scan">
      @if (error(); as message) {
        <p class="error-text auth-error" role="alert">{{ message }}</p>
        <button type="button" class="btn full" (click)="restart()">Try again</button>
      } @else if (digits()) {
        <div class="confirm-block" role="status">
          <p class="confirm-code" [attr.aria-label]="'Number ' + spacedDigits()">{{ spacedDigits() }}</p>
          <p class="confirm-caption">Confirm on your other device. It shows the same number.</p>
        </div>
        <button type="button" class="btn full" (click)="restart()">Cancel</button>
      } @else if (qr()) {
        <div class="qr">
          <svg
            [attr.width]="qrPixels"
            [attr.height]="qrPixels"
            [attr.viewBox]="viewBox()"
            shape-rendering="crispEdges"
            role="img"
            aria-label="Pairing code">
            <path class="qr-modules" [attr.d]="modulesPath()" />
          </svg>
        </div>
      } @else {
        <div class="list-state" role="status">
          <span class="spinner" aria-hidden="true"></span>
          <span>Preparing code…</span>
        </div>
      }
    </div>
  `,
})
export class ScanSignInComponent implements OnInit, OnDestroy {
  private readonly auth = inject(AuthService);
  private readonly router = inject(Router);

  readonly qrPixels = 150;
  readonly digits = signal<string | null>(null);
  readonly error = signal<string | null>(null);
  readonly qr = signal<QrCode | null>(null);

  readonly spacedDigits = computed(() => {
    const digits = this.digits() ?? '';
    return `${digits.slice(0, CHECK_GROUP_SIZE)} ${digits.slice(CHECK_GROUP_SIZE)}`;
  });

  readonly viewBox = computed(() => {
    const size = (this.qr()?.size ?? 0) + QUIET_ZONE_MODULES * 2;
    return `${-QUIET_ZONE_MODULES} ${-QUIET_ZONE_MODULES} ${size} ${size}`;
  });

  readonly modulesPath = computed(() => {
    const code = this.qr();
    const parts: string[] = [];
    code?.modules.forEach((row, y) => {
      let x = 0;
      while (x < row.length) {
        if (!row[x]) {
          x++;
          continue;
        }
        const start = x;
        while (x < row.length && row[x]) {
          x++;
        }
        parts.push(`M${start} ${y}h${x - start}v1h${start - x}z`);
      }
    });
    return parts.join('');
  });

  private abort: AbortController | null = null;
  private offer: BoundScanOffer | null = null;

  ngOnInit(): void {
    this.begin();
  }

  ngOnDestroy(): void {
    this.stop();
  }

  restart(): void {
    this.stop();
    this.begin();
  }

  private begin(): void {
    this.error.set(null);
    this.digits.set(null);
    this.qr.set(null);
    const controller = new AbortController();
    this.abort = controller;
    void this.run(controller.signal);
  }

  private stop(): void {
    this.abort?.abort();
    this.abort = null;
    this.offer?.mlkemSeed.fill(0);
    this.offer = null;
  }

  private async run(signal: AbortSignal): Promise<void> {
    let outcome: ScanOutcome = 'expired';
    while (outcome === 'expired' && !signal.aborted) {
      this.digits.set(null);
      outcome = await this.runOffer(signal);
    }
    if (outcome === 'paired') {
      await this.router.navigateByUrl(this.auth.consumeReturnUrl());
    }
  }

  private async runOffer(signal: AbortSignal): Promise<ScanOutcome> {
    let offer: BoundScanOffer;
    try {
      offer = await this.auth.beginScanSignIn();
    } catch (err) {
      return this.failed(signal, err, 'Could not prepare the code.');
    }
    if (signal.aborted) {
      offer.mlkemSeed.fill(0);
      return 'stopped';
    }
    this.offer = offer;
    try {
      this.qr.set(encodeQr(offer.link));
    } catch (err) {
      return this.failed(signal, err, 'Could not draw the code.');
    }
    while (!signal.aborted) {
      if (Math.floor(Date.now() / 1000) >= offer.expires) {
        offer.mlkemSeed.fill(0);
        return 'expired';
      }
      try {
        const progress = await this.auth.pollPairing2(offer, signal);
        if (progress.state === 'paired') {
          return 'paired';
        }
        if (progress.state === 'check') {
          this.digits.set(progress.digits);
        }
      } catch (err) {
        return this.failed(signal, err, 'Pairing failed.');
      }
      await sleep(POLL_INTERVAL_MS);
    }
    return 'stopped';
  }

  private failed(signal: AbortSignal, err: unknown, fallback: string): ScanOutcome {
    if (signal.aborted) {
      return 'stopped';
    }
    this.qr.set(null);
    this.error.set(err instanceof Error ? err.message : fallback);
    return 'failed';
  }
}
