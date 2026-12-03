// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Component, OnDestroy, OnInit, ViewEncapsulation, computed, inject, signal } from '@angular/core';
import { Router } from '@angular/router';
import { decodePairingCode } from '../crypto/codes';
import { detectPasskeySupport } from '../crypto/passkey';
import { AuthService, BoundPairingRequest, PendingPasskeyUnlock } from '../services/auth.service';
import { OidcService } from '../services/oidc.service';
import { ServerConfigService, validateSyncServerOrigin } from '../services/server-config.service';
import { ApiError, SyncApiService } from '../services/sync-api.service';

@Component({
  selector: 'yank-signin',
  standalone: true,
  encapsulation: ViewEncapsulation.None,
  template: `
    <div class="auth-shell">
      <main class="auth-panel" aria-label="Sign in">
        <div class="brand-lockup">
          <svg width="20" height="20" viewBox="0 0 20 20" fill="none" stroke="var(--secondary)" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
            <path d="M14.75 7H16a2.75 2.75 0 0 1 2.75 2.75V16A2.75 2.75 0 0 1 16 18.75H9.75A2.75 2.75 0 0 1 7 16v-1.25" />
            <rect x="1.25" y="1.25" width="12" height="12" rx="3" />
            <path d="M10 10 4.75 4.75m0 0h4m-4 0v4" stroke="var(--brand-arrow)" stroke-width="2" />
          </svg>
          <h1 class="wordmark">Yank<span class="dot">.</span></h1>
          @if (!editingServer() && !serverConfig.pendingSwitch() && serverHost()) {
            <span class="server-bar">
              <span class="server-host" [title]="serverOrigin() ?? ''">{{ serverHost() }}</span>
              <button type="button" class="link-btn" (click)="startEditServer()">Change</button>
            </span>
          }
        </div>

        @if (serverConfig.pendingSwitch(); as pending) {
          <h2 class="trust-heading">Switch sync server?</h2>
          <dl class="trust-list">
            <div class="trust-row">
              <dt class="trust-label">Current</dt>
              <dd class="trust-value">{{ pending.current }}</dd>
            </div>
            <div class="trust-row">
              <dt class="trust-label">From link</dt>
              <dd class="trust-value">{{ pending.suggested }}</dd>
            </div>
          </dl>

          @if (serverError()) {
            <p class="error-text auth-error" role="alert">
              <svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                <circle cx="8" cy="8" r="6" />
                <path d="M8 5v3.5m0 2.5h.01" />
              </svg>
              <span>{{ serverError() }}</span>
            </p>
          }

          <div class="auth-actions">
            <button type="button" class="btn primary full" [disabled]="checkingServer()" (click)="keepCurrentServer()">
              Keep current
            </button>
            <button type="button" class="btn full" [disabled]="checkingServer()" (click)="confirmSwitchServer(pending.suggested)">
              {{ checkingServer() ? 'Checking…' : 'Switch server' }}
            </button>
          </div>
        } @else if (editingServer()) {
          <form (submit)="submitServer($event)">
            <div class="field-group">
              <label class="field-label" for="server-address-input">Sync server</label>
              <input
                id="server-address-input"
                type="url"
                class="text-input"
                [class.invalid]="serverError() !== null"
                autocomplete="url"
                autocapitalize="none"
                spellcheck="false"
                placeholder="https://sync.example.com"
                [value]="serverInput()"
                [attr.aria-invalid]="serverError() ? 'true' : null"
                [attr.aria-describedby]="serverError() ? 'server-error' : null"
                (input)="onServerInput($event)" />
              @if (serverError()) {
                <p id="server-error" class="error-text" role="alert">
                  <svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                    <circle cx="8" cy="8" r="6" />
                    <path d="M8 5v3.5m0 2.5h.01" />
                  </svg>
                  <span>{{ serverError() }}</span>
                </p>
              }
            </div>

            <div class="auth-actions">
              <button type="submit" class="btn primary full" [disabled]="checkingServer()">
                {{ checkingServer() ? 'Checking…' : 'Continue' }}
              </button>
              @if (serverConfig.hasServer()) {
                <button type="button" class="btn full" [disabled]="checkingServer()" (click)="cancelEditServer()">Cancel</button>
              }
            </div>
          </form>
        } @else if (oidc.requiresSignIn()) {
          @if (oidc.trustState() === 'loading') {
            <button type="button" class="btn primary full" disabled>Checking SSO…</button>
          } @else if (oidc.trustState() === 'untrusted-first-use' && oidc.discovered(); as provider) {
            <h2 class="trust-heading">Confirm identity provider</h2>
            <dl class="trust-list">
              <div class="trust-row">
                <dt class="trust-label">Issuer</dt>
                <dd class="trust-value">{{ provider.issuer }}</dd>
              </div>
              <div class="trust-row">
                <dt class="trust-label">Sign-in host</dt>
                <dd class="trust-value">{{ provider.authorizationOrigin }}</dd>
              </div>
              @if (provider.tokenOrigin !== provider.authorizationOrigin) {
                <div class="trust-row">
                  <dt class="trust-label">Token host</dt>
                  <dd class="trust-value">{{ provider.tokenOrigin }}</dd>
                </div>
              }
              @if (provider.jwksOrigin !== provider.authorizationOrigin && provider.jwksOrigin !== provider.tokenOrigin) {
                <div class="trust-row">
                  <dt class="trust-label">Keys host</dt>
                  <dd class="trust-value">{{ provider.jwksOrigin }}</dd>
                </div>
              }
              <div class="trust-row">
                <dt class="trust-label">Client ID</dt>
                <dd class="trust-value">{{ provider.clientId }}</dd>
              </div>
            </dl>

            @if (oidc.error()) {
              <p id="oidc-error" class="error-text auth-error" role="alert">
                <svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                  <circle cx="8" cy="8" r="6" />
                  <path d="M8 5v3.5m0 2.5h.01" />
                </svg>
                <span>{{ oidc.error() }}</span>
              </p>
            }

            <div class="auth-actions">
              <button type="button" class="btn primary full" [disabled]="oidc.busy()" (click)="approveOidc()">
                {{ oidc.busy() ? 'Signing in…' : 'Trust and sign in' }}
              </button>
              <button type="button" class="btn full" [disabled]="oidc.busy()" (click)="startEditServer()">
                Change server
              </button>
            </div>
          } @else if (oidc.trustState() === 'changed' && oidc.pinned() && oidc.discovered()) {
            <p class="error-text auth-error" role="alert">
              <svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                <circle cx="8" cy="8" r="6" />
                <path d="M8 5v3.5m0 2.5h.01" />
              </svg>
              <span>Identity provider changed for this server.</span>
            </p>
            <dl class="trust-list">
              <div class="trust-row">
                <dt class="trust-label">Trusted</dt>
                <dd class="trust-value">{{ providerSummary(oidc.pinned()!.issuer, oidc.pinned()!.authorizationOrigin) }}</dd>
              </div>
              <div class="trust-row">
                <dt class="trust-label">Reported</dt>
                <dd class="trust-value">{{ providerSummary(oidc.discovered()!.issuer, oidc.discovered()!.authorizationOrigin) }}</dd>
              </div>
              @if (oidc.pinned()!.clientId !== oidc.discovered()!.clientId) {
                <div class="trust-row">
                  <dt class="trust-label">Client ID</dt>
                  <dd class="trust-value">{{ oidc.pinned()!.clientId }} → {{ oidc.discovered()!.clientId }}</dd>
                </div>
              }
            </dl>
            <div class="auth-actions">
              <button type="button" class="btn primary full" [disabled]="oidc.busy()" (click)="startEditServer()">
                Change server
              </button>
              <button type="button" class="btn danger full" [disabled]="oidc.busy()" (click)="approveOidc()">
                {{ oidc.busy() ? 'Signing in…' : 'Trust new provider' }}
              </button>
            </div>
          } @else if (oidc.trustState() === 'error') {
            <p id="oidc-error" class="error-text auth-error" role="alert">
              <svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                <circle cx="8" cy="8" r="6" />
                <path d="M8 5v3.5m0 2.5h.01" />
              </svg>
              <span>{{ oidc.error() ?? 'Could not verify the identity provider.' }}</span>
            </p>
            <div class="auth-actions">
              <button type="button" class="btn primary full" [disabled]="checkingServer()" (click)="retryServerCheck()">
                Try again
              </button>
              <button type="button" class="btn full" (click)="startEditServer()">Change server</button>
            </div>
          } @else {
            <form (submit)="submitOidc($event)">
              @if (oidc.pinned(); as pinned) {
                <div class="trust-meta">
                  <span class="trust-meta-host" [title]="pinned.issuer">{{ pinned.authorizationOrigin }}</span>
                  <button type="button" class="link-btn" (click)="resetOidcTrust()">Reset SSO</button>
                </div>
              }

              @if (oidc.error()) {
                <p id="oidc-error" class="error-text auth-error" role="alert">
                  <svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                    <circle cx="8" cy="8" r="6" />
                    <path d="M8 5v3.5m0 2.5h.01" />
                  </svg>
                  <span>{{ oidc.error() }}</span>
                </p>
              }

              <button type="submit" class="btn primary full" [disabled]="oidc.busy()">
                {{ oidc.busy() ? 'Signing in…' : 'Sign in with SSO' }}
              </button>
            </form>
          }
        } @else {
          @if (serverWarning()) {
            <p class="error-text auth-error" role="alert">
              <svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                <circle cx="8" cy="8" r="6" />
                <path d="M8 5v3.5m0 2.5h.01" />
              </svg>
              <span>{{ serverWarning() }}</span>
            </p>
          }

          <div class="segmented" role="tablist" aria-label="Sign-in method">
            <button
              type="button"
              role="tab"
              [attr.aria-selected]="tab() === 'passkey'"
              (click)="selectTab('passkey')">
              Passkey
            </button>
            <button
              type="button"
              role="tab"
              [attr.aria-selected]="tab() === 'pairing'"
              (click)="selectTab('pairing')">
              Pairing code
            </button>
          </div>

          @if (tab() === 'passkey' && pendingUnlock() === null) {
            <form (submit)="submitPasskey($event)">
              @if (!passkeySupported()) {
                <p class="status-notice" role="status">Passkeys are not available in this browser. Use a pairing code instead.</p>
              }

              @if (passkeyError()) {
                <p id="passkey-error" class="error-text auth-error" role="alert">
                  <svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                    <circle cx="8" cy="8" r="6" />
                    <path d="M8 5v3.5m0 2.5h.01" />
                  </svg>
                  <span>{{ passkeyError() }}</span>
                </p>
              }

              <button type="submit" class="btn primary full" [disabled]="busy() || checkingServer() || !passkeySupported()">
                {{ busy() ? 'Signing in…' : 'Sign in with passkey' }}
              </button>
            </form>
          } @else if (pairingState() === null) {
            @if (pendingUnlock(); as pending) {
              <p class="status-notice" role="status">{{ pendingUnlockNotice(pending) }}</p>
            }

            <form (submit)="submitPairingCode($event)">
              <div class="field-group">
                <label class="field-label" for="pairing-code-input">
                  <span>Pairing code</span>
                  <span class="field-format">7 groups</span>
                </label>
                <textarea
                  id="pairing-code-input"
                  class="key-input"
                  [class.invalid]="pairingError() !== null"
                  rows="3"
                  autocomplete="off"
                  autocapitalize="characters"
                  spellcheck="false"
                  [placeholder]="pairingPlaceholder"
                  [value]="pairingCode()"
                  [attr.aria-invalid]="pairingError() ? 'true' : null"
                  [attr.aria-describedby]="pairingError() ? 'pairing-error' : 'pairing-help'"
                  (input)="onPairingInput($event)"></textarea>
                @if (pairingError()) {
                  <p id="pairing-error" class="error-text" role="alert">
                    <svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                      <circle cx="8" cy="8" r="6" />
                      <path d="M8 5v3.5m0 2.5h.01" />
                    </svg>
                    <span>{{ pairingError() }}</span>
                  </p>
                } @else {
                  <p id="pairing-help" class="helper-text">Shown in Yank under Add a device.</p>
                }
              </div>

              <div class="auth-actions">
                <button type="submit" class="btn primary full" [disabled]="busy() || checkingServer()">
                  {{ busy() ? 'Connecting…' : 'Continue' }}
                </button>
                @if (pendingUnlock()) {
                  <button type="button" class="btn full" (click)="cancelPendingUnlock()">Back to passkey</button>
                }
              </div>
            </form>
          } @else {
            <div class="confirm-block">
              <p class="confirm-code" [attr.aria-label]="'Confirmation code ' + pairingState()!.confirmationSpaced">
                {{ pairingState()!.confirmationSpaced }}
              </p>
              <p class="confirm-caption">Type on your other device</p>
            </div>

            <div class="waiting-row">
              <span class="waiting-status">
                <i class="status-dot" aria-hidden="true"></i>
                Waiting for approval · {{ remainingLabel() }}
              </span>
              <button type="button" class="btn" (click)="cancelPairing()">Cancel</button>
            </div>
          }
        }
      </main>
    </div>
  `,
})
export class SignInComponent implements OnInit, OnDestroy {
  private readonly auth = inject(AuthService);
  private readonly api = inject(SyncApiService);
  readonly serverConfig = inject(ServerConfigService);
  readonly oidc = inject(OidcService);
  private readonly router = inject(Router);

  readonly pairingPlaceholder = 'XXXX XXXX XXXX XXXX\nXXXX XXXX X';

  readonly editingServer = signal(!this.serverConfig.hasServer());
  readonly serverInput = signal(this.serverConfig.origin() ?? this.serverConfig.suggestedOrigin() ?? '');
  readonly serverError = signal<string | null>(null);
  readonly serverWarning = signal<string | null>(null);
  readonly checkingServer = signal(false);

  readonly tab = signal<'passkey' | 'pairing'>('passkey');
  readonly passkeySupported = signal(true);
  readonly passkeyError = signal<string | null>(null);
  readonly pendingUnlock = signal<PendingPasskeyUnlock | null>(null);
  readonly pairingCode = signal('');
  readonly pairingError = signal<string | null>(null);
  readonly busy = signal(false);
  readonly pairingState = signal<BoundPairingRequest | null>(null);
  readonly nowSeconds = signal(Math.floor(Date.now() / 1000));

  readonly serverOrigin = this.serverConfig.origin;
  readonly serverHost = this.serverConfig.displayHost;

  private pollAbort: AbortController | null = null;
  private countdownTimer: ReturnType<typeof setInterval> | null = null;

  readonly remainingLabel = computed(() => {
    const active = this.pairingState();
    if (!active) {
      return '';
    }
    const left = Math.max(0, active.expires - this.nowSeconds());
    const mins = Math.max(1, Math.ceil(left / 60));
    return `${mins}m left`;
  });

  ngOnInit(): void {
    void this.initPage();
  }

  ngOnDestroy(): void {
    this.stopPolling();
    this.dropPairingRequest();
    this.auth.clearPendingPasskey();
  }

  private async initPage(): Promise<void> {
    await this.oidc.handleCallbackIfPresent();
    void this.checkPasskeySupport();
    const origin = this.serverConfig.origin();
    if (origin) {
      this.editingServer.set(false);
      if (!this.serverConfig.pendingSwitch()) {
        await this.refreshServerInfo(origin);
      }
    } else {
      this.serverInput.set(this.serverConfig.suggestedOrigin() ?? '');
      this.editingServer.set(true);
    }
  }

  private async checkPasskeySupport(): Promise<void> {
    const caps = await detectPasskeySupport();
    this.passkeySupported.set(caps.supported);
  }

  private async refreshServerInfo(origin: string): Promise<boolean> {
    this.checkingServer.set(true);
    this.serverWarning.set(null);
    try {
      const info = await this.api.getInfoForServer(origin);
      await this.oidc.inspectServerConfig(origin, info.oidc ?? null);
      return true;
    } catch (err) {
      if (err instanceof ApiError && err.status === 403) {
        this.serverWarning.set('This web client address is not allowed by the sync server.');
      } else {
        this.serverWarning.set('Could not reach the sync server. Check the address and allowed web origins.');
      }
      return false;
    } finally {
      this.checkingServer.set(false);
    }
  }

  keepCurrentServer(): void {
    this.serverError.set(null);
    this.serverConfig.dismissSuggestion();
    const origin = this.serverConfig.origin();
    if (origin) {
      void this.refreshServerInfo(origin);
    }
  }

  async confirmSwitchServer(suggestedOrigin: string): Promise<void> {
    if (this.checkingServer()) {
      return;
    }
    const parsed = validateSyncServerOrigin(suggestedOrigin);
    if (!parsed.ok) {
      this.serverError.set(parsed.message);
      return;
    }
    this.checkingServer.set(true);
    this.serverError.set(null);
    try {
      const info = await this.api.getInfoForServer(parsed.origin);
      this.stopPolling();
      this.dropPairingRequest();
      this.pendingUnlock.set(null);
      this.serverConfig.setOrigin(parsed.origin);
      await this.oidc.inspectServerConfig(parsed.origin, info.oidc ?? null);
      this.serverWarning.set(null);
      this.passkeyError.set(null);
      this.pairingError.set(null);
      this.editingServer.set(false);
    } catch (err) {
      if (err instanceof ApiError && err.status === 403) {
        this.serverError.set('This web client address is not allowed by that sync server.');
      } else {
        this.serverError.set('Could not reach that sync server. Check the address and allowed web origins.');
      }
    } finally {
      this.checkingServer.set(false);
    }
  }

  startEditServer(): void {
    this.stopPolling();
    this.dropPairingRequest();
    this.pendingUnlock.set(null);
    this.auth.clearPendingPasskey();
    this.serverConfig.dismissSuggestion();
    this.serverInput.set(this.serverConfig.origin() ?? '');
    this.serverError.set(null);
    this.serverWarning.set(null);
    this.editingServer.set(true);
  }

  cancelEditServer(): void {
    if (!this.serverConfig.hasServer()) {
      return;
    }
    this.serverError.set(null);
    this.editingServer.set(false);
  }

  onServerInput(event: Event): void {
    this.serverInput.set((event.target as HTMLInputElement).value);
    if (this.serverError()) {
      this.serverError.set(null);
    }
  }

  async submitServer(event: Event): Promise<void> {
    event.preventDefault();
    if (this.checkingServer()) {
      return;
    }
    const parsed = validateSyncServerOrigin(this.serverInput());
    if (!parsed.ok) {
      this.serverError.set(parsed.message);
      return;
    }
    this.checkingServer.set(true);
    this.serverError.set(null);
    try {
      const info = await this.api.getInfoForServer(parsed.origin);
      this.serverConfig.setOrigin(parsed.origin);
      await this.oidc.inspectServerConfig(parsed.origin, info.oidc ?? null);
      this.serverWarning.set(null);
      this.passkeyError.set(null);
      this.pairingError.set(null);
      this.editingServer.set(false);
    } catch (err) {
      if (err instanceof ApiError && err.status === 403) {
        this.serverError.set('This web client address is not allowed by that sync server.');
      } else {
        this.serverError.set('Could not reach that sync server. Check the address and allowed web origins.');
      }
    } finally {
      this.checkingServer.set(false);
    }
  }

  retryServerCheck(): void {
    const origin = this.serverConfig.origin();
    if (origin) {
      void this.refreshServerInfo(origin);
    }
  }

  resetOidcTrust(): void {
    const origin = this.serverConfig.origin();
    if (origin) {
      this.oidc.forgetTrustedProvider(origin);
    }
  }

  async approveOidc(): Promise<void> {
    const origin = this.serverConfig.origin();
    if (!origin || this.oidc.busy()) {
      return;
    }
    try {
      await this.oidc.approveAndStartLogin(origin);
    } catch {
      // Error signal is set by OidcService.
    }
  }

  async submitOidc(event: Event): Promise<void> {
    event.preventDefault();
    const origin = this.serverConfig.origin();
    if (!origin || this.oidc.busy()) {
      return;
    }
    try {
      await this.oidc.startLogin(origin);
    } catch {
      // Error signal is set by OidcService.
    }
  }

  selectTab(next: 'passkey' | 'pairing'): void {
    if (this.tab() === next) {
      return;
    }
    this.stopPolling();
    this.dropPairingRequest();
    this.pendingUnlock.set(null);
    this.auth.clearPendingPasskey();
    this.passkeyError.set(null);
    this.pairingError.set(null);
    this.tab.set(next);
  }

  onPairingInput(event: Event): void {
    const value = (event.target as HTMLTextAreaElement).value;
    this.pairingCode.set(value);
    if (this.pairingError()) {
      this.pairingError.set(null);
    }
  }

  providerSummary(issuer: string, authOrigin: string): string {
    return issuer.replace(/\/+$/, '') === authOrigin ? issuer : `${issuer} (${authOrigin})`;
  }

  pendingUnlockNotice(pending: PendingPasskeyUnlock): string {
    if (pending.reason === 'rotated') {
      return 'Account key changed. Enter a pairing code once to unlock your clips and update this passkey.';
    }
    if (pending.reason === 'unwrapped') {
      return 'Passkey verified. Enter a pairing code once to unlock your clips and finish passkey setup.';
    }
    return 'Passkey verified. This authenticator cannot unlock keys on its own, so enter a pairing code from another device.';
  }

  cancelPendingUnlock(): void {
    this.stopPolling();
    this.dropPairingRequest();
    this.pendingUnlock.set(null);
    this.pairingError.set(null);
    this.auth.clearPendingPasskey();
  }

  async submitPasskey(event: Event): Promise<void> {
    event.preventDefault();
    if (this.busy() || this.checkingServer() || !this.passkeySupported()) {
      return;
    }
    this.passkeyError.set(null);
    this.busy.set(true);
    try {
      const result = await this.auth.signInWithPasskey();
      if (result.outcome === 'signed-in') {
        await this.router.navigateByUrl('/history');
        return;
      }
      if (result.outcome === 'pairing-required') {
        this.pendingUnlock.set(result.pending);
        this.pairingCode.set('');
        this.pairingError.set(null);
      }
    } catch (err) {
      this.passkeyError.set(err instanceof Error ? err.message : 'Unable to sign in with passkey.');
    } finally {
      this.busy.set(false);
    }
  }

  async submitPairingCode(event: Event): Promise<void> {
    event.preventDefault();
    if (this.busy() || this.checkingServer()) {
      return;
    }
    this.pairingError.set(null);
    const decoded = await decodePairingCode(this.pairingCode());
    if (!decoded.ok) {
      if (decoded.reason === 'character') {
        this.pairingError.set('That pairing code has a mistyped character.');
      } else if (decoded.reason === 'length') {
        this.pairingError.set('Enter all 7 groups.');
      } else {
        this.pairingError.set('That pairing code did not pass its check group.');
      }
      return;
    }
    this.busy.set(true);
    try {
      const request = await this.auth.beginPairing(this.pairingCode());
      this.pairingState.set(request);
      this.nowSeconds.set(Math.floor(Date.now() / 1000));
      this.startPolling(request);
    } catch (err) {
      this.pairingError.set(err instanceof Error ? err.message : 'Could not start pairing.');
    } finally {
      this.busy.set(false);
    }
  }

  cancelPairing(): void {
    this.stopPolling();
    this.dropPairingRequest();
    this.pairingError.set(null);
  }

  private startPolling(request: BoundPairingRequest): void {
    this.stopPolling();
    const controller = new AbortController();
    this.pollAbort = controller;
    this.countdownTimer = setInterval(() => {
      this.nowSeconds.set(Math.floor(Date.now() / 1000));
    }, 1000);
    void this.runPairingLoop(request, controller.signal);
  }

  private async runPairingLoop(request: BoundPairingRequest, signal: AbortSignal): Promise<void> {
    while (!signal.aborted) {
      try {
        const result = await this.auth.pollPairing(request, signal);
        if (result === 'paired') {
          this.stopPolling();
          this.dropPairingRequest();
          this.pendingUnlock.set(null);
          await this.router.navigateByUrl('/history');
          return;
        }
      } catch (err) {
        if (signal.aborted) {
          return;
        }
        this.stopPolling();
        this.dropPairingRequest();
        this.pairingError.set(err instanceof Error ? err.message : 'Pairing failed.');
        return;
      }
      await this.wait(2000, signal);
    }
  }

  private dropPairingRequest(): void {
    this.pairingState()?.mlkemSeed.fill(0);
    this.pairingState.set(null);
  }

  private stopPolling(): void {
    if (this.pollAbort) {
      this.pollAbort.abort();
      this.pollAbort = null;
    }
    if (this.countdownTimer !== null) {
      clearInterval(this.countdownTimer);
      this.countdownTimer = null;
    }
  }

  private wait(ms: number, signal: AbortSignal): Promise<void> {
    return new Promise((resolve) => {
      const timer = setTimeout(resolve, ms);
      signal.addEventListener(
        'abort',
        () => {
          clearTimeout(timer);
          resolve();
        },
        { once: true }
      );
    });
  }
}
