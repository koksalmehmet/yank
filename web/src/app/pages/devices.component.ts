// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Component, OnInit, ViewEncapsulation, computed, inject, signal } from '@angular/core';
import { Router } from '@angular/router';
import { AddDeviceComponent } from '../components/add-device.component';
import { BrowserSaveSwitchComponent } from '../components/browser-save-switch.component';
import { InboxSwitchComponent } from '../components/inbox-switch.component';
import { ModalDialogDirective } from '../components/modal-dialog.directive';
import { IconComponent, IconName } from '../components/icon.component';
import { TopbarComponent } from '../components/topbar.component';
import { detectPasskeySupport, signalAcceptedPasskeys, signalUnknownPasskey } from '../crypto/passkey';
import {
  DeviceEntry,
  PasskeySummary,
  detectBrowserName,
  formatRelativeUsed,
  formatShortDate,
} from '../models/sync.models';
import { AuthService } from '../services/auth.service';
import { ClipStoreService } from '../services/clip-store.service';
import { ClipboardService } from '../services/clipboard.service';
import {
  KeyRotationService,
  RECOVERY_REQUIRED_MESSAGE,
  RecoveryNotSavedError,
  RotationResult,
} from '../services/key-rotation.service';
import { LibraryStoreService } from '../services/library-store.service';
import { SyncApiService } from '../services/sync-api.service';
import { ApiError } from '../services/sync-http';

const millisPerSecond = 1000;
const secondsPerDay = 24 * 60 * 60;
const COPIED_LABEL_MS = 2000;
const MAKE_RECOVERY_FAILED = 'Yank couldn’t make a new recovery key. Try again.';
const RECOVERY_COPY_ERROR = 'Could not copy recovery key';
const STALE_PASSKEY_NOTICE = 'Your passkey still holds the old key. It updates the next time you sign in with it.';

/** The line that names the devices a removal leaves unable to sync until they pair again. */
function pairAgainLine(names: readonly string[]): string {
  return `${new Intl.ListFormat('en', { style: 'long', type: 'conjunction' }).format(names)} will need to pair again.`;
}

function removalMessage(name: string, result: RotationResult): string {
  const removed = `${name} removed.`;
  return result.devicesToAddAgain.length > 0 ? `${removed} ${pairAgainLine(result.devicesToAddAgain)}` : removed;
}

@Component({
  selector: 'yank-devices',
  standalone: true,
  imports: [AddDeviceComponent, BrowserSaveSwitchComponent, IconComponent, InboxSwitchComponent, ModalDialogDirective, TopbarComponent],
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
              @if (recoveryLabel(); as label) {
                <div class="fr">
                  <span class="l">Recovery key</span>
                  <span class="fr-value">{{ label }}</span>
                  @if (canMakeRecoveryKey()) {
                    <button type="button" class="btn compact" (click)="openMakeRecovery()">
                      {{ hasRecoveryData() ? 'Make a new one…' : 'Set up a separate one…' }}
                    </button>
                  }
                </div>
              }
              <yank-inbox-switch />
              <yank-browser-save-switch />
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
                    {{ passkeySupported() ? 'No passkeys yet.' : 'Passkeys are not supported in this browser.' }}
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
        <yank-add-device (added)="onDeviceAdded()" (closed)="addDeviceOpen.set(false)" />
      }

      @if (removeDeviceTarget(); as target) {
        <dialog
          class="scrim"
          yankDialog="dlg-title-remove-device"
          (click)="busyId() !== target.id && closeRemoveDevice()"
          (cancel)="onDialogCancel($event, busyId() === target.id, 'remove-device')">
          <section class="sheet" (click)="$event.stopPropagation()">
            <h2 id="dlg-title-remove-device">Remove {{ target.name }}?</h2>
            <p class="sheet-note">It stops syncing. Your other devices keep working.</p>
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

      @if (makeRecoveryOpen()) {
        <dialog
          class="scrim"
          yankDialog="dlg-title-make-recovery"
          (click)="!makingRecovery() && closeMakeRecovery()"
          (cancel)="onDialogCancel($event, makingRecovery(), 'make-recovery')">
          <section class="sheet" (click)="$event.stopPropagation()">
            <h2 id="dlg-title-make-recovery">
              {{ hasRecoveryData() ? 'Make a new recovery key?' : 'Set up a separate recovery key?' }}
            </h2>
            <p class="sheet-note">
              {{ hasRecoveryData() ? 'The old one stops working.' : 'Your devices keep working. Yank shows the new key once.' }}
            </p>
            @if (makeRecoveryError(); as makeError) {
              <p class="error-text sheet-error" role="alert">{{ makeError }}</p>
            }
            <div class="sheet-actions">
              <button type="button" class="btn" [disabled]="makingRecovery()" (click)="closeMakeRecovery()">Cancel</button>
              <button type="button" class="btn primary" [disabled]="makingRecovery()" (click)="confirmMakeRecovery()">
                {{ makingRecovery() ? 'Making…' : hasRecoveryData() ? 'Make new key' : 'Set up' }}
              </button>
            </div>
          </section>
        </dialog>
      }

      @if (newRecoveryKey()) {
        <dialog class="scrim" yankDialog="dlg-title-recovery-key" (cancel)="$event.preventDefault()">
          <section class="sheet" (click)="$event.stopPropagation()">
            <h2 id="dlg-title-recovery-key">Save your recovery key</h2>
            <p class="sheet-note">It is the only way back if you lose every device. Yank shows it once.</p>
            <div class="recovery-code" role="group" aria-label="Recovery key">
              @for (group of recoveryKeyGroups(); track $index) {
                <span>{{ group }}</span>
              }
            </div>
            @if (recoveryCopyError()) {
              <p class="error-text sheet-error" role="alert">{{ recoveryCopyError() }}</p>
            }
            <div class="sheet-actions sheet-actions-split">
              <button type="button" class="btn" autofocus (click)="copyRecoveryKey()">{{ recoveryCopied() ? 'Copied' : 'Copy' }}</button>
              <button type="button" class="btn primary" (click)="confirmRecoveryKeySaved()">I saved it</button>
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

      <span class="sr-only" role="status" aria-live="polite">{{ announcement() }}</span>
    </div>
  `,
})
export class DevicesComponent implements OnInit {
  private readonly api = inject(SyncApiService);
  private readonly auth = inject(AuthService);
  private readonly clips = inject(ClipStoreService);
  private readonly clipboard = inject(ClipboardService);
  private readonly libraries = inject(LibraryStoreService);
  private readonly rotation = inject(KeyRotationService);
  private readonly router = inject(Router);

  readonly devicesLoading = signal(true);
  readonly devicesError = signal<string | null>(null);
  readonly passkeysLoading = signal(true);
  readonly passkeysError = signal<string | null>(null);

  readonly devices = signal<readonly DeviceEntry[]>([]);
  readonly passkeys = signal<readonly PasskeySummary[]>([]);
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
  readonly hasRecoveryData = signal(false);
  readonly canRemoveDevices = computed(() => this.canRemove() && this.rotationSupported() && this.hasRecoveryData());
  /** Undefined until the device list has loaded; null when no recovery key was ever saved. */
  private readonly recoverySetAt = signal<number | null | undefined>(undefined);
  readonly recoveryLabel = computed(() => {
    const setAt = this.recoverySetAt();
    if (setAt === undefined) {
      return null;
    }
    return setAt === null ? 'Not saved yet' : `Saved ${formatShortDate(setAt)}`;
  });
  readonly canMakeRecoveryKey = computed(() => this.canRemove() && this.rotationSupported());
  readonly makeRecoveryOpen = signal(false);
  readonly makingRecovery = signal(false);
  readonly makeRecoveryError = signal<string | null>(null);
  readonly removalNotice = signal<string | null>(null);
  /** The new recovery key while its dialog shows it; the person has not yet confirmed saving it. */
  readonly newRecoveryKey = signal<string | null>(null);
  readonly recoveryKeyGroups = computed(() => (this.newRecoveryKey() ?? '').split('-'));
  readonly recoveryCopied = signal(false);
  readonly recoveryCopyError = signal<string | null>(null);
  /** False on a server that cannot change the account key, where removing a device would leave the old key working. */
  readonly rotationSupported = signal(false);
  readonly revokePasskeyTarget = signal<PasskeySummary | null>(null);
  readonly revokePasskeyError = signal<string | null>(null);

  readonly announcement = signal('');

  private passkeyUserId = '';
  private openPasskeyOnReady = false;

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
    void this.showPendingRecoveryKey();
    if (this.openPasskeyOnReady && caps.supported) {
      this.openPasskeyOnReady = false;
      this.openPasskeyModal();
    }
    await Promise.allSettled([this.refreshDevices(), this.refreshPasskeys()]);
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

  /** Brings back the recovery key of an earlier removal that the person never confirmed saving. */
  private async showPendingRecoveryKey(): Promise<void> {
    try {
      const pending = await this.rotation.pendingRecoveryKey();
      if (pending !== null) {
        this.newRecoveryKey.set(pending);
      }
    } catch (error) {
      console.warn('Could not check for a recovery key that is waiting to be saved.', error);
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
      return 'Scan each time';
    }
    if (!pk.hasWrappedSeed) {
      return 'Scan needed once';
    }
    return null;
  }

  passkeyMeta(pk: PasskeySummary): string {
    const added = formatShortDate(pk.created);
    const used = pk.lastUsed ? `Last used ${formatRelativeUsed(pk.lastUsed)}` : 'Never used';
    if (!pk.hasPrf) {
      return `Needs a scan each time · Added ${added} · ${used}`;
    }
    if (!pk.hasWrappedSeed) {
      return `Needs a scan on next sign-in · Added ${added} · ${used}`;
    }
    return `Unlocks keys directly · Added ${added} · ${used}`;
  }

  onDialogCancel(
    event: Event,
    busy: boolean,
    which: 'passkey' | 'remove-device' | 'make-recovery' | 'revoke-passkey'
  ): void {
    event.preventDefault();
    if (busy) {
      return;
    }
    if (which === 'passkey') {
      this.closePasskeyModal();
    } else if (which === 'remove-device') {
      this.closeRemoveDevice();
    } else if (which === 'make-recovery') {
      this.closeMakeRecovery();
    } else {
      this.closeRevokePasskey();
    }
  }

  onDeviceAdded(): void {
    this.announcement.set('Device added');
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
    return pairAgainLine(names);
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
      this.showRecoveryKey(result.recoveryKey);
      this.removalNotice.set(removalMessage(item.name, result));
      if (!result.passkeyUpdated) {
        this.passkeyNotice.set(STALE_PASSKEY_NOTICE);
      }
      this.announcement.set(`Removed ${item.name}`);
      await this.refreshDevices();
    } catch (err) {
      if (err instanceof RecoveryNotSavedError) {
        this.removeDeviceTarget.set(null);
        await this.showPendingRecoveryKey();
        return;
      }
      console.warn('Could not remove the remote device.', err);
      this.removeDeviceError.set(err instanceof Error ? err.message : 'Could not remove this device. Try again.');
      // The server may have taken the rotation before the call failed, which leaves a new recovery key to save.
      await this.showPendingRecoveryKey();
      await this.refreshDevices();
    } finally {
      this.busyId.set(null);
    }
  }

  private showRecoveryKey(code: string): void {
    this.recoveryCopied.set(false);
    this.recoveryCopyError.set(null);
    this.newRecoveryKey.set(code);
  }

  openMakeRecovery(): void {
    this.makeRecoveryError.set(null);
    this.makeRecoveryOpen.set(true);
  }

  closeMakeRecovery(): void {
    if (!this.makingRecovery()) {
      this.makeRecoveryOpen.set(false);
    }
  }

  /** Makes the new recovery key, or the first one, and shows it once. */
  async confirmMakeRecovery(): Promise<void> {
    this.makeRecoveryError.set(null);
    this.makingRecovery.set(true);
    try {
      this.showRecoveryKey(await this.rotation.makeRecoveryKey());
      this.makeRecoveryOpen.set(false);
      await this.refreshDevices();
    } catch (err) {
      if (err instanceof RecoveryNotSavedError) {
        this.makeRecoveryOpen.set(false);
        await this.showPendingRecoveryKey();
        return;
      }
      console.warn('Could not make a new recovery key.', err);
      this.makeRecoveryError.set(err instanceof Error && !(err instanceof ApiError) ? err.message : MAKE_RECOVERY_FAILED);
      // The server may have taken the key before the answer was lost, which leaves a new key to save.
      await this.showPendingRecoveryKey();
    } finally {
      this.makingRecovery.set(false);
    }
  }

  async copyRecoveryKey(): Promise<void> {
    const key = this.newRecoveryKey();
    const origin = this.auth.session()?.serverOrigin;
    if (key === null || !origin) {
      return;
    }
    const result = await this.clipboard.copyText(`Yank recovery key for ${origin}\n${this.recoveryKeyGroups().join(' ')}`);
    if (!result.ok) {
      this.recoveryCopyError.set(RECOVERY_COPY_ERROR);
      return;
    }
    this.recoveryCopyError.set(null);
    this.recoveryCopied.set(true);
    setTimeout(() => {
      this.recoveryCopied.set(false);
    }, COPIED_LABEL_MS);
  }

  /** The person saved the key, so this browser forgets it. */
  async confirmRecoveryKeySaved(): Promise<void> {
    try {
      await this.rotation.confirmRecoveryKey();
    } catch (err) {
      console.warn('Could not forget the saved recovery key.', err);
      this.recoveryCopyError.set('Could not finish. Try again.');
      return;
    }
    this.newRecoveryKey.set(null);
    this.announcement.set('Recovery key saved');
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
        `${addedPasskey.name} was added and will need a scan each time you sign in.`
      );
    } else if (!addedPasskey.hasWrappedSeed) {
      this.passkeyNotice.set(
        `${addedPasskey.name} was added and needs a scan the next time you sign in.`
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
}
