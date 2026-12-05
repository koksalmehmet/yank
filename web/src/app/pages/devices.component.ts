// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Component, OnInit, ViewEncapsulation, computed, inject, signal } from '@angular/core';
import { Router } from '@angular/router';
import { ModalDialogDirective } from '../components/modal-dialog.directive';
import { TopbarComponent } from '../components/topbar.component';
import { base64UrlEncode, utf8Encode } from '../crypto/bytes';
import { x25519PublicFromPrivate } from '../crypto/primitives';
import { detectPasskeySupport, signalAcceptedPasskeys, signalUnknownPasskey } from '../crypto/passkey';
import {
  ClientGrant,
  InboxToken,
  InboxTokenKind,
  PasskeySummary,
  detectBrowserName,
  formatRelativeUsed,
  formatShortDate,
} from '../models/sync.models';
import { AuthService } from '../services/auth.service';
import { ClipStoreService } from '../services/clip-store.service';
import { LibraryStoreService } from '../services/library-store.service';
import { SyncApiService } from '../services/sync-api.service';

const millisPerSecond = 1000;

interface CreatedTokenDisplay {
  readonly name: string;
  readonly kind: InboxTokenKind;
  readonly secretLabel: string;
  readonly token: string;
  readonly addressLabel: string | null;
  readonly addressUrl: string | null;
}

@Component({
  selector: 'yank-devices',
  standalone: true,
  imports: [ModalDialogDirective, TopbarComponent],
  encapsulation: ViewEncapsulation.None,
  template: `
    <div class="app-screen">
      <yank-topbar />

      <main class="page-body">
        <div class="settings-col">
          @if (loadError(); as error) {
            <p class="error-text" role="alert">{{ error }}</p>
          }
          <section class="section-block" aria-labelledby="h-devices">
            <div class="section-head">
              <h1 id="h-devices">Devices</h1>
            </div>
            <div [class.group]="!loading() && sortedGrants().length > 1">
              @if (loading()) {
                <div class="empty-row">Loading…</div>
              } @else if (sortedGrants().length === 0) {
                @if (!loadError()) {
                  <div class="empty-row">No signed-in devices</div>
                }
              } @else {
                @for (item of sortedGrants(); track item.id) {
                  <div class="item-row">
                    <div class="item-main">
                      <div class="item-title-line">
                        <span class="item-name">{{ item.name }}</span>
                        @if (item.id === currentGrantId()) {
                          <span class="muted-badge">This browser</span>
                        }
                      </div>
                      <p class="item-meta">{{ grantMeta(item) }}</p>
                    </div>
                    @if (canSignOut(item)) {
                      <button
                        type="button"
                        class="btn"
                        [disabled]="busyId() === item.id"
                        (click)="signOutGrant(item)">
                        Sign out
                      </button>
                    }
                  </div>
                }
              }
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
            <div [class.group]="!loading() && passkeys().length > 1">
              @if (loading()) {
                <div class="empty-row">Loading…</div>
              } @else if (passkeys().length === 0) {
                @if (!loadError()) {
                  <div class="empty-row">
                    {{ passkeySupported() ? 'No passkeys' : 'Passkeys are not supported in this browser' }}
                  </div>
                }
              } @else {
                @for (pk of passkeys(); track pk.id) {
                  <div class="item-row">
                    <div class="item-main">
                      <div class="item-title-line">
                        <span class="item-name">{{ pk.name }}</span>
                        @if (!pk.hasPrf) {
                          <span class="muted-badge">Pairing required</span>
                        } @else if (pk.seedInvalidated) {
                          <span class="muted-badge">Key changed</span>
                        }
                      </div>
                      <p class="item-meta">{{ passkeyMeta(pk) }}</p>
                    </div>
                    <button
                      type="button"
                      class="btn"
                      [disabled]="busyId() === pk.id"
                      (click)="openRevokePasskey(pk)">
                      Revoke
                    </button>
                  </div>
                }
              }
            </div>
          </section>

          <section class="section-block" aria-labelledby="h-tokens">
            <div class="section-head">
              <h2 id="h-tokens">Inbox tokens</h2>
              <button
                type="button"
                class="btn"
                (click)="openCreateModal()">
                New token
              </button>
            </div>
            <div [class.group]="!loading() && tokens().length > 1">
              @if (loading()) {
                <div class="empty-row">Loading…</div>
              } @else if (tokens().length === 0) {
                @if (!loadError()) {
                  <div class="empty-row">No inbox tokens</div>
                }
              } @else {
                @for (token of tokens(); track token.id) {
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
                      [disabled]="busyId() === token.id"
                      (click)="openRevokeToken(token)">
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
        <dialog class="scrim" yankDialog="dlg-title-passkey" (click)="closePasskeyModal()" (cancel)="closePasskeyModal()">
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
                <button type="button" class="btn" (click)="closePasskeyModal()">Cancel</button>
                <button type="submit" class="btn primary" [disabled]="addingPasskey()">
                  {{ addingPasskey() ? 'Adding…' : 'Add passkey' }}
                </button>
              </div>
            </form>
          </section>
        </dialog>
      }

      @if (revokePasskeyTarget(); as target) {
        <dialog class="scrim" yankDialog="dlg-title-revoke-passkey" (click)="revokePasskeyTarget.set(null)" (cancel)="revokePasskeyTarget.set(null)">
          <section class="sheet" (click)="$event.stopPropagation()">
            <h2 id="dlg-title-revoke-passkey">Revoke passkey</h2>
            <p class="sheet-note">Revoking {{ target.name }} signs out its browsers immediately. Change your account key in a Yank app if a browser saved a copy.</p>
            @if (revokePasskeyError()) {
              <p class="error-text sheet-error" role="alert">{{ revokePasskeyError() }}</p>
            }
            <div class="sheet-actions">
              <button type="button" class="btn" (click)="revokePasskeyTarget.set(null)">Cancel</button>
              <button type="button" class="btn danger" [disabled]="busyId() === target.id" (click)="confirmRevokePasskey(target)">
                Revoke
              </button>
            </div>
          </section>
        </dialog>
      }

      @if (createOpen() || createdToken()) {
        <dialog class="scrim" [yankDialog]="createdToken() ? 'dlg-title-created' : 'dlg-title-create'"
          (click)="!createdToken() && closeCreateModal()" (cancel)="createdToken() ? dismissCreatedToken() : closeCreateModal()">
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
                    maxlength="64"
                    autocomplete="off"
                    [value]="newName()"
                    (input)="onNameInput($event)" />
                </div>

                <div class="field-group">
                  <span class="field-label" id="token-type-label">Type</span>
                  <div class="segmented three" role="radiogroup" aria-labelledby="token-type-label">
                    <button
                      type="button"
                      role="radio"
                      [attr.aria-checked]="newKind() === 'webhook'"
                      (click)="newKind.set('webhook')">
                      Webhook
                    </button>
                    <button
                      type="button"
                      role="radio"
                      [attr.aria-checked]="newKind() === 'agent'"
                      (click)="newKind.set('agent')">
                      Agent
                    </button>
                    <button
                      type="button"
                      role="radio"
                      [attr.aria-checked]="newKind() === 'email'"
                      (click)="newKind.set('email')">
                      Email
                    </button>
                  </div>
                </div>

                @if (createError()) {
                  <p class="error-text sheet-error" role="alert">{{ createError() }}</p>
                }

                <div class="sheet-actions">
                  <button type="button" class="btn" (click)="closeCreateModal()">Cancel</button>
                  <button type="submit" class="btn primary" [disabled]="creating()">
                    {{ creating() ? 'Creating…' : 'Create' }}
                  </button>
                </div>
              </form>
            } @else if (createdToken(); as created) {
              <h2 id="dlg-title-created">Token created</h2>
              <p class="sheet-note">Shown once. Save it before closing.</p>
              <div class="token-name-row">
                <span>Name</span>
                <strong>{{ created.name }} · {{ kindLabel(created.kind) }}</strong>
              </div>
              <div class="copy-field">
                <span class="copy-label">{{ created.secretLabel }}</span>
                <div class="copy-row">
                  <div class="copy-box" tabindex="0" autofocus>{{ created.token }}</div>
                  <button type="button" class="btn primary" [attr.aria-label]="'Copy ' + created.secretLabel.toLowerCase()" (click)="copyValue('token', created.token)">
                    {{ copiedField() === 'token' ? 'Copied' : 'Copy' }}
                  </button>
                </div>
              </div>
              @if (created.addressUrl && created.addressLabel) {
                <div class="copy-field">
                  <span class="copy-label">{{ created.addressLabel }}</span>
                  <div class="copy-row">
                    <div class="copy-box" tabindex="0">{{ created.addressUrl }}</div>
                    <button type="button" class="btn" [attr.aria-label]="'Copy ' + created.addressLabel.toLowerCase()" (click)="copyValue('address', created.addressUrl)">
                      {{ copiedField() === 'address' ? 'Copied' : 'Copy' }}
                    </button>
                  </div>
                </div>
              }
              <div class="sheet-actions">
                <button type="button" class="btn" (click)="dismissCreatedToken()">Done</button>
              </div>
            }
          </section>
        </dialog>
      }

      @if (revokeTarget(); as target) {
        <dialog class="scrim" yankDialog="dlg-title-revoke" (click)="revokeTarget.set(null)" (cancel)="revokeTarget.set(null)">
          <section class="sheet" (click)="$event.stopPropagation()">
            <h2 id="dlg-title-revoke">Revoke token</h2>
            <p class="sheet-note">{{ target.name }} will stop working immediately.</p>
            @if (revokeError()) {
              <p class="error-text sheet-error" role="alert">{{ revokeError() }}</p>
            }
            <div class="sheet-actions">
              <button type="button" class="btn" (click)="revokeTarget.set(null)">Cancel</button>
              <button type="button" class="btn danger" [disabled]="busyId() === target.id" (click)="confirmRevoke(target)">
                Revoke
              </button>
            </div>
          </section>
        </dialog>
      }
    </div>
  `,
})
export class DevicesComponent implements OnInit {
  private readonly api = inject(SyncApiService);
  private readonly auth = inject(AuthService);
  private readonly clips = inject(ClipStoreService);
  private readonly libraries = inject(LibraryStoreService);
  private readonly router = inject(Router);

  readonly loading = signal(true);
  readonly loadError = signal<string | null>(null);
  readonly grants = signal<readonly ClientGrant[]>([]);
  readonly passkeys = signal<readonly PasskeySummary[]>([]);
  readonly tokens = signal<readonly InboxToken[]>([]);
  readonly busyId = signal<string | null>(null);

  readonly passkeySupported = signal(true);
  readonly passkeyModalOpen = signal(false);
  readonly newPasskeyName = signal('');
  readonly addingPasskey = signal(false);
  readonly passkeyError = signal<string | null>(null);
  readonly passkeyNotice = signal<string | null>(null);
  readonly revokePasskeyTarget = signal<PasskeySummary | null>(null);
  readonly revokePasskeyError = signal<string | null>(null);

  readonly createOpen = signal(false);
  readonly newName = signal('');
  readonly newKind = signal<InboxTokenKind>('webhook');
  readonly creating = signal(false);
  readonly createError = signal<string | null>(null);

  readonly createdToken = signal<CreatedTokenDisplay | null>(null);
  readonly copiedField = signal<'token' | 'address' | null>(null);
  readonly revokeTarget = signal<InboxToken | null>(null);
  readonly revokeError = signal<string | null>(null);

  private passkeyUserId = '';

  readonly currentGrantId = computed(() => this.auth.session()?.grantId ?? '');

  readonly sortedGrants = computed<readonly ClientGrant[]>(() => {
    const currentId = this.currentGrantId();
    return [...this.grants()].sort((a, b) => {
      if (a.id === currentId) {
        return -1;
      }
      if (b.id === currentId) {
        return 1;
      }
      return b.lastUsedAt - a.lastUsedAt;
    });
  });

  ngOnInit(): void {
    void this.initPage();
  }

  private async initPage(): Promise<void> {
    const caps = await detectPasskeySupport();
    this.passkeySupported.set(caps.supported);
    await this.refresh();
  }

  async refresh(): Promise<void> {
    const headers = this.auth.authHeaders;
    if (!headers) {
      return;
    }
    this.loading.set(true);
    this.loadError.set(null);
    try {
      const [grants, passkeyList, tokens] = await Promise.all([
        this.api.listGrants(headers),
        this.api.listPasskeys(headers),
        this.api.listInboxTokens(headers),
      ]);
      this.grants.set(grants);
      this.passkeyUserId = passkeyList.userId;
      const sortedPasskeys = [...passkeyList.passkeys].sort((a, b) => b.created - a.created);
      this.passkeys.set(sortedPasskeys);
      this.tokens.set([...tokens].sort((a, b) => b.created - a.created));
      void this.syncPasskeysWithManager(sortedPasskeys);
    } catch (error) {
      console.warn('Could not load device settings.', error);
      this.loadError.set('Could not load device settings. Refresh the page to try again.');
    } finally {
      this.loading.set(false);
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

  grantMeta(item: ClientGrant): string {
    const kind = item.kind === 'browser' ? 'Browser' : 'App';
    if (item.id === this.currentGrantId()) {
      return `${kind} · Last used just now`;
    }
    return `${kind} · Last used ${formatRelativeUsed(item.lastUsedAt)}`;
  }

  canSignOut(item: ClientGrant): boolean {
    const session = this.auth.session();
    if (!session) {
      return false;
    }
    return session.scope !== 'session' || item.id === session.grantId;
  }

  passkeyMeta(pk: PasskeySummary): string {
    const added = formatShortDate(pk.created);
    const used = pk.lastUsed ? `Last used ${formatRelativeUsed(pk.lastUsed)}` : 'Never used';
    if (!pk.hasPrf || pk.seedInvalidated || !pk.hasWrappedSeed) {
      return `Added ${added} · ${used}`;
    }
    return `Unlocks keys · Added ${added} · ${used}`;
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

  tokenMeta(token: InboxToken): string {
    const kind = this.kindLabel(token.kind);
    const created = formatShortDate(token.created);
    const used = token.lastUsed ? `Last used ${formatRelativeUsed(token.lastUsed)}` : 'Never used';
    return `${kind} · Created ${created} · ${used}`;
  }

  async signOutGrant(item: ClientGrant): Promise<void> {
    const headers = this.auth.authHeaders;
    if (!headers) {
      return;
    }
    if (item.id === this.currentGrantId()) {
      this.clips.stopSync();
      this.libraries.clear();
      await this.auth.signOut(true, true);
      await this.router.navigateByUrl('/signin');
      return;
    }
    this.busyId.set(item.id);
    try {
      await this.api.deleteGrant(headers, item.id);
      this.grants.update((list) => list.filter((entry) => entry.id !== item.id));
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
    try {
      const result = await this.auth.registerPasskey(name);
      if (!result) {
        return;
      }
      this.passkeyModalOpen.set(false);
      if (!result.passkey.hasPrf) {
        this.passkeyNotice.set(
          `${result.passkey.name} was added and will need a pairing code each time you sign in.`
        );
      } else if (!result.prfWrapped) {
        this.passkeyNotice.set(
          `${result.passkey.name} was added and needs a pairing code the next time you sign in.`
        );
      } else {
        this.passkeyNotice.set(null);
      }
      const headers = this.auth.authHeaders;
      if (headers) {
        const updated = await this.api.listPasskeys(headers);
        this.passkeyUserId = updated.userId;
        const sorted = [...updated.passkeys].sort((a, b) => b.created - a.created);
        this.passkeys.set(sorted);
        void this.syncPasskeysWithManager(sorted);
      }
    } catch (err) {
      this.passkeyError.set(err instanceof Error ? err.message : 'Unable to add passkey.');
    } finally {
      this.addingPasskey.set(false);
    }
  }

  openRevokePasskey(target: PasskeySummary): void {
    this.revokePasskeyError.set(null);
    this.revokePasskeyTarget.set(target);
  }

  async confirmRevokePasskey(target: PasskeySummary): Promise<void> {
    const headers = this.auth.authHeaders;
    if (!headers) {
      return;
    }
    const revokingCurrentPasskey = this.auth.session()?.passkeyId === target.id;
    this.revokePasskeyError.set(null);
    this.busyId.set(target.id);
    try {
      await this.api.deletePasskey(headers, target.id);
      await signalUnknownPasskey(target.credentialId);
      if (revokingCurrentPasskey) {
        this.revokePasskeyTarget.set(null);
        this.clips.stopSync();
        this.libraries.clear();
        await this.auth.signOut(false, true);
        await this.router.navigateByUrl('/signin');
        return;
      }
      const [grants, updated] = await Promise.all([
        this.api.listGrants(headers),
        this.api.listPasskeys(headers),
      ]);
      this.grants.set(grants);
      this.passkeyUserId = updated.userId;
      const sorted = [...updated.passkeys].sort((a, b) => b.created - a.created);
      this.passkeys.set(sorted);
      this.revokePasskeyTarget.set(null);
      this.passkeyNotice.set(null);
      void this.syncPasskeysWithManager(sorted);
    } catch (err) {
      if (!this.auth.isSignedIn()) {
        this.revokePasskeyTarget.set(null);
        return;
      }
      this.revokePasskeyError.set(err instanceof Error ? err.message : 'Unable to revoke passkey.');
    } finally {
      this.busyId.set(null);
    }
  }

  openCreateModal(): void {
    this.newName.set('');
    this.newKind.set('webhook');
    this.createError.set(null);
    this.createOpen.set(true);
  }

  closeCreateModal(): void {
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
    const accountHeader = session.keys.accountHeader;
    this.creating.set(true);
    this.createError.set(null);
    try {
      let inboxPublic: string | null = null;
      if (kind !== 'email') {
        const inboxPrivate = new Uint8Array(session.keys.inboxKey);
        try {
          inboxPublic = base64UrlEncode(await x25519PublicFromPrivate(inboxPrivate));
        } finally {
          inboxPrivate.fill(0);
        }
        if (!inboxPublic) {
          throw new Error('Sign in again, then create the token.');
        }
      }
      const created = await this.api.createInboxToken(headers, name, kind);
      const display = this.createdTokenDisplay(
        name,
        kind,
        created.token,
        serverOrigin,
        accountHeader,
        inboxPublic
      );
      this.createOpen.set(false);
      this.copiedField.set(null);
      this.createdToken.set(display);
      try {
        const updated = await this.api.listInboxTokens(headers);
        this.tokens.set([...updated].sort((a, b) => b.created - a.created));
      } catch (err) {
        console.warn('Could not refresh inbox tokens after creating one.', err);
        const createdAt = Math.floor(Date.now() / millisPerSecond);
        this.tokens.update((list) => {
          const next = list.some((entry) => entry.id === created.id)
            ? list
            : [{ id: created.id, name, kind, created: createdAt }, ...list];
          return [...next].sort((a, b) => b.created - a.created);
        });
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

  private createdTokenDisplay(
    name: string,
    kind: InboxTokenKind,
    token: string,
    serverOrigin: string,
    accountHeader: string,
    inboxPublic: string | null
  ): CreatedTokenDisplay {
    if (kind === 'email') {
      return {
        name,
        kind,
        secretLabel: 'Token',
        token,
        addressLabel: 'Email endpoint',
        addressUrl: `${serverOrigin}/v1/inbox/email`,
      };
    }
    if (!inboxPublic) {
      throw new Error('Sign in again, then revoke this token and create it once more.');
    }
    const payload = { server: serverOrigin, account: accountHeader, token, name, kind, inboxKey: inboxPublic };
    return {
      name,
      kind,
      secretLabel: 'Send key',
      token: `yank-send-key-1:${base64UrlEncode(utf8Encode(JSON.stringify(payload)))}`,
      addressLabel: null,
      addressUrl: null,
    };
  }

  dismissCreatedToken(): void {
    this.createdToken.set(null);
    this.copiedField.set(null);
  }

  async copyValue(field: 'token' | 'address', value: string): Promise<void> {
    try {
      await navigator.clipboard.writeText(value);
      this.copiedField.set(field);
      setTimeout(() => {
        if (this.copiedField() === field) {
          this.copiedField.set(null);
        }
      }, 1500);
    } catch (err) {
      console.warn('Could not copy to the clipboard.', err);
    }
  }

  openRevokeToken(token: InboxToken): void {
    this.revokeError.set(null);
    this.revokeTarget.set(token);
  }

  async confirmRevoke(target: InboxToken): Promise<void> {
    const headers = this.auth.authHeaders;
    if (!headers) {
      return;
    }
    this.revokeError.set(null);
    this.busyId.set(target.id);
    try {
      await this.api.deleteInboxToken(headers, target.id);
      this.tokens.update((list) => list.filter((entry) => entry.id !== target.id));
      this.revokeTarget.set(null);
    } catch (err) {
      this.revokeError.set(err instanceof Error ? err.message : 'Unable to revoke token.');
    } finally {
      this.busyId.set(null);
    }
  }
}
