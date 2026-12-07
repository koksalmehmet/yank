// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { SendKeyError, parseSendKey } from './send-key.js';

const api = globalThis.browser ?? globalThis.chrome;
const STORAGE_KEY = 'sendKey';

const form = document.getElementById('form');
const keyInput = document.getElementById('key');
const saveButton = document.getElementById('save');
const removeButton = document.getElementById('remove');
const status = document.getElementById('status');
const error = document.getElementById('error');

function showConnected(key) {
  status.textContent = key === null ? '' : `Saving to ${new URL(key.server).host}.`;
  removeButton.hidden = key === null;
}

async function load() {
  const stored = await api.storage.local.get(STORAGE_KEY);
  showConnected(stored[STORAGE_KEY] ?? null);
}

form.addEventListener('submit', async (event) => {
  event.preventDefault();
  error.textContent = '';
  let key;
  try {
    key = parseSendKey(keyInput.value);
  } catch (err) {
    error.textContent = err instanceof SendKeyError ? err.message : 'This send key could not be read.';
    return;
  }
  saveButton.disabled = true;
  try {
    const granted = await api.permissions.request({ origins: [`${key.server}/*`] });
    if (!granted) {
      error.textContent = `Allow the extension to reach ${new URL(key.server).host}, or it cannot save.`;
      return;
    }
    await api.storage.local.set({ [STORAGE_KEY]: key });
    keyInput.value = '';
    showConnected(key);
  } catch (err) {
    console.warn('Could not keep the send key.', err);
    error.textContent = 'Could not keep the send key. Try again.';
  } finally {
    saveButton.disabled = false;
  }
});

removeButton.addEventListener('click', async () => {
  error.textContent = '';
  try {
    await api.storage.local.remove(STORAGE_KEY);
    showConnected(null);
  } catch (err) {
    console.warn('Could not remove the send key.', err);
    error.textContent = 'Could not remove the send key. Try again.';
  }
});

load().catch((err) => {
  console.warn('Could not read the stored send key.', err);
  error.textContent = 'Could not read the stored send key.';
});
