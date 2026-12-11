// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Component, OnInit, ViewEncapsulation, computed, inject, signal } from '@angular/core';
import { BROWSER_SAVE_TOKEN_NAME } from '../models/saved.models';
import { InboxToken } from '../models/sync.models';
import { AuthService } from '../services/auth.service';
import { ClipboardService } from '../services/clipboard.service';
import { composeSendKey } from '../services/send-key';
import { AccountAuth, SyncApiService } from '../services/sync-api.service';
import { isBrowserSaveToken } from './inbox-token-names';
import { ModalDialogDirective } from './modal-dialog.directive';

const SEND_KEY_LABEL = 'Send key for the browser extension';
const COPIED_LABEL_MS = 1500;

/** The "Save from the browser" switch: one webhook token the browser extension saves pages with, owned by its exact name. */
@Component({
  selector: 'yank-browser-save-switch',
  standalone: true,
  imports: [ModalDialogDirective],
  encapsulation: ViewEncapsulation.None,
  template: `
    <div class="fr">
      <span class="l" id="browser-save-label">Save from the browser</span>
      <button
        type="button"
        class="switch"
        role="switch"
        aria-labelledby="browser-save-label"
        [attr.aria-checked]="on()"
        [disabled]="loading() || loadFailed() || busy()"
        (click)="toggle()"></button>
    </div>
    @if (error(); as message) {
      <p class="error-text fr-error" role="alert">{{ message }}</p>
    }
    @if (loadFailed()) {
      <button type="button" class="link-btn" (click)="retry()">Retry</button>
    }

    @if (offOpen()) {
      <dialog class="scrim" yankDialog="dlg-title-browser-off" (click)="!busy() && closeOff()" (cancel)="onCancel($event)">
        <section class="sheet" (click)="$event.stopPropagation()">
          <h2 id="dlg-title-browser-off">Turn off saving from the browser?</h2>
          <p class="sheet-note">The send key in the extension stops working straight away.</p>
          <div class="sheet-actions">
            <button type="button" class="btn" [disabled]="busy()" (click)="closeOff()">Cancel</button>
            <button type="button" class="btn primary" [disabled]="busy()" (click)="confirmOff()">
              {{ busy() ? 'Turning off…' : 'Turn off' }}
            </button>
          </div>
        </section>
      </dialog>
    }

    @if (sendKey(); as key) {
      <dialog class="scrim" yankDialog="dlg-title-browser-on" (cancel)="onCancel($event)">
        <section class="sheet" (click)="$event.stopPropagation()">
          <h2 id="dlg-title-browser-on">Save from the browser</h2>
          <p class="sheet-note">Shown once. Paste it into the extension's options.</p>
          <div class="copy-field">
            <span class="copy-label">{{ sendKeyLabel }}</span>
            <div class="copy-row">
              <div class="copy-box" tabindex="0">{{ key }}</div>
              <button type="button" class="btn" [attr.aria-label]="'Copy ' + sendKeyLabel" (click)="copy(key)">
                {{ copied() ? 'Copied' : 'Copy' }}
              </button>
            </div>
          </div>
          @if (copyError(); as message) {
            <p class="error-text sheet-error" role="alert">{{ message }}</p>
          }
          <div class="sheet-actions">
            <button type="button" class="btn primary" autofocus (click)="dismiss()">Done</button>
          </div>
        </section>
      </dialog>
    }
  `,
})
export class BrowserSaveSwitchComponent implements OnInit {
  private readonly api = inject(SyncApiService);
  private readonly auth = inject(AuthService);
  private readonly clipboard = inject(ClipboardService);

  readonly sendKeyLabel = SEND_KEY_LABEL;
  readonly tokens = signal<readonly InboxToken[]>([]);
  readonly loading = signal(true);
  /** The list of tokens could not be read, so whether the switch is on is not known; the switch waits for a Retry. */
  readonly loadFailed = signal(false);
  readonly busy = signal(false);
  readonly error = signal<string | null>(null);
  readonly offOpen = signal(false);
  readonly sendKey = signal<string | null>(null);
  readonly copied = signal(false);
  readonly copyError = signal<string | null>(null);

  readonly on = computed(() => this.tokens().some(isBrowserSaveToken));

  ngOnInit(): void {
    void this.refresh();
  }

  retry(): void {
    this.error.set(null);
    void this.refresh();
  }

  toggle(): void {
    if (this.on()) {
      this.offOpen.set(true);
    } else {
      void this.turnOn();
    }
  }

  closeOff(): void {
    if (!this.busy()) {
      this.offOpen.set(false);
    }
  }

  onCancel(event: Event): void {
    event.preventDefault();
    if (this.sendKey()) {
      this.dismiss();
    } else {
      this.closeOff();
    }
  }

  dismiss(): void {
    this.sendKey.set(null);
    this.copied.set(false);
    this.copyError.set(null);
  }

  async copy(value: string): Promise<void> {
    this.copyError.set(null);
    const result = await this.clipboard.copyText(value);
    if (!result.ok) {
      this.copied.set(false);
      this.copyError.set(result.message);
      return;
    }
    this.copied.set(true);
    setTimeout(() => this.copied.set(false), COPIED_LABEL_MS);
  }

  async confirmOff(): Promise<void> {
    const headers = this.auth.authHeaders;
    if (!headers || this.busy()) {
      return;
    }
    this.busy.set(true);
    this.error.set(null);
    try {
      for (const token of this.tokens().filter(isBrowserSaveToken)) {
        await this.api.deleteInboxToken(headers, token.id);
      }
    } catch (err) {
      console.warn('Could not turn off saving from the browser.', err);
      this.error.set('Could not turn this off. Try again.');
    } finally {
      this.offOpen.set(false);
      this.busy.set(false);
      await this.refresh();
    }
  }

  private async refresh(): Promise<void> {
    const headers = this.auth.authHeaders;
    if (!headers) {
      return;
    }
    try {
      this.tokens.set(await this.api.listInboxTokens(headers));
      this.loadFailed.set(false);
    } catch (err) {
      console.warn('Could not load inbox tokens.', err);
      this.loadFailed.set(true);
      this.error.set('Could not load this setting.');
    } finally {
      this.loading.set(false);
    }
  }

  private async turnOn(): Promise<void> {
    const headers = this.auth.authHeaders;
    const session = this.auth.session();
    if (this.busy()) {
      return;
    }
    if (!headers || !session || session.serverOrigin !== headers.serverOrigin) {
      this.error.set('Could not turn this on. Sign in again.');
      return;
    }
    this.busy.set(true);
    this.error.set(null);
    let madeId: string | null = null;
    try {
      const webhook = await this.api.createInboxToken(headers, BROWSER_SAVE_TOKEN_NAME, 'webhook');
      madeId = webhook.id;
      this.sendKey.set(
        await composeSendKey({
          serverOrigin: headers.serverOrigin,
          accountHeader: session.keys.accountHeader,
          token: webhook.token,
          name: BROWSER_SAVE_TOKEN_NAME,
          kind: 'webhook',
          inboxKey: session.keys.inboxKey,
        })
      );
    } catch (err) {
      console.warn('Could not turn on saving from the browser.', err);
      this.error.set('Could not turn this on. Try again.');
      await this.undoToken(headers, madeId);
    } finally {
      this.busy.set(false);
      await this.refresh();
    }
  }

  private async undoToken(headers: AccountAuth, id: string | null): Promise<void> {
    if (id === null) {
      return;
    }
    try {
      await this.api.deleteInboxToken(headers, id);
    } catch (err) {
      console.warn('Could not remove a half-made inbox token.', err);
    }
  }
}
