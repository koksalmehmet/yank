// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { BROWSER_SAVE_TOKEN_NAME } from '../models/saved.models';
import { InboxToken } from '../models/sync.models';

/** The webhook token the "Send to Yank by email" switch makes. */
export const EMAIL_WEBHOOK_TOKEN_NAME = 'Send to Yank by email';

export function isEmailSwitchWebhook(token: InboxToken): boolean {
  return token.kind === 'webhook' && token.name === EMAIL_WEBHOOK_TOKEN_NAME;
}

export function isBrowserSaveToken(token: InboxToken): boolean {
  return token.kind === 'webhook' && token.name === BROWSER_SAVE_TOKEN_NAME;
}
