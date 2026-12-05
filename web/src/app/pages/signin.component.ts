// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import {
  Component,
  ElementRef,
  OnDestroy,
  OnInit,
  ViewEncapsulation,
  computed,
  inject,
  signal,
  viewChild,
} from '@angular/core';
import { Router } from '@angular/router';
import { decodePairingCode } from '../crypto/codes';
import { detectPasskeySupport } from '../crypto/passkey';
import { AuthService, BoundPairingRequest, PendingPasskeyUnlock } from '../services/auth.service';
import { ClipboardService } from '../services/clipboard.service';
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

          @if (pairingState(); as activePairing) {
            <h2 #confirmHeading class="trust-heading" tabindex="-1">Approve on your connected device</h2>
            <div class="confirm-block">
              <div class="confirm-code-row">
                <p class="confirm-code" [attr.aria-label]="'Confirmation code ' + activePairing.confirmationSpaced">
                  {{ activePairing.confirmationSpaced }}
                </p>
                <button type="button" class="btn" (click)="copyConfirmationCode(activePairing.confirmationSpaced)">
                  {{ confirmationCopied() ? 'Copied' : 'Copy' }}
                </button>
              </div>
              <p class="confirm-caption">Enter this code on the already-connected device to finish pairing.</p>
              @if (confirmationCopyError(); as copyErr) {
                <p class="error-text sheet-error" role="alert">{{ copyErr }}</p>
              }
            </div>

            <div class="waiting-row">
              <span class="waiting-status">
                <i class="status-dot" aria-hidden="true"></i>
                Waiting for approval · {{ remainingLabel() }}
              </span>
              <button type="button" class="btn" (click)="cancelPairing()">Cancel</button>
            </div>
          } @else if (pendingUnlock(); as pending) {
            <h2 class="trust-heading">Finish passkey sign-in</h2>
            <p class="status-notice" role="status">{{ pendingUnlockNotice(pending) }}</p>

            <form (submit)="submitPairingCode($event)">
              <div class="field-group">
                <label class="field-label" for="pairing-code-input">
                  <span>Pairing code</span>
                  <span class="field-format">7 groups</span>
                </label>
                <textarea
                  #pairingInput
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
                  [attr.aria-describedby]="pairingError() ? 'pairing-error pairing-help' : 'pairing-help'"
                  (input)="onPairingInput($event)"></textarea>
                @if (pairingError()) {
                  <p id="pairing-error" class="error-text" role="alert">
                    <svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                      <circle cx="8" cy="8" r="6" />
                      <path d="M8 5v3.5m0 2.5h.01" />
                    </svg>
                    <span>{{ pairingError() }}</span>
                  </p>
                }
                <p id="pairing-help" class="helper-text">
                  On an already-connected device, open Devices (or Settings → Sync) → Add a device. No connected device? Recover your account in a Yank app with your recovery key first.
                </p>
              </div>

              <div class="auth-actions">
                <button type="submit" class="btn primary full" [disabled]="busy() || checkingServer()">
                  {{ busy() ? 'Connecting…' : 'Continue' }}
                </button>
                <button type="button" class="btn full" (click)="cancelPendingUnlock()">Back to passkey</button>
              </div>
            </form>
          } @else {
            <div class="segmented" role="tablist" aria-label="Sign-in method" (keydown)="onTabKeydown($event)">
              <button
                #passkeyTab
                id="tab-passkey"
                type="button"
                role="tab"
                aria-controls="panel-passkey"
                [attr.aria-selected]="tab() === 'passkey'"
                [attr.tabindex]="tab() === 'passkey' ? 0 : -1"
                (click)="selectTab('passkey')">
                Passkey
              </button>
              <button
                #pairingTab
                id="tab-pairing"
                type="button"
                role="tab"
                aria-controls="panel-pairing"
                [attr.aria-selected]="tab() === 'pairing'"
                [attr.tabindex]="tab() === 'pairing' ? 0 : -1"
                (click)="selectTab('pairing')">
                Pairing code
              </button>
            </div>

            @if (tab() === 'passkey') {
              <div id="panel-passkey" role="tabpanel" aria-labelledby="tab-passkey">
                <form (submit)="submitPasskey($event)">
                  @if (!passkeySupported()) {
                    <p class="status-notice" role="status">Passkeys are not available in this browser. Pair this browser with a code instead.</p>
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

                  <div class="auth-actions">
                    <button type="submit" class="btn primary full" [disabled]="busy() || checkingServer() || !passkeySupported()">
                      {{ busy() ? 'Signing in…' : 'Sign in with passkey' }}
                    </button>
                    <button type="button" class="btn full" [disabled]="busy() || checkingServer()" (click)="openPairingFlow()">
                      Pair this browser
                    </button>
                  </div>
                </form>
              </div>
            } @else {
              <div id="panel-pairing" role="tabpanel" aria-labelledby="tab-pairing">
                <form (submit)="submitPairingCode($event)">
                  <div class="field-group">
                    <label class="field-label" for="pairing-code-input">
                      <span>Pairing code</span>
                      <span class="field-format">7 groups</span>
                    </label>
                    <textarea
                      #pairingInput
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
                      [attr.aria-describedby]="pairingError() ? 'pairing-error pairing-help' : 'pairing-help'"
                      (input)="onPairingInput($event)"></textarea>
                    @if (pairingError()) {
                      <p id="pairing-error" class="error-text" role="alert">
                        <svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                          <circle cx="8" cy="8" r="6" />
                          <path d="M8 5v3.5m0 2.5h.01" />
                        </svg>
                        <span>{{ pairingError() }}</span>
                      </p>
                    }
                    <p id="pairing-help" class="helper-text">
                      On an already-connected device, open Devices (or Settings → Sync) → Add a device. No connected device? Recover your account in a Yank app with your recovery key first.
                    </p>
                  </div>

                  <div class="auth-actions">
                    <button type="submit" class="btn primary full" [disabled]="busy() || checkingServer()">
                      {{ busy() ? 'Connecting…' : 'Continue' }}
                    </button>
                  </div>
                </form>
              </div>
            }
          }
        }

        <span class="sr-only" role="status" aria-live="polite">{{ announcement() }}</span>
      </main>
    </div>
  `,
})
export class SignInComponent implements OnInit, OnDestroy {
  readonly auth = inject(AuthService);
  private readonly api = inject(SyncApiService);
  private readonly clipboard = inject(ClipboardService);
  readonly serverConfig = inject(ServerConfigService);
  readonly oidc = inject(OidcService);
  private readonly router = inject(Router);

  private readonly passkeyTab = viewChild<ElementRef<HTMLButtonElement>>('passkeyTab');
  private readonly pairingTab = viewChild<ElementRef<HTMLButtonElement>>('pairingTab');
  private readonly pairingInput = viewChild<ElementRef<HTMLTextAreaElement>>('pairingInput');
  private readonly confirmHeading = viewChild<ElementRef<HTMLHeadingElement>>('confirmHeading');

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
  readonly confirmationCopied = signal(false);
  readonly confirmationCopyError = signal<string | null>(null);
  readonly announcement = signal('');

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

  private pollAbort: AbortController | null = null;
  private countdownTimer: ReturnType<typeof setInterval> | null = null;
  private userSelectedTab = false;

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
    if (!caps.supported && !this.userSelectedTab && this.pendingUnlock() === null) {
      this.tab.set('pairing');
    }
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
        this.serverError.set('Could not reach the sync server at this address.');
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

  selectTab(next: 'passkey' | 'pairing'): void {
    this.userSelectedTab = true;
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

  openPairingFlow(): void {
    this.selectTab('pairing');
    this.focusPairingInput();
  }

  onTabKeydown(event: KeyboardEvent): void {
    let next: 'passkey' | 'pairing' | null = null;
    if (event.key === 'ArrowRight' || event.key === 'ArrowLeft') {
      next = this.tab() === 'passkey' ? 'pairing' : 'passkey';
    } else if (event.key === 'Home') {
      next = 'passkey';
    } else if (event.key === 'End') {
      next = 'pairing';
    }
    if (!next) {
      return;
    }
    event.preventDefault();
    this.selectTab(next);
    const target = next === 'passkey' ? this.passkeyTab() : this.pairingTab();
    target?.nativeElement.focus();
  }

  onPairingInput(event: Event): void {
    const value = (event.target as HTMLTextAreaElement).value;
    this.pairingCode.set(value);
    if (this.pairingError()) {
      this.pairingError.set(null);
    }
  }

  pendingUnlockNotice(pending: PendingPasskeyUnlock): string {
    if (pending.reason === 'rotated') {
      return 'Account key changed. Enter a pairing code once to unlock your clips and update this passkey.';
    }
    if (pending.reason === 'unwrapped') {
      return 'Passkey verified. Enter a pairing code once to unlock your clips and finish passkey setup.';
    }
    return 'Enter a pairing code from an already-connected device to unlock your clips.';
  }

  cancelPendingUnlock(): void {
    this.stopPolling();
    this.dropPairingRequest();
    this.pendingUnlock.set(null);
    this.pairingError.set(null);
    this.auth.clearPendingPasskey();
  }

  async copyConfirmationCode(code: string): Promise<void> {
    this.confirmationCopyError.set(null);
    const result = await this.clipboard.copyText(code);
    if (result.ok) {
      this.confirmationCopied.set(true);
      this.announcement.set('Copied confirmation code');
      setTimeout(() => {
        this.confirmationCopied.set(false);
      }, 1500);
    } else {
      this.confirmationCopied.set(false);
      this.confirmationCopyError.set(result.message);
    }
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
        this.pairingCode.set('');
        this.pairingError.set(null);
        this.focusPairingInput();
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
      this.confirmationCopied.set(false);
      this.confirmationCopyError.set(null);
      this.pairingState.set(request);
      this.nowSeconds.set(Math.floor(Date.now() / 1000));
      this.startPolling(request);
      this.focusConfirmHeading();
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
    this.focusPairingInput();
  }

  private focusPairingInput(): void {
    setTimeout(() => {
      this.pairingInput()?.nativeElement.focus();
    }, 0);
  }

  private focusConfirmHeading(): void {
    setTimeout(() => {
      this.confirmHeading()?.nativeElement.focus();
    }, 0);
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
          await this.router.navigateByUrl(this.auth.consumeReturnUrl());
          return;
        }
      } catch (err) {
        if (signal.aborted) {
          return;
        }
        this.stopPolling();
        this.dropPairingRequest();
        this.pairingError.set(err instanceof Error ? err.message : 'Pairing failed.');
        this.focusPairingInput();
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
