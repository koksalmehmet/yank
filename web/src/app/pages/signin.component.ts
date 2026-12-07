// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Component, OnDestroy, OnInit, ViewEncapsulation, computed, inject, signal } from '@angular/core';
import { Router } from '@angular/router';
import { BrandMarkComponent } from '../components/brand-mark.component';
import { ScanSignInComponent } from '../components/scan-sign-in.component';
import { detectPasskeySupport } from '../crypto/passkey';
import { AuthService, PendingPasskeyUnlock } from '../services/auth.service';
import { DiscoveredOidcProvider, OidcService, TrustedOidcProvider } from '../services/oidc.service';
import { ServerConfigService, validateSyncServerOrigin } from '../services/server-config.service';
import { ApiError, SyncApiService } from '../services/sync-api.service';

interface ProviderDiffRow {
  readonly label: string;
  readonly previous: string;
  readonly current: string;
  readonly changed: boolean;
}

function buildProviderDiff(
  pinned: TrustedOidcProvider,
  discovered: DiscoveredOidcProvider
): readonly ProviderDiffRow[] {
  const fields: readonly { readonly label: string; readonly previous: string; readonly current: string }[] = [
    { label: 'Issuer', previous: pinned.issuer, current: discovered.issuer },
    { label: 'Sign-in host', previous: pinned.authorizationOrigin, current: discovered.authorizationOrigin },
    { label: 'Token host', previous: pinned.tokenOrigin, current: discovered.tokenOrigin },
    { label: 'Keys host', previous: pinned.jwksOrigin, current: discovered.jwksOrigin },
    { label: 'Client ID', previous: pinned.clientId, current: discovered.clientId },
  ];
  return fields.map((field) => ({
    ...field,
    changed: field.previous !== field.current,
  }));
}

@Component({
  selector: 'yank-signin',
  standalone: true,
  imports: [BrandMarkComponent, ScanSignInComponent],
  encapsulation: ViewEncapsulation.None,
  template: `
    <div class="auth-shell">
      <main class="auth-panel" aria-label="Sign in">
        <div class="brand-lockup">
          <yank-mark />
          <h1 class="brand-name">Yank</h1>
          @if (!editingServer() && !serverConfig.pendingSwitch() && serverHost()) {
            <span class="server-bar">
              <span class="server-host" [title]="serverOrigin() ?? ''">{{ serverHost() }}</span>
              <button type="button" class="link-btn" (click)="startEditServer()">Change</button>
            </span>
          }
        </div>

        @if (!editingServer() && !serverConfig.pendingSwitch() && auth.sessionNotice(); as notice) {
          <p class="status-notice" role="status">{{ notice }}</p>
        }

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
          <form novalidate (submit)="submitServer($event)">
            <div class="field-group">
              <label class="field-label" for="server-address-input">Yank sync server address</label>
              <input
                id="server-address-input"
                type="text"
                inputmode="url"
                class="text-input"
                [class.invalid]="serverError() !== null"
                autocomplete="url"
                autocapitalize="none"
                spellcheck="false"
                placeholder="sync.example.com"
                [value]="serverInput()"
                [attr.aria-invalid]="serverError() ? 'true' : null"
                [attr.aria-describedby]="serverError() ? 'server-error server-help' : 'server-help'"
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
              <p id="server-help" class="helper-text">
                Find this address in Yank under Settings → Sync.
              </p>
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
          } @else if (oidc.trustState() === 'changed' && changedProviderRows().length > 0) {
            <h2 class="trust-heading">Identity provider changed</h2>
            <p class="error-text auth-error" role="alert">
              <svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                <circle cx="8" cy="8" r="6" />
                <path d="M8 5v3.5m0 2.5h.01" />
              </svg>
              <span>Review every changed field before trusting the new provider.</span>
            </p>
            <dl class="trust-list">
              @for (row of changedProviderRows(); track row.label) {
                <div class="trust-row" [class.trust-row-changed]="row.changed">
                  <dt class="trust-label">
                    <span>{{ row.label }}</span>
                    @if (row.changed) {
                      <span class="trust-changed-badge">Changed</span>
                    }
                  </dt>
                  @if (row.changed) {
                    <dd class="trust-value trust-value-old">
                      <span class="trust-diff-tag">Trusted</span>
                      <span>{{ row.previous }}</span>
                    </dd>
                    <dd class="trust-value trust-value-new">
                      <span class="trust-diff-tag">Reported</span>
                      <span>{{ row.current }}</span>
                    </dd>
                  } @else {
                    <dd class="trust-value">{{ row.current }}</dd>
                  }
                </div>
              }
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
              <button type="button" class="btn primary full" [disabled]="oidc.busy()" (click)="startEditServer()">
                Change server
              </button>
              <button type="button" class="btn full" [disabled]="oidc.busy()" (click)="approveOidc()">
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

          @if (pendingUnlock(); as pending) {
            <h2 class="trust-heading">Finish passkey sign-in</h2>
            <p class="status-notice" role="status">{{ pendingUnlockNotice(pending) }}</p>

            <yank-scan-sign-in />

            <div class="auth-actions">
              <button type="button" class="btn full" (click)="cancelPendingUnlock()">Back to passkey</button>
            </div>
          } @else {
            <h2 class="auth-title">Sign in</h2>

            <form (submit)="submitPasskey($event)">
              @if (!passkeySupported()) {
                <p class="status-notice" role="status">Passkeys are not available in this browser. Scan the code with Yank on your phone instead.</p>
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
                {{ busy() ? 'Signing in…' : 'Use passkey' }}
              </button>
            </form>

            <div class="divider"><span>or scan with Yank on your phone</span></div>

            <yank-scan-sign-in />
          }
        }
      </main>
    </div>
  `,
})
export class SignInComponent implements OnInit, OnDestroy {
  readonly auth = inject(AuthService);
  private readonly api = inject(SyncApiService);
  readonly serverConfig = inject(ServerConfigService);
  readonly oidc = inject(OidcService);
  private readonly router = inject(Router);

  readonly editingServer = signal(!this.serverConfig.hasServer());
  readonly serverInput = signal(this.serverConfig.origin() ?? this.serverConfig.suggestedOrigin() ?? '');
  readonly serverError = signal<string | null>(null);
  readonly serverWarning = signal<string | null>(null);
  readonly checkingServer = signal(false);

  readonly passkeySupported = signal(true);
  readonly passkeyError = signal<string | null>(null);
  readonly pendingUnlock = signal<PendingPasskeyUnlock | null>(null);
  readonly busy = signal(false);

  readonly serverOrigin = this.serverConfig.origin;
  readonly serverHost = this.serverConfig.displayHost;

  readonly changedProviderRows = computed<readonly ProviderDiffRow[]>(() => {
    const pinned = this.oidc.pinned();
    const discovered = this.oidc.discovered();
    if (!pinned || !discovered) {
      return [];
    }
    return buildProviderDiff(pinned, discovered);
  });

  ngOnInit(): void {
    void this.initPage();
  }

  ngOnDestroy(): void {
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
        this.serverWarning.set('Could not reach the sync server at this address.');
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
      this.pendingUnlock.set(null);
      this.serverConfig.setOrigin(parsed.origin);
      await this.oidc.inspectServerConfig(parsed.origin, info.oidc ?? null);
      this.serverWarning.set(null);
      this.passkeyError.set(null);
      this.editingServer.set(false);
    } catch (err) {
      if (err instanceof ApiError && err.status === 403) {
        this.serverError.set('This web client address is not allowed by that sync server.');
      } else {
        this.serverError.set('Could not reach the sync server at this address.');
      }
    } finally {
      this.checkingServer.set(false);
    }
  }

  startEditServer(): void {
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
      this.editingServer.set(false);
    } catch (err) {
      if (err instanceof ApiError && err.status === 403) {
        this.serverError.set('This web client address is not allowed by that sync server.');
      } else {
        this.serverError.set('Could not reach the sync server at this address.');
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

  pendingUnlockNotice(pending: PendingPasskeyUnlock): string {
    if (pending.reason === 'rotated') {
      return 'Account key changed. Scan with Yank on your phone once to unlock your clips and update this passkey.';
    }
    if (pending.reason === 'unwrapped') {
      return 'Passkey verified. Scan with Yank on your phone once to unlock your clips and finish passkey setup.';
    }
    return 'Scan with Yank on your phone to unlock your clips.';
  }

  cancelPendingUnlock(): void {
    this.pendingUnlock.set(null);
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
        await this.router.navigateByUrl(this.auth.consumeReturnUrl());
        return;
      }
      if (result.outcome === 'pairing-required') {
        this.pendingUnlock.set(result.pending);
      }
    } catch (err) {
      this.passkeyError.set(err instanceof Error ? err.message : 'Unable to sign in with passkey.');
    } finally {
      this.busy.set(false);
    }
  }
}
