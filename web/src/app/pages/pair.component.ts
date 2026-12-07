// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Component, OnDestroy, OnInit, ViewEncapsulation, computed, inject, signal } from '@angular/core';
import { ActivatedRoute, Router } from '@angular/router';
import { BrandMarkComponent } from '../components/brand-mark.component';
import { decodePairingCode } from '../crypto/codes';
import { AuthService, BoundPairingHello } from '../services/auth.service';
import { ServerConfigService } from '../services/server-config.service';
import { sleep } from '../services/sync-http';

const POLL_INTERVAL_MS = 2000;
const CHECK_GROUP_SIZE = 3;

type PairStage = 'starting' | 'waiting' | 'check' | 'failed';

@Component({
  selector: 'yank-pair',
  standalone: true,
  imports: [BrandMarkComponent],
  encapsulation: ViewEncapsulation.None,
  template: `
    <div class="auth-shell">
      <main class="auth-panel" aria-label="Add device">
        <div class="brand-lockup">
          <yank-mark />
          <h1 class="brand-name">Yank</h1>
          @if (serverHost(); as host) {
            <span class="server-bar">
              <span class="server-host">{{ host }}</span>
            </span>
          }
        </div>

        <h2 class="auth-title">Add device</h2>

        @switch (stage()) {
          @case ('check') {
            <div class="confirm-block" role="status">
              <p class="confirm-code" [attr.aria-label]="'Number ' + spacedDigits()">{{ spacedDigits() }}</p>
              <p class="confirm-caption">Confirm on your other device. It shows the same number.</p>
            </div>
            <div class="waiting-row">
              <span class="waiting-status">
                <i class="status-dot" aria-hidden="true"></i>
                Waiting for your other device
              </span>
              <button type="button" class="btn" (click)="cancel()">Cancel</button>
            </div>
          }
          @case ('failed') {
            <p class="error-text auth-error" role="alert">{{ error() }}</p>
            <div class="auth-actions">
              <button type="button" class="btn full" (click)="goToSignIn()">Back to sign in</button>
            </div>
          }
          @default {
            <div class="waiting-row" role="status">
              <span class="waiting-status">
                <i class="status-dot" aria-hidden="true"></i>
                {{ stage() === 'starting' ? 'Connecting' : 'Waiting for your other device' }}
              </span>
              <button type="button" class="btn" (click)="cancel()">Cancel</button>
            </div>
          }
        }
      </main>
    </div>
  `,
})
export class PairComponent implements OnInit, OnDestroy {
  private readonly auth = inject(AuthService);
  private readonly route = inject(ActivatedRoute);
  private readonly router = inject(Router);
  private readonly serverConfig = inject(ServerConfigService);

  readonly stage = signal<PairStage>('starting');
  readonly digits = signal('');
  readonly error = signal<string | null>(null);
  readonly serverHost = this.serverConfig.displayHost;

  readonly spacedDigits = computed(() => {
    const digits = this.digits();
    return `${digits.slice(0, CHECK_GROUP_SIZE)} ${digits.slice(CHECK_GROUP_SIZE)}`;
  });

  private hello: BoundPairingHello | null = null;
  private pollAbort: AbortController | null = null;

  ngOnInit(): void {
    const code = this.route.snapshot.fragment;
    void this.router.navigate([], { relativeTo: this.route, replaceUrl: true });
    void this.start(code);
  }

  ngOnDestroy(): void {
    this.stopPairing();
  }

  cancel(): void {
    this.stopPairing();
    void this.goToSignIn();
  }

  async goToSignIn(): Promise<void> {
    await this.router.navigateByUrl('/signin');
  }

  private async start(code: string | null): Promise<void> {
    if (!code) {
      this.fail('This link has no pairing code. Choose Add device on your other device to get a new one.');
      return;
    }
    if (!this.serverConfig.hasServer()) {
      this.fail('Choose your sync server on the sign-in page first, then open the link again.');
      return;
    }
    const decoded = await decodePairingCode(code, true);
    if (!decoded.ok) {
      this.fail('This link is not a valid pairing link. Choose Add device on your other device to get a new one.');
      return;
    }
    try {
      this.hello = await this.auth.beginPairing2(code);
    } catch (err) {
      this.fail(err instanceof Error ? err.message : 'Could not start pairing.');
      return;
    }
    this.stage.set('waiting');
    const controller = new AbortController();
    this.pollAbort = controller;
    await this.pollUntilDone(this.hello, controller.signal);
  }

  private async pollUntilDone(hello: BoundPairingHello, signal: AbortSignal): Promise<void> {
    while (!signal.aborted) {
      try {
        const progress = await this.auth.pollPairing2(hello, signal);
        if (signal.aborted) {
          return;
        }
        if (progress.state === 'paired') {
          this.stopPairing();
          await this.router.navigateByUrl(this.auth.consumeReturnUrl());
          return;
        }
        if (progress.state === 'check') {
          this.digits.set(progress.digits);
          this.stage.set('check');
        }
      } catch (err) {
        if (signal.aborted) {
          return;
        }
        this.stopPairing();
        this.fail(err instanceof Error ? err.message : 'Pairing failed.');
        return;
      }
      await sleep(POLL_INTERVAL_MS);
    }
  }

  private fail(message: string): void {
    this.error.set(message);
    this.stage.set('failed');
  }

  private stopPairing(): void {
    this.pollAbort?.abort();
    this.pollAbort = null;
    this.hello?.mlkemSeed.fill(0);
    this.hello = null;
  }
}
