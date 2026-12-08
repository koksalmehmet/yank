// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

// Chrome runs this file as a service worker and loads the helpers here. Firefox lists them before this file in
// manifest.json, so they are already loaded. They are classic scripts that share one scope: readPage and
// the sealing functions come from page-text.js and seal.js.
if (typeof importScripts === 'function') {
  importScripts('seal.js', 'page-text.js');
}

const api = globalThis.browser ?? globalThis.chrome;

const SOURCE = 'Save from the browser';
const PAGE_TEXT_ATTACHMENT = 'page.txt';
const PAGE_TEXT_MAX_BYTES = 512 * 1024;
const TITLE_MAX_BYTES = 1024;
/** A note in Yank holds up to 64 KiB, so a longer selection is cut here and not refused there. */
const SELECTION_MAX_BYTES = 64 * 1024;
/** The server takes at most 2 MiB of sealed item; stay under it with room for the tag and the body's own fields. */
const SEALED_MAX_BYTES = 1.9 * 1024 * 1024;
const BADGE_CLEAR_MS = 4000;
const REQUEST_TIMEOUT_MS = 30_000;
const STORAGE_KEY = 'sendKey';

const MENU_PAGE = 'save-page';
const MENU_LINK = 'save-link';
const MENU_SELECTION = 'save-selection';

const encoder = new TextEncoder();

function truncateUtf8(text, maxBytes) {
  let end = text.length;
  while (end > 0 && encoder.encode(text.slice(0, end)).byteLength > maxBytes) {
    end = Math.floor(end * 0.9);
  }
  const cut = text.slice(0, end);
  const last = cut.charCodeAt(cut.length - 1);
  // A cut between the two halves of a surrogate pair would leave a lone half that strict decoders refuse.
  return last >= 0xd800 && last <= 0xdbff ? cut.slice(0, -1) : cut;
}

function isWebAddress(address) {
  try {
    const url = new URL(address);
    return url.protocol === 'https:' || url.protocol === 'http:';
  } catch {
    return false;
  }
}

class SaveError extends Error {}

function failureMessage(status, code) {
  if (status === 401 || status === 403) {
    return 'The send key was turned off. Make a new one in Devices.';
  }
  if (status === 404) {
    return 'Your server has no inbox key yet. Open Yank on the web once.';
  }
  if (status === 409 && code === 'inbox-key-changed') {
    return 'Your account keys changed. Make a new send key in Devices.';
  }
  if (status === 413 && code === 'quota-exceeded') {
    return 'Your server is out of space.';
  }
  if (status === 413) {
    return 'This page is too big to save.';
  }
  if (status === 429) {
    return 'Too fast. Try again in a moment.';
  }
  return 'Could not save. Try again.';
}

async function post(key, save, address, title, pageText) {
  const payload = {
    v: 1,
    text: address,
    source: SOURCE,
    kind: 'webhook',
    save,
    receivedAt: Math.floor(Date.now() / 1000),
  };
  if (title.length > 0) {
    payload.title = truncateUtf8(title, TITLE_MAX_BYTES);
  }
  if (pageText.length > 0) {
    payload.attachments = [
      { name: PAGE_TEXT_ATTACHMENT, mime: 'text/plain', data: base64UrlEncode(encoder.encode(pageText)) },
    ];
  }
  if (sealedSize(encoder.encode(JSON.stringify(payload)).byteLength) > SEALED_MAX_BYTES) {
    delete payload.attachments;
  }
  const itemId = newItemId();
  const inboxKey = base64UrlDecode(key.inboxKey);
  const { enc, ciphertext } = await sealInboxDocument(inboxKey, key.account, itemId, payload);
  const abort = new AbortController();
  const timer = setTimeout(() => abort.abort(), REQUEST_TIMEOUT_MS);
  try {
    return await send(key, itemId, enc, ciphertext, abort.signal);
  } finally {
    clearTimeout(timer);
  }
}

async function send(key, itemId, enc, ciphertext, signal) {
  let response;
  try {
    response = await fetch(`${key.server}/v1/inbox`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${key.token}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({
        id: itemId,
        inboxKey: key.inboxKey,
        enc: base64UrlEncode(enc),
        ciphertext: base64UrlEncode(ciphertext),
      }),
      redirect: 'error',
      signal,
    });
  } catch (err) {
    console.warn('Could not reach the server.', err);
    throw new SaveError('Could not reach your server.');
  }
  if (response.status === 201) {
    return;
  }
  let code = '';
  try {
    const body = await response.json();
    code = typeof body.error === 'string' ? body.error : '';
  } catch (err) {
    console.warn('The server sent no error code.', err);
  }
  throw new SaveError(failureMessage(response.status, code));
}

async function storedKey() {
  const stored = await api.storage.local.get(STORAGE_KEY);
  return stored[STORAGE_KEY] ?? null;
}

async function readTab(tab) {
  const [injected] = await api.scripting.executeScript({
    target: { tabId: tab.id },
    func: readPage,
    args: [PAGE_TEXT_MAX_BYTES],
  });
  return injected.result;
}

/** What to send for one click: whether it is a page or a note, its text or address, a title and the page text. */
async function itemFor(info, tab) {
  if (info?.menuItemId === MENU_LINK) {
    return { save: 'page', address: info.linkUrl, title: info.linkText ?? '', text: '' };
  }
  if (info?.menuItemId === MENU_SELECTION) {
    return { save: 'note', address: truncateUtf8(info.selectionText, SELECTION_MAX_BYTES), title: tab.title ?? '', text: '' };
  }
  if (!tab || !isWebAddress(tab.url ?? '')) {
    throw new SaveError('Only web pages can be saved.');
  }
  try {
    const page = await readTab(tab);
    return { save: 'page', address: tab.url, title: page.title || tab.title || '', text: page.text };
  } catch (err) {
    console.warn('Could not read the page; saving its address only.', err);
    return { save: 'page', address: tab.url, title: tab.title ?? '', text: '' };
  }
}

async function setBadge(tabId, text, title) {
  try {
    await api.action.setBadgeText({ text, tabId });
    await api.action.setTitle({ title, tabId });
  } catch (err) {
    console.warn('The tab closed before the result could be shown.', err);
  }
}

async function showResult(tabId, text, title) {
  await setBadge(tabId, text, title);
  setTimeout(() => setBadge(tabId, '', 'Save to Yank'), BADGE_CLEAR_MS);
}

async function save(info, tab) {
  const key = await storedKey();
  if (key === null) {
    await api.runtime.openOptionsPage();
    return;
  }
  try {
    const item = await itemFor(info, tab);
    if (info?.menuItemId === MENU_LINK && !isWebAddress(item.address)) {
      throw new SaveError('Only web links can be saved.');
    }
    await post(key, item.save, item.address, item.title, item.text);
    await showResult(tab.id, 'OK', 'Saved to Yank');
  } catch (err) {
    const message = err instanceof SaveError ? err.message : 'Could not save. Try again.';
    if (!(err instanceof SaveError)) {
      console.warn('Could not save to Yank.', err);
    }
    await showResult(tab.id, '!', message);
  }
}

api.runtime.onInstalled.addListener(() => {
  api.contextMenus.create({ id: MENU_PAGE, title: 'Save page to Yank', contexts: ['page'] });
  api.contextMenus.create({ id: MENU_LINK, title: 'Save link to Yank', contexts: ['link'] });
  api.contextMenus.create({ id: MENU_SELECTION, title: 'Save selection to Yank', contexts: ['selection'] });
});

api.action.onClicked.addListener((tab) => save(null, tab));
api.contextMenus.onClicked.addListener((info, tab) => save(info, tab));
