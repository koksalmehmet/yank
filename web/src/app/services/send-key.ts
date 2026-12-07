// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { base64UrlEncode, utf8Encode } from '../crypto/bytes';
import { x25519PublicFromPrivate } from '../crypto/primitives';

const SEND_KEY_PREFIX = 'yank-send-key-1:';

export interface SendKeyFields {
  readonly serverOrigin: string;
  readonly accountHeader: string;
  readonly token: string;
  readonly name: string;
  readonly kind: 'webhook' | 'agent';
  readonly inboxKey: Uint8Array;
}

/** Builds the version 1 send key a webhook or agent token is used through. */
export async function composeSendKey(fields: SendKeyFields): Promise<string> {
  const inboxPrivate = new Uint8Array(fields.inboxKey);
  let inboxPublic: string;
  try {
    inboxPublic = base64UrlEncode(await x25519PublicFromPrivate(inboxPrivate));
  } finally {
    inboxPrivate.fill(0);
  }
  const payload = {
    server: fields.serverOrigin,
    account: fields.accountHeader,
    token: fields.token,
    name: fields.name,
    kind: fields.kind,
    inboxKey: inboxPublic,
  };
  return `${SEND_KEY_PREFIX}${base64UrlEncode(utf8Encode(JSON.stringify(payload)))}`;
}
