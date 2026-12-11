// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

// A classic script that uses base64UrlDecode from seal.js, which the page loads first.

const SEND_KEY_PREFIX = 'yank-send-key-1:';
const SWITCH_NAME = 'Save from the browser';
const ACCOUNT_PATTERN = /^[0-9a-f]{32}$/;
const TOKEN_BYTES = 32;
const INBOX_KEY_BYTES = 32;

/** What the person pasted is not a send key for this extension; the message is meant to be shown as it is. */
class SendKeyError extends Error {}

/**
 * Reads a version 1 send key. Returns only what sending needs: the server, the account, the inbox token and the
 * inbox public key. The key's own name and kind are checked and not kept.
 */
function parseSendKey(text) {
  const trimmed = text.trim();
  if (!trimmed.startsWith(SEND_KEY_PREFIX)) {
    throw new SendKeyError('This is not a send key. Copy it from Save from the browser in Devices.');
  }
  let fields;
  try {
    fields = JSON.parse(new TextDecoder().decode(base64UrlDecode(trimmed.slice(SEND_KEY_PREFIX.length))));
  } catch {
    throw new SendKeyError('This send key is damaged. Make a new one in Devices.');
  }
  if (fields === null || typeof fields !== 'object') {
    throw new SendKeyError('This send key is damaged. Make a new one in Devices.');
  }
  if (fields.kind !== 'webhook' || fields.name !== SWITCH_NAME) {
    throw new SendKeyError('This key is for something else. Use the one from Save from the browser.');
  }
  let server;
  try {
    const url = new URL(fields.server);
    // Plain http would send the inbox token in the clear, so it is only for a server on this computer.
    const loopback = url.hostname === 'localhost' || url.hostname === '127.0.0.1' || url.hostname === '[::1]';
    const secure = url.protocol === 'https:' || (url.protocol === 'http:' && loopback);
    if (!secure || url.username !== '' || url.password !== '') {
      throw new Error('Unsupported address');
    }
    server = url.origin;
  } catch {
    throw new SendKeyError('This send key has no usable server address.');
  }
  try {
    if (
      typeof fields.account !== 'string' ||
      !ACCOUNT_PATTERN.test(fields.account) ||
      typeof fields.token !== 'string' ||
      base64UrlDecode(fields.token).byteLength !== TOKEN_BYTES ||
      typeof fields.inboxKey !== 'string' ||
      base64UrlDecode(fields.inboxKey).byteLength !== INBOX_KEY_BYTES
    ) {
      throw new Error('Invalid field');
    }
  } catch {
    throw new SendKeyError('This send key is damaged. Make a new one in Devices.');
  }
  return { server, account: fields.account, token: fields.token, inboxKey: fields.inboxKey };
}
