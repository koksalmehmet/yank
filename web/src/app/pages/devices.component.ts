// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Component, OnInit, ViewEncapsulation, computed, inject, signal } from '@angular/core';
import { Router } from '@angular/router';
import { AddDeviceComponent } from '../components/add-device.component';
import { InboxSwitchComponent, isSwitchToken } from '../components/inbox-switch.component';
import { ModalDialogDirective } from '../components/modal-dialog.directive';
import { handleRadioGroupKeydown } from '../components/radio-group';
import { IconComponent, IconName } from '../components/icon.component';
import { TopbarComponent } from '../components/topbar.component';
import { detectPasskeySupport, signalAcceptedPasskeys, signalUnknownPasskey } from '../crypto/passkey';
import {
  DeviceEntry,
  InboxToken,
  InboxTokenKind,
  PasskeySummary,
  detectBrowserName,
  formatRelativeUsed,
  formatShortDate,
} from '../models/sync.models';
import { AuthService } from '../services/auth.service';
import { ClipStoreService } from '../services/clip-store.service';
import { ClipboardService } from '../services/clipboard.service';
import { KeyRotationService, RECOVERY_REQUIRED_MESSAGE, RotationResult } from '../services/key-rotation.service';
import { LibraryStoreService } from '../services/library-store.service';
import { AccountKeys } from '../crypto/protocol';
import { composeSendKey } from '../services/send-key';
import { SyncApiService } from '../services/sync-api.service';

const millisPerSecond = 1000;
const secondsPerDay = 24 * 60 * 60;
const tokenKinds: readonly InboxTokenKind[] = ['webhook', 'agent', 'email'];
const inboxSendGuideUrl = 'https://github.com/koksalmehmet/yank/blob/main/server/README.md#send-to-the-inbox';
const EMAIL_TOKEN_LABEL = 'Email bearer token (YANK_EMAIL_TOKEN)';
const EMAIL_ADDRESS_LABEL = 'Email intake URL (POST message/rfc822)';
const AGENT_KEY_LABEL = 'Agent send key (YANK_SEND_KEY for yank-send mcp)';
const WEBHOOK_KEY_LABEL = 'Webhook send key (YANK_SEND_KEY)';
const inboxEmailGuideUrl = 'https://github.com/koksalmehmet/yank/blob/main/server/README.md#email-into-the-inbox';

interface CreatedTokenDisplay {
  readonly name: string;
  readonly kind: InboxTokenKind;
  readonly secretLabel: string;
  readonly token: string;
  readonly addressLabel: string | null;
  readonly addressUrl: string | null;
  readonly guideLabel: string;
  readonly guideUrl: string;
}

function removalMessage(name: string, result: RotationResult): string {
  const parts = [`${name} removed.`];
  if (result.devicesToAddAgain.length > 0) {
    const names = new Intl.ListFormat('en', { style: 'long', type: 'conjunction' }).format(result.devicesToAddAgain);
    parts.push(`${names} must be added again.`);
  }
  if (!result.passkeyUpdated) {
    parts.push('Your passkey still holds the old key, so add it again.');
  }
  return parts.join(' ');
}

@Component({
  selector: 'yank-devices',
  standalone: true,
  imports: [AddDeviceComponent, IconComponent, InboxSwitchComponent, ModalDialogDirective, TopbarComponent],
  encapsulation: ViewEncapsulation.None,
  template: `
    <div class="app-screen">
      <yank-topbar />

      <main class="page-body">
        <div class="settings-col">
          <section class="section-block" aria-labelledby="h-devices">
            <div class="section-head">
              <h1 id="h-devices">Devices</h1>
              @if (canRemove()) {
                <button type="button" class="btn primary" (click)="addDeviceOpen.set(true)">Add device</button>
              }
            </div>
            @if (canRemove() && rotationSupported() && !hasRecoveryData()) {
              <p class="status-notice" role="status">{{ recoveryRequiredMessage }}</p>
            }
            @if (removalNotice(); as notice) {
              <p class="status-notice" role="status">{{ notice }}</p>
            }
            @if (devicesError(); as error) {
              <div class="section-error" role="alert">
                <p class="error-text">{{ error }}</p>
                <button type="button" class="btn compact" [disabled]="devicesLoading()" (click)="refreshDevices()">Retry</button>
              </div>
            }
            <div>
              @if (devicesLoading() && sortedDevices().length === 0) {
                <div class="list-state" role="status">
                  <span class="spinner" aria-hidden="true"></span>
                  <span>Loading devices…</span>
                </div>
              } @else if (sortedDevices().length === 0) {
                @if (!devicesError()) {
                  <div class="empty-row">No signed-in devices</div>
                }
              } @else {
                @for (item of sortedDevices(); track item.id) {
                  <div class="item-row">
                    <span class="item-icon" aria-hidden="true">
                      <yank-icon [name]="deviceIcon(item.kind)" [size]="20" />
                    </span>
                    <div class="item-main">
                      <span class="item-name">{{ item.name }}</span>
                      <p class="item-meta">{{ deviceMeta(item) }}</p>
                      @if (busyId() === item.id && !item.current) {
                        <p class="item-status" role="status">Removing…</p>
                      }
                    </div>
                    @if (item.current) {
                      <span class="item-tag">This browser</span>
                    } @else if (canRemoveDevices()) {
                      <button
                        type="button"
                        class="btn ghost"
                        [attr.aria-label]="'Remove ' + item.name"
                        [disabled]="busyId() === item.id"
                        (click)="openRemoveDevice(item)">
                        Remove
                      </button>
                    }
                  </div>
                }
              }
            </div>
            <div class="form">
              <yank-inbox-switch (changed)="refreshTokens()" />
              <div class="fr">
                <button type="button" class="link-btn" (click)="openCreateModal()">New token…</button>
              </div>
              @if (recoveryLabel(); as label) {
                <div class="fr">
                  <span class="l">Recovery key</span>
                  <span class="fr-value">{{ label }}</span>
                </div>
              }
              <div class="fr">
                <span class="l">Server</span>
                <span class="fr-value">{{ serverHost() }}</span>
              </div>
            </div>
          </section>

          <section class="section-block" aria-labelledby="h-passkeys">
            <div class="section-head">
              <h2 id="h-passkeys">Passkeys</h2>
              @if (passkeySupported()) {
                <button
                  type="button"
                  class="btn"
                  (click)="openPasskeyModal()">
                  Add passkey
                </button>
              }
            </div>
            @if (passkeyNotice()) {
              <p class="status-notice" role="status">{{ passkeyNotice() }}</p>
            }
            @if (passkeysError(); as error) {
              <div class="section-error" role="alert">
                <p class="error-text">{{ error }}</p>
                <button type="button" class="btn compact" [disabled]="passkeysLoading()" (click)="refreshPasskeys()">Retry</button>
              </div>
            }
            <div>
              @if (passkeysLoading() && passkeys().length === 0) {
                <div class="list-state" role="status">
                  <span class="spinner" aria-hidden="true"></span>
                  <span>Loading passkeys…</span>
                </div>
              } @else if (passkeys().length === 0) {
                @if (!passkeysError()) {
                  <div class="empty-row">
                    {{ passkeySupported() ? 'No passkeys yet. Add one to sign in without a pairing code.' : 'Passkeys are not supported in this browser.' }}
                  </div>
                }
              } @else {
                @for (pk of passkeys(); track pk.id) {
                  <div class="item-row">
                    <div class="item-main">
                      <div class="item-title-line">
                        <span class="item-name">{{ pk.name }}</span>
                        @if (passkeyBadge(pk); as badge) {
                          <span class="muted-badge">{{ badge }}</span>
                        }
                      </div>
                      <p class="item-meta">{{ passkeyMeta(pk) }}</p>
                    </div>
                    <button
                      type="button"
                      class="btn"
                      [attr.aria-label]="'Revoke passkey ' + pk.name"
                      [disabled]="busyId() === pk.id"
                      (click)="openRevokePasskey(pk)">
                      Revoke
                    </button>
                  </div>
                }
              }
            </div>
          </section>

          @if (tokensError(); as error) {
            <div class="section-error" role="alert">
              <p class="error-text">{{ error }}</p>
              <button type="button" class="btn compact" (click)="refreshTokens()">Retry</button>
            </div>
          }
          @if (otherTokens().length > 0) {
            <section class="section-block" aria-labelledby="h-tokens">
              <div class="section-head">
                <h2 id="h-tokens">Other tokens</h2>
              </div>
              @for (token of otherTokens(); track token.id) {
                <div class="item-row">
                  <div class="item-main">
                    <div class="item-title-line">
                      <span class="item-name">{{ token.name }}</span>
                    </div>
                    <p class="item-meta">{{ tokenMeta(token) }}</p>
                  </div>
                  <button
                    type="button"
                    class="btn"
                    [attr.aria-label]="'Revoke token ' + token.name"
                    [disabled]="busyId() === token.id"
                    (click)="openRevokeToken(token)">
                    Revoke
                  </button>
                </div>
              }
            </section>
          }
        </div>
      </main>

      @if (passkeyModalOpen()) {
        <dialog
          class="scrim"
          yankDialog="dlg-title-passkey"
          (click)="!addingPasskey() && closePasskeyModal()"
          (cancel)="onDialogCancel($event, addingPasskey(), 'passkey')">
          <section class="sheet" (click)="$event.stopPropagation()">
            <h2 id="dlg-title-passkey">Add passkey</h2>
            <form (submit)="submitPasskey($event)">
              <div class="field-group">
                <label class="field-label" for="passkey-name-input">Name</label>
                <input
                  id="passkey-name-input"
                  autofocus
                  type="text"
                  class="text-input"
                  [class.invalid]="passkeyError() !== null"
                  [disabled]="addingPasskey()"
                  maxlength="64"
                  autocomplete="off"
                  placeholder="MacBook Touch ID"
                  [value]="newPasskeyName()"
                  (input)="onPasskeyNameInput($event)" />
              </div>

              @if (passkeyError()) {
                <p class="error-text sheet-error" role="alert">{{ passkeyError() }}</p>
              }

              <div class="sheet-actions">
                <button type="button" class="btn" [disabled]="addingPasskey()" (click)="closePasskeyModal()">Cancel</button>
                <button type="submit" class="btn primary" [disabled]="addingPasskey()">
                  {{ addingPasskey() ? 'Adding…' : 'Add passkey' }}
                </button>
              </div>
            </form>
          </section>
        </dialog>
      }

      @if (addDeviceOpen()) {
        <yank-add-device (added)="onDeviceAdded($event)" (closed)="addDeviceOpen.set(false)" />
      }

      @if (removeDeviceTarget(); as target) {
        <dialog
          class="scrim"
          yankDialog="dlg-title-remove-device"
          (click)="busyId() !== target.id && closeRemoveDevice()"
          (cancel)="onDialogCancel($event, busyId() === target.id, 'remove-device')">
          <section class="sheet" (click)="$event.stopPropagation()">
            <h2 id="dlg-title-remove-device">Remove {{ target.name }}?</h2>
            <p class="sheet-note">It signs out of Yank straight away and the account key changes. Your other devices keep working.</p>
            @if (addAgainNote(target); as note) {
              <p class="sheet-note">{{ note }}</p>
            }
            @if (removeDeviceError(); as removeError) {
              <p class="error-text sheet-error" role="alert">{{ removeError }}</p>
            }
            <div class="sheet-actions">
              <button type="button" class="btn" [disabled]="busyId() === target.id" (click)="closeRemoveDevice()">Cancel</button>
              <button type="button" class="btn primary" [disabled]="busyId() === target.id" (click)="confirmRemoveDevice(target)">
                {{ busyId() === target.id ? 'Removing…' : 'Remove' }}
              </button>
            </div>
          </section>
        </dialog>
      }

      @if (revokePasskeyTarget(); as target) {
        <dialog
          class="scrim"
          yankDialog="dlg-title-revoke-passkey"
          (click)="busyId() !== target.id && closeRevokePasskey()"
          (cancel)="onDialogCancel($event, busyId() === target.id, 'revoke-passkey')">
          <section class="sheet" (click)="$event.stopPropagation()">
            <h2 id="dlg-title-revoke-passkey">Revoke passkey</h2>
            <p class="sheet-note">Revoking {{ target.name }} signs out its browsers immediately. Change your account key in a Yank app if a browser saved a copy.</p>
            @if (revokePasskeyError()) {
              <p class="error-text sheet-error" role="alert">{{ revokePasskeyError() }}</p>
            }
            <div class="sheet-actions">
              <button type="button" class="btn" [disabled]="busyId() === target.id" (click)="closeRevokePasskey()">Cancel</button>
              <button type="button" class="btn primary" [disabled]="busyId() === target.id" (click)="confirmRevokePasskey(target)">
                {{ busyId() === target.id ? 'Revoking…' : 'Revoke' }}
              </button>
            </div>
          </section>
        </dialog>
      }

      @if (createOpen() || createdToken()) {
        <dialog
          class="scrim"
          [yankDialog]="createdToken() ? 'dlg-title-created' : 'dlg-title-create'"
          (click)="!createdToken() && !creating() && closeCreateModal()"
          (cancel)="onDialogCancel($event, creating(), createdToken() ? 'created-token' : 'create-token')">
          <section class="sheet" (click)="$event.stopPropagation()">
            @if (!createdToken()) {
              <h2 id="dlg-title-create">New token</h2>
              <form (submit)="submitCreate($event)">
                <div class="field-group">
                  <label class="field-label" for="token-name-input">Name</label>
                  <input
                    id="token-name-input"
                    autofocus
                    type="text"
                    class="text-input"
                    [class.invalid]="createError() !== null"
                    [disabled]="creating()"
                    maxlength="64"
                    autocomplete="off"
                    [value]="newName()"
                    (input)="onNameInput($event)" />
                </div>

                <div class="field-group">
                  <span class="field-label" id="token-type-label">Type</span>
                  <div
                    class="segmented three"
                    role="radiogroup"
                    aria-labelledby="token-type-label"
                    (keydown)="onTokenKindKeydown($event)">
                    <button
                      type="button"
                      role="radio"
                      [attr.aria-checked]="newKind() === 'webhook'"
                      [attr.tabindex]="newKind() === 'webhook' ? 0 : -1"
                      [disabled]="creating()"
                      (click)="newKind.set('webhook')">
                      Webhook
                    </button>
                    <button
                      type="button"
                      role="radio"
                      [attr.aria-checked]="newKind() === 'agent'"
                      [attr.tabindex]="newKind() === 'agent' ? 0 : -1"
                      [disabled]="creating()"
                      (click)="newKind.set('agent')">
                      Agent
                    </button>
                    <button
                      type="button"
                      role="radio"
                      [attr.aria-checked]="newKind() === 'email'"
                      [attr.tabindex]="newKind() === 'email' ? 0 : -1"
                      [disabled]="creating()"
                      (click)="newKind.set('email')">
                      Email
                    </button>
                  </div>
                  <p class="helper-text">
                    {{ tokenKindDescription(newKind()) }}
                    <a class="inline-doc-link" [href]="tokenGuideUrl(newKind())" target="_blank" rel="noopener noreferrer">{{ tokenGuideLabel(newKind()) }}</a>
                  </p>
                </div>

                @if (createError()) {
                  <p class="error-text sheet-error" role="alert">{{ createError() }}</p>
                }

                <div class="sheet-actions">
                  <button type="button" class="btn" [disabled]="creating()" (click)="closeCreateModal()">Cancel</button>
                  <button type="submit" class="btn primary" [disabled]="creating()">
                    {{ creating() ? 'Creating…' : 'Create' }}
                  </button>
                </div>
              </form>
            } @else if (createdToken(); as created) {
              <h2 id="dlg-title-created">Token created</h2>
              <p class="sheet-note">
                Shown once. Save it before closing.
                <a class="inline-doc-link" [href]="created.guideUrl" target="_blank" rel="noopener noreferrer">{{ created.guideLabel }}</a>
              </p>
              <div class="token-name-row">
                <span>Name</span>
                <strong>{{ created.name }} · {{ kindLabel(created.kind) }}</strong>
              </div>
              <div class="copy-field">
                <span class="copy-label">{{ created.secretLabel }}</span>
                <div class="copy-box" tabindex="0" autofocus>{{ created.token }}</div>
              </div>
              @if (created.addressUrl && created.addressLabel) {
                <div class="copy-field">
                  <span class="copy-label">{{ created.addressLabel }}</span>
                  <div class="copy-row">
                    <div class="copy-box" tabindex="0">{{ created.addressUrl }}</div>
                    <button type="button" class="btn" [attr.aria-label]="'Copy ' + created.addressLabel" (click)="copyAddress(created.addressUrl)">
                      {{ addressCopied() ? 'Copied' : 'Copy' }}
                    </button>
                  </div>
                </div>
              }
              @if (copyError(); as err) {
                <p class="error-text sheet-error" role="alert">{{ err }}</p>
              }
              <div class="sheet-actions">
                <button type="button" class="btn primary" (click)="dismissCreatedToken()">Done</button>
              </div>
            }
          </section>
        </dialog>
      }

      @if (revokeTarget(); as target) {
        <dialog
          class="scrim"
          yankDialog="dlg-title-revoke"
          (click)="busyId() !== target.id && closeRevokeToken()"
          (cancel)="onDialogCancel($event, busyId() === target.id, 'revoke-token')">
          <section class="sheet" (click)="$event.stopPropagation()">
            <h2 id="dlg-title-revoke">Revoke token</h2>
            <p class="sheet-note">{{ target.name }} will stop working immediately.</p>
            @if (revokeError()) {
              <p class="error-text sheet-error" role="alert">{{ revokeError() }}</p>
            }
            <div class="sheet-actions">
              <button type="button" class="btn" [disabled]="busyId() === target.id" (click)="closeRevokeToken()">Cancel</button>
              <button type="button" class="btn primary" [disabled]="busyId() === target.id" (click)="confirmRevoke(target)">
                {{ busyId() === target.id ? 'Revoking…' : 'Revoke' }}
              </button>
            </div>
          </section>
        </dialog>
      }

      <span class="sr-only" role="status" aria-live="polite">{{ announcement() }}</span>
    </div>
  `,
})
export class DevicesComponent implements OnInit {
  private readonly api = inject(SyncApiService);
  private readonly auth = inject(AuthService);
  private readonly clipboard = inject(ClipboardService);
  private readonly clips = inject(ClipStoreService);
  private readonly libraries = inject(LibraryStoreService);
  private readonly rotation = inject(KeyRotationService);
  private readonly router = inject(Router);

  readonly devicesLoading = signal(true);
  readonly devicesError = signal<string | null>(null);
  readonly passkeysLoading = signal(true);
  readonly passkeysError = signal<string | null>(null);
  readonly tokensError = signal<string | null>(null);

  readonly devices = signal<readonly DeviceEntry[]>([]);
  readonly passkeys = signal<readonly PasskeySummary[]>([]);
  readonly tokens = signal<readonly InboxToken[]>([]);
  readonly busyId = signal<string | null>(null);

  readonly passkeySupported = signal(true);
  readonly passkeyModalOpen = signal(false);
  readonly newPasskeyName = signal('');
  readonly addingPasskey = signal(false);
  readonly passkeyError = signal<string | null>(null);
  readonly passkeyNotice = signal<string | null>(null);
  readonly addDeviceOpen = signal(false);
  readonly removeDeviceTarget = signal<DeviceEntry | null>(null);
  readonly removeDeviceError = signal<string | null>(null);
  readonly recoveryRequiredMessage = RECOVERY_REQUIRED_MESSAGE;
  private readonly hasRecoveryData = signal(false);
  readonly canRemoveDevices = computed(() => this.canRemove() && this.rotationSupported() && this.hasRecoveryData());
  private readonly recoverySetAt = signal<number | null>(null);
  readonly recoveryLabel = computed(() => {
    const setAt = this.recoverySetAt();
    return setAt === null ? null : `Saved ${formatShortDate(setAt)}`;
  });
  readonly removalNotice = signal<string | null>(null);
  /** False on a server that cannot change the account key, where removing a device would leave the old key working. */
  readonly rotationSupported = signal(false);
  readonly revokePasskeyTarget = signal<PasskeySummary | null>(null);
  readonly revokePasskeyError = signal<string | null>(null);

  readonly createOpen = signal(false);
  readonly newName = signal('');
  readonly newKind = signal<InboxTokenKind>('webhook');
  readonly creating = signal(false);
  readonly createError = signal<string | null>(null);

  readonly createdToken = signal<CreatedTokenDisplay | null>(null);
  readonly addressCopied = signal(false);
  readonly copyError = signal<string | null>(null);
  readonly revokeTarget = signal<InboxToken | null>(null);
  readonly revokeError = signal<string | null>(null);
  readonly announcement = signal('');

  private passkeyUserId = '';
  private openPasskeyOnReady = false;

  readonly otherTokens = computed(() => this.tokens().filter((token) => !isSwitchToken(token)));

  readonly serverHost = computed(() => {
    const origin = this.auth.session()?.serverOrigin;
    return origin ? new URL(origin).host : '';
  });

  readonly canRemove = computed(() => this.auth.session()?.scope === 'account');

  readonly sortedDevices = computed<readonly DeviceEntry[]>(() =>
    [...this.devices()].sort((a, b) => {
      if (a.current !== b.current) {
        return a.current ? -1 : 1;
      }
      return b.lastSeenAt - a.lastSeenAt;
    })
  );

  ngOnInit(): void {
    const navState = window.history.state as Record<string, unknown> | null;
    if (navState && navState['openPasskey'] === true) {
      this.openPasskeyOnReady = true;
    }
    void this.initPage();
  }

  private async initPage(): Promise<void> {
    const caps = await detectPasskeySupport();
    this.passkeySupported.set(caps.supported);
    void this.loadRotationSupport();
    if (this.openPasskeyOnReady && caps.supported) {
      this.openPasskeyOnReady = false;
      this.openPasskeyModal();
    }
    await Promise.allSettled([
      this.refreshDevices(),
      this.refreshPasskeys(),
      this.refreshTokens(),
    ]);
  }

  private async loadRotationSupport(): Promise<void> {
    const origin = this.auth.authHeaders?.serverOrigin;
    if (!origin) {
      return;
    }
    try {
      this.rotationSupported.set(await this.rotation.supported(origin));
    } catch (error) {
      console.warn('Could not check whether the server can change the account key.', error);
    }
  }

  async refreshDevices(): Promise<void> {
    const headers = this.auth.authHeaders;
    if (!headers) {
      return;
    }
    this.devicesLoading.set(true);
    this.devicesError.set(null);
    try {
      const list = await this.api.listDevices(headers);
      this.devices.set(list.devices);
      this.recoverySetAt.set(list.recoverySetAt);
      this.hasRecoveryData.set(list.recoveryData !== null);
    } catch (error) {
      console.warn('Could not load signed-in devices.', error);
      this.devicesError.set('Could not load signed-in devices.');
    } finally {
      this.devicesLoading.set(false);
    }
  }

  async refreshPasskeys(): Promise<void> {
    const headers = this.auth.authHeaders;
    if (!headers) {
      return;
    }
    this.passkeysLoading.set(true);
    this.passkeysError.set(null);
    try {
      const passkeyList = await this.api.listPasskeys(headers);
      this.passkeyUserId = passkeyList.userId;
      const sortedPasskeys = [...passkeyList.passkeys].sort((a, b) => b.created - a.created);
      this.passkeys.set(sortedPasskeys);
      void this.syncPasskeysWithManager(sortedPasskeys);
    } catch (error) {
      console.warn('Could not load passkeys.', error);
      this.passkeysError.set('Could not load passkeys.');
    } finally {
      this.passkeysLoading.set(false);
    }
  }

  async refreshTokens(): Promise<void> {
    const headers = this.auth.authHeaders;
    if (!headers) {
      return;
    }
    this.tokensError.set(null);
    try {
      const tokens = await this.api.listInboxTokens(headers);
      this.tokens.set([...tokens].sort((a, b) => b.created - a.created));
    } catch (error) {
      console.warn('Could not load inbox tokens.', error);
      this.tokensError.set('Could not load inbox tokens.');
    }
  }

  private async syncPasskeysWithManager(list: readonly PasskeySummary[]): Promise<void> {
    const byUser = new Map<string, string[]>();
    if (this.passkeyUserId) {
      byUser.set(this.passkeyUserId, []);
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

  deviceMeta(item: DeviceEntry): string {
    const seen = item.lastSeenAt > 0 ? item.lastSeenAt : item.createdAt;
    if (item.current || Math.floor(Date.now() / millisPerSecond) - seen <= secondsPerDay) {
      return 'Up to date';
    }
    return `Can’t reach it since ${formatShortDate(seen)}`;
  }

  deviceIcon(kind: string): IconName {
    switch (kind) {
      case 'browser':
        return 'browser';
      case 'phone':
        return 'phone';
      case 'laptop':
        return 'laptop';
      default:
        return 'desktop';
    }
  }

  passkeyBadge(pk: PasskeySummary): string | null {
    if (!pk.hasPrf) {
      return 'Code each time';
    }
    if (pk.seedInvalidated || !pk.hasWrappedSeed) {
      return 'Code needed once';
    }
    return null;
  }

  passkeyMeta(pk: PasskeySummary): string {
    const added = formatShortDate(pk.created);
    const used = pk.lastUsed ? `Last used ${formatRelativeUsed(pk.lastUsed)}` : 'Never used';
    if (!pk.hasPrf) {
      return `Needs a pairing code each time · Added ${added} · ${used}`;
    }
    if (pk.seedInvalidated) {
      return `Account key changed · needs a pairing code once · Added ${added} · ${used}`;
    }
    if (!pk.hasWrappedSeed) {
      return `Needs a pairing code on next sign-in · Added ${added} · ${used}`;
    }
    return `Unlocks keys directly · Added ${added} · ${used}`;
  }

  kindLabel(kind: InboxTokenKind): string {
    if (kind === 'agent') {
      return 'Agent';
    }
    if (kind === 'email') {
      return 'Email';
    }
    return 'Webhook';
  }

  tokenKindDescription(kind: InboxTokenKind): string {
    if (kind === 'agent') {
      return 'Creates a send key for local AI tools using yank-send mcp.';
    }
    if (kind === 'email') {
      return 'Creates a bearer token and intake URL for forwarding email into Yank.';
    }
    return 'Creates a send key for scripts and webhooks using yank-send.';
  }

  tokenGuideUrl(kind: InboxTokenKind): string {
    return kind === 'email' ? inboxEmailGuideUrl : inboxSendGuideUrl;
  }

  tokenGuideLabel(kind: InboxTokenKind): string {
    if (kind === 'agent') {
      return 'MCP setup guide';
    }
    if (kind === 'email') {
      return 'Email setup guide';
    }
    return 'Send to inbox guide';
  }

  onTokenKindKeydown(event: KeyboardEvent): void {
    if (this.creating()) {
      return;
    }
    handleRadioGroupKeydown(event, tokenKinds, this.newKind(), (next) => {
      this.newKind.set(next);
    });
  }

  onDialogCancel(
    event: Event,
    busy: boolean,
    which: 'passkey' | 'remove-device' | 'revoke-passkey' | 'create-token' | 'created-token' | 'revoke-token'
  ): void {
    event.preventDefault();
    if (busy) {
      return;
    }
    if (which === 'passkey') {
      this.closePasskeyModal();
    } else if (which === 'remove-device') {
      this.closeRemoveDevice();
    } else if (which === 'revoke-passkey') {
      this.closeRevokePasskey();
    } else if (which === 'create-token') {
      this.closeCreateModal();
    } else if (which === 'created-token') {
      this.dismissCreatedToken();
    } else {
      this.closeRevokeToken();
    }
  }

  tokenMeta(token: InboxToken): string {
    const kind = this.kindLabel(token.kind);
    const created = formatShortDate(token.created);
    const used = token.lastUsed ? `Last used ${formatRelativeUsed(token.lastUsed)}` : 'Never used';
    return `${kind} · Created ${created} · ${used}`;
  }

  onDeviceAdded(name: string): void {
    this.announcement.set(`${name} added`);
    void this.refreshDevices();
  }

  /** Devices that have not published a wrap key cannot receive the new account key, so they are dropped and added again. */
  addAgainNote(target: DeviceEntry): string | null {
    const names = this.devices()
      .filter((device) => device.id !== target.id && !device.current && (!device.wrapKey || !device.mac))
      .map((device) => device.name);
    if (names.length === 0) {
      return null;
    }
    return `${new Intl.ListFormat('en', { style: 'long', type: 'conjunction' }).format(names)} must be added again.`;
  }

  openRemoveDevice(item: DeviceEntry): void {
    this.removeDeviceError.set(null);
    this.removeDeviceTarget.set(item);
  }

  closeRemoveDevice(): void {
    const target = this.removeDeviceTarget();
    if (target && this.busyId() === target.id) {
      return;
    }
    this.removeDeviceTarget.set(null);
  }

  /** Removing a device changes the account key, so the removed device's copy of it stops working. */
  async confirmRemoveDevice(item: DeviceEntry): Promise<void> {
    this.removeDeviceError.set(null);
    this.busyId.set(item.id);
    try {
      const result = await this.rotation.removeDevice(item.id);
      this.removeDeviceTarget.set(null);
      this.removalNotice.set(removalMessage(item.name, result));
      this.announcement.set(`Removed ${item.name}`);
      await this.refreshDevices();
    } catch (err) {
      console.warn('Could not remove the remote device.', err);
      this.removeDeviceError.set(err instanceof Error ? err.message : 'Could not remove this device. Try again.');
    } finally {
      this.busyId.set(null);
    }
  }

  openPasskeyModal(): void {
    this.newPasskeyName.set(detectBrowserName());
    this.passkeyError.set(null);
    this.passkeyModalOpen.set(true);
  }

  closePasskeyModal(): void {
    if (this.addingPasskey()) {
      return;
    }
    this.passkeyModalOpen.set(false);
    this.passkeyError.set(null);
  }

  onPasskeyNameInput(event: Event): void {
    this.newPasskeyName.set((event.target as HTMLInputElement).value);
    if (this.passkeyError()) {
      this.passkeyError.set(null);
    }
  }

  async submitPasskey(event: Event): Promise<void> {
    event.preventDefault();
    if (this.addingPasskey()) {
      return;
    }
    const name = this.newPasskeyName().trim();
    if (!name) {
      this.passkeyError.set('Enter a passkey name.');
      return;
    }
    this.addingPasskey.set(true);
    this.passkeyError.set(null);
    let registered: { readonly passkey: PasskeySummary; readonly prfWrapped: boolean } | null = null;
    try {
      registered = await this.auth.registerPasskey(name);
    } catch (err) {
      this.passkeyError.set(err instanceof Error ? err.message : 'Unable to add passkey.');
      this.addingPasskey.set(false);
      return;
    } finally {
      if (!registered) {
        this.addingPasskey.set(false);
      }
    }

    if (!registered) {
      return;
    }

    this.passkeyModalOpen.set(false);
    this.addingPasskey.set(false);

    const addedPasskey: PasskeySummary = {
      ...registered.passkey,
      hasWrappedSeed: registered.passkey.hasWrappedSeed || registered.prfWrapped,
    };
    this.passkeys.update((list) => {
      const filtered = list.filter((entry) => entry.id !== addedPasskey.id);
      return [addedPasskey, ...filtered].sort((a, b) => b.created - a.created);
    });
    this.passkeysError.set(null);

    if (!addedPasskey.hasPrf) {
      this.passkeyNotice.set(
        `${addedPasskey.name} was added and will need a pairing code each time you sign in.`
      );
    } else if (!addedPasskey.hasWrappedSeed) {
      this.passkeyNotice.set(
        `${addedPasskey.name} was added and needs a pairing code the next time you sign in.`
      );
    } else {
      this.passkeyNotice.set(`${addedPasskey.name} was added and unlocks keys directly.`);
    }

    const headers = this.auth.authHeaders;
    if (headers) {
      try {
        const updated = await this.api.listPasskeys(headers);
        this.passkeyUserId = updated.userId;
        const sorted = [...updated.passkeys].sort((a, b) => b.created - a.created);
        this.passkeys.set(sorted);
        void this.syncPasskeysWithManager(sorted);
      } catch (err) {
        console.warn('Could not refresh passkeys after adding one.', err);
        this.passkeysError.set('Passkey added, but the list could not be refreshed.');
      }
    }
  }

  openRevokePasskey(target: PasskeySummary): void {
    this.revokePasskeyError.set(null);
    this.revokePasskeyTarget.set(target);
  }

  closeRevokePasskey(): void {
    const target = this.revokePasskeyTarget();
    if (target && this.busyId() === target.id) {
      return;
    }
    this.revokePasskeyTarget.set(null);
    this.revokePasskeyError.set(null);
  }

  async confirmRevokePasskey(target: PasskeySummary): Promise<void> {
    const headers = this.auth.authHeaders;
    if (!headers || this.busyId() === target.id) {
      return;
    }
    const revokingCurrentPasskey = this.auth.session()?.passkeyId === target.id;
    this.revokePasskeyError.set(null);
    this.busyId.set(target.id);
    let revoked = false;
    try {
      await this.api.deletePasskey(headers, target.id);
      revoked = true;
    } catch (err) {
      if (!this.auth.isSignedIn()) {
        this.revokePasskeyTarget.set(null);
        return;
      }
      this.revokePasskeyError.set(err instanceof Error ? err.message : 'Unable to revoke passkey.');
    } finally {
      if (!revoked) {
        this.busyId.set(null);
      }
    }

    if (!revoked) {
      return;
    }

    try {
      await signalUnknownPasskey(target.credentialId);
    } catch (err) {
      console.warn('Could not notify password manager of revoked passkey.', err);
    }

    if (revokingCurrentPasskey) {
      this.busyId.set(null);
      this.revokePasskeyTarget.set(null);
      const pendingWrites = this.clips.detachDeletesForSignOut();
      this.clips.stopSync();
      this.libraries.clear();
      this.auth.clearReturnUrl();
      this.auth.setSessionNotice(null);
      await this.auth.signOut(false, true, true, true, undefined, pendingWrites);
      await this.router.navigateByUrl('/signin');
      return;
    }

    this.passkeys.update((list) => list.filter((entry) => entry.id !== target.id));
    this.revokePasskeyTarget.set(null);
    this.busyId.set(null);
    this.passkeyNotice.set(`${target.name} was revoked.`);

    const [devicesResult, passkeysResult] = await Promise.allSettled([
      this.api.listDevices(headers),
      this.api.listPasskeys(headers),
    ]);
    if (devicesResult.status === 'fulfilled') {
      this.devices.set(devicesResult.value.devices);
      this.devicesError.set(null);
    } else {
      console.warn('Could not refresh signed-in devices after revoking passkey.', devicesResult.reason);
      this.devicesError.set('Could not refresh signed-in devices.');
    }
    if (passkeysResult.status === 'fulfilled') {
      this.passkeyUserId = passkeysResult.value.userId;
      const sorted = [...passkeysResult.value.passkeys].sort((a, b) => b.created - a.created);
      this.passkeys.set(sorted);
      this.passkeysError.set(null);
      void this.syncPasskeysWithManager(sorted);
    } else {
      console.warn('Could not refresh passkeys after revoking one.', passkeysResult.reason);
      this.passkeysError.set('Passkey revoked, but the list could not be refreshed.');
    }
  }

  openCreateModal(): void {
    this.newName.set('');
    this.newKind.set('webhook');
    this.createError.set(null);
    this.createOpen.set(true);
  }

  closeCreateModal(): void {
    if (this.creating()) {
      return;
    }
    this.createOpen.set(false);
    this.createError.set(null);
  }

  onNameInput(event: Event): void {
    this.newName.set((event.target as HTMLInputElement).value);
    if (this.createError()) {
      this.createError.set(null);
    }
  }

  async submitCreate(event: Event): Promise<void> {
    event.preventDefault();
    const headers = this.auth.authHeaders;
    if (!headers || this.creating()) {
      return;
    }
    const name = this.newName().trim();
    if (!name) {
      this.createError.set('Enter a token name.');
      return;
    }
    const kind = this.newKind();
    const session = this.auth.session();
    if (!session || session.serverOrigin !== headers.serverOrigin) {
      this.createError.set('Sign in again, then create the token.');
      return;
    }
    const serverOrigin = headers.serverOrigin;
    this.creating.set(true);
    this.createError.set(null);
    try {
      const created = await this.api.createInboxToken(headers, name, kind);
      const display = await this.createdTokenDisplay(
        name,
        kind,
        created.token,
        serverOrigin,
        session.keys
      );
      this.createOpen.set(false);
      this.addressCopied.set(false);
      this.copyError.set(null);
      this.createdToken.set(display);
      try {
        const updated = await this.api.listInboxTokens(headers);
        this.tokens.set([...updated].sort((a, b) => b.created - a.created));
        this.tokensError.set(null);
      } catch (err) {
        console.warn('Could not refresh inbox tokens after creating one.', err);
        const createdAt = Math.floor(Date.now() / millisPerSecond);
        this.tokens.update((list) => {
          const next = list.some((entry) => entry.id === created.id)
            ? list
            : [{ id: created.id, name, kind, created: createdAt }, ...list];
          return [...next].sort((a, b) => b.created - a.created);
        });
        this.tokensError.set('Token created, but the list could not be refreshed.');
      }
    } catch (err) {
      if (this.createdToken()) {
        console.warn('Could not finish showing the new token.', err);
        return;
      }
      this.createError.set(err instanceof Error ? err.message : 'Unable to create token.');
    } finally {
      this.creating.set(false);
    }
  }

  private async createdTokenDisplay(
    name: string,
    kind: InboxTokenKind,
    token: string,
    serverOrigin: string,
    keys: AccountKeys
  ): Promise<CreatedTokenDisplay> {
    if (kind === 'email') {
      return {
        name,
        kind,
        secretLabel: EMAIL_TOKEN_LABEL,
        token,
        addressLabel: EMAIL_ADDRESS_LABEL,
        addressUrl: `${serverOrigin}/v1/inbox/email`,
        guideLabel: this.tokenGuideLabel(kind),
        guideUrl: this.tokenGuideUrl(kind),
      };
    }
    return {
      name,
      kind,
      secretLabel: kind === 'agent' ? AGENT_KEY_LABEL : WEBHOOK_KEY_LABEL,
      token: await composeSendKey({
        serverOrigin,
        accountHeader: keys.accountHeader,
        token,
        name,
        kind,
        inboxKey: keys.inboxKey,
      }),
      addressLabel: null,
      addressUrl: null,
      guideLabel: this.tokenGuideLabel(kind),
      guideUrl: this.tokenGuideUrl(kind),
    };
  }

  dismissCreatedToken(): void {
    this.createdToken.set(null);
    this.addressCopied.set(false);
    this.copyError.set(null);
  }

  async copyAddress(value: string): Promise<void> {
    this.copyError.set(null);
    const result = await this.clipboard.copyText(value);
    if (result.ok) {
      this.addressCopied.set(true);
      this.announcement.set('Copied');
      setTimeout(() => {
        this.addressCopied.set(false);
      }, 1500);
    } else {
      this.addressCopied.set(false);
      this.copyError.set(result.message);
    }
  }

  openRevokeToken(token: InboxToken): void {
    this.revokeError.set(null);
    this.revokeTarget.set(token);
  }

  closeRevokeToken(): void {
    const target = this.revokeTarget();
    if (target && this.busyId() === target.id) {
      return;
    }
    this.revokeTarget.set(null);
    this.revokeError.set(null);
  }

  async confirmRevoke(target: InboxToken): Promise<void> {
    const headers = this.auth.authHeaders;
    if (!headers || this.busyId() === target.id) {
      return;
    }
    this.revokeError.set(null);
    this.busyId.set(target.id);
    try {
      await this.api.deleteInboxToken(headers, target.id);
      this.tokens.update((list) => list.filter((entry) => entry.id !== target.id));
      this.revokeTarget.set(null);
      this.announcement.set(`Revoked ${target.name}`);
    } catch (err) {
      this.revokeError.set(err instanceof Error ? err.message : 'Unable to revoke token.');
    } finally {
      this.busyId.set(null);
    }
  }
}
