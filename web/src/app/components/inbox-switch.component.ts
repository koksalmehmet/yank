// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Component, OnInit, ViewEncapsulation, computed, inject, signal } from '@angular/core';
import { InboxToken } from '../models/sync.models';
import { AuthService } from '../services/auth.service';
import { ClipboardService } from '../services/clipboard.service';
import { composeSendKey } from '../services/send-key';
import { AccountAuth, SyncApiService } from '../services/sync-api.service';
import { ModalDialogDirective } from './modal-dialog.directive';

const EMAIL_TOKEN_NAME = 'Email';
const WEBHOOK_TOKEN_NAME = 'Send to Yank by email';
const EMAIL_ADDRESS_LABEL = 'Email intake URL (POST message/rfc822)';
const EMAIL_TOKEN_LABEL = 'Email bearer token (YANK_EMAIL_TOKEN)';
const WEBHOOK_KEY_LABEL = 'Webhook send key (YANK_SEND_KEY)';
const COPIED_LABEL_MS = 1500;

interface CopyField {
  readonly label: string;
  readonly value: string;
}

function isEmailToken(token: InboxToken): boolean {
  return token.kind === 'email';
}

/** The webhook token the switch made; other webhook tokens belong to the person. */
function isSwitchWebhook(token: InboxToken): boolean {
  return token.kind === 'webhook' && token.name === WEBHOOK_TOKEN_NAME;
}

/** A token the switch owns: the email token and the webhook token it made. */
function isSwitchToken(token: InboxToken): boolean {
  return isEmailToken(token) || isSwitchWebhook(token);
}

/** The "Send to Yank by email" switch: one email token and one webhook token behind a single control. */
@Component({
  selector: 'yank-inbox-switch',
  standalone: true,
  imports: [ModalDialogDirective],
  encapsulation: ViewEncapsulation.None,
  template: `
    <div class="fr">
      <span class="l" id="inbox-switch-label">Send to Yank by email</span>
      <button
        type="button"
        class="switch"
        role="switch"
        aria-labelledby="inbox-switch-label"
        [attr.aria-checked]="on()"
        [disabled]="loading() || busy()"
        (click)="toggle()"></button>
    </div>
    @if (error(); as message) {
      <p class="error-text fr-error" role="alert">{{ message }}</p>
    }
    @if (others().length > 0) {
      <div class="fr">
        <span class="l">Other tokens</span>
      </div>
      @for (token of others(); track token.id) {
        <div class="fr">
          <span class="l">{{ token.name }}</span>
          <button
            type="button"
            class="btn ghost"
            [attr.aria-label]="'Revoke token ' + token.name"
            [disabled]="busy()"
            (click)="revoke(token)">
            Revoke
          </button>
        </div>
      }
    }

    @if (offOpen()) {
      <dialog
        class="scrim"
        yankDialog="dlg-title-inbox-off"
        (click)="!busy() && closeOff()"
        (cancel)="onCancel($event)">
        <section class="sheet" (click)="$event.stopPropagation()">
          <h2 id="dlg-title-inbox-off">Turn off sending by email?</h2>
          <p class="sheet-note">The email address and the webhook address stop working straight away.</p>
          <div class="sheet-actions">
            <button type="button" class="btn" [disabled]="busy()" (click)="closeOff()">Cancel</button>
            <button type="button" class="btn primary" [disabled]="busy()" (click)="confirmOff()">
              {{ busy() ? 'Turning off…' : 'Turn off' }}
            </button>
          </div>
        </section>
      </dialog>
    }

    @if (created(); as fields) {
      <dialog class="scrim" yankDialog="dlg-title-inbox-on" (cancel)="onCancel($event)">
        <section class="sheet" (click)="$event.stopPropagation()">
          <h2 id="dlg-title-inbox-on">Send to Yank by email</h2>
          <p class="sheet-note">Shown once. Save these before closing.</p>
          @for (field of fields; track field.label) {
            <div class="copy-field">
              <span class="copy-label">{{ field.label }}</span>
              <div class="copy-row">
                <div class="copy-box" tabindex="0">{{ field.value }}</div>
                <button type="button" class="btn" [attr.aria-label]="'Copy ' + field.label" (click)="copy(field)">
                  {{ copiedLabel() === field.label ? 'Copied' : 'Copy' }}
                </button>
              </div>
            </div>
          }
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
export class InboxSwitchComponent implements OnInit {
  private readonly api = inject(SyncApiService);
  private readonly auth = inject(AuthService);
  private readonly clipboard = inject(ClipboardService);

  readonly tokens = signal<readonly InboxToken[]>([]);
  readonly loading = signal(true);
  readonly busy = signal(false);
  readonly error = signal<string | null>(null);
  readonly offOpen = signal(false);
  readonly created = signal<readonly CopyField[] | null>(null);
  readonly copiedLabel = signal<string | null>(null);
  readonly copyError = signal<string | null>(null);

  readonly on = computed(() => this.tokens().some(isEmailToken));
  /** Tokens made some other way, kept here so they can still be revoked. */
  readonly others = computed(() => this.tokens().filter((token) => !isSwitchToken(token)));

  ngOnInit(): void {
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
    if (this.created()) {
      this.dismiss();
    } else {
      this.closeOff();
    }
  }

  dismiss(): void {
    this.created.set(null);
    this.copiedLabel.set(null);
    this.copyError.set(null);
  }

  async copy(field: CopyField): Promise<void> {
    this.copyError.set(null);
    const result = await this.clipboard.copyText(field.value);
    if (!result.ok) {
      this.copiedLabel.set(null);
      this.copyError.set(result.message);
      return;
    }
    this.copiedLabel.set(field.label);
    setTimeout(() => {
      if (this.copiedLabel() === field.label) {
        this.copiedLabel.set(null);
      }
    }, COPIED_LABEL_MS);
  }

  async revoke(token: InboxToken): Promise<void> {
    const headers = this.auth.authHeaders;
    if (!headers || this.busy()) {
      return;
    }
    this.busy.set(true);
    this.error.set(null);
    try {
      await this.api.deleteInboxToken(headers, token.id);
    } catch (err) {
      console.warn('Could not revoke the inbox token.', err);
      this.error.set(`Could not revoke ${token.name}. Try again.`);
    } finally {
      this.busy.set(false);
      await this.refresh();
    }
  }

  async confirmOff(): Promise<void> {
    const headers = this.auth.authHeaders;
    if (!headers || this.busy()) {
      return;
    }
    this.busy.set(true);
    this.error.set(null);
    try {
      for (const token of this.tokens().filter(isSwitchToken)) {
        await this.api.deleteInboxToken(headers, token.id);
      }
      this.offOpen.set(false);
    } catch (err) {
      console.warn('Could not turn off sending by email.', err);
      this.offOpen.set(false);
      this.error.set('Could not turn this off. Try again.');
    } finally {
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
    } catch (err) {
      console.warn('Could not load inbox tokens.', err);
      this.error.set('Could not load this setting.');
    } finally {
      this.loading.set(false);
    }
  }

  private async turnOn(): Promise<void> {
    const headers = this.auth.authHeaders;
    const session = this.auth.session();
    if (!headers || !session || session.serverOrigin !== headers.serverOrigin || this.busy()) {
      return;
    }
    this.busy.set(true);
    this.error.set(null);
    const madeIds: string[] = [];
    try {
      const email = await this.api.createInboxToken(headers, EMAIL_TOKEN_NAME, 'email');
      madeIds.push(email.id);
      const webhook = await this.api.createInboxToken(headers, WEBHOOK_TOKEN_NAME, 'webhook');
      madeIds.push(webhook.id);
      const sendKey = await composeSendKey({
        serverOrigin: headers.serverOrigin,
        accountHeader: session.keys.accountHeader,
        token: webhook.token,
        name: WEBHOOK_TOKEN_NAME,
        kind: 'webhook',
        inboxKey: session.keys.inboxKey,
      });
      this.created.set([
        { label: EMAIL_ADDRESS_LABEL, value: `${headers.serverOrigin}/v1/inbox/email` },
        { label: EMAIL_TOKEN_LABEL, value: email.token },
        { label: WEBHOOK_KEY_LABEL, value: sendKey },
      ]);
    } catch (err) {
      console.warn('Could not turn on sending by email.', err);
      this.error.set('Could not turn this on. Try again.');
      await this.undoTokens(headers, madeIds);
    } finally {
      this.busy.set(false);
      await this.refresh();
    }
  }

  private async undoTokens(headers: AccountAuth, ids: readonly string[]): Promise<void> {
    for (const id of ids) {
      try {
        await this.api.deleteInboxToken(headers, id);
      } catch (err) {
        console.warn('Could not remove a half-made inbox token.', err);
      }
    }
  }
}
