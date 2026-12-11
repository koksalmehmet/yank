// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

const api = globalThis.browser ?? globalThis.chrome;
const STORAGE_KEY = 'sendKey';

const form = document.getElementById('form');
const keyInput = document.getElementById('key');
const saveButton = document.getElementById('save');
const removeButton = document.getElementById('remove');
const statusLine = document.getElementById('status');
const errorLine = document.getElementById('error');

/** The address the extension was allowed to reach for a send key. */
function originPattern(key) {
  return `${key.server}/*`;
}

async function storedKey() {
  const stored = await api.storage.local.get(STORAGE_KEY);
  return stored[STORAGE_KEY] ?? null;
}

function showConnected(key) {
  statusLine.textContent = key === null ? '' : `Saving to ${new URL(key.server).host}.`;
  removeButton.hidden = key === null;
}

async function load() {
  showConnected(await storedKey());
}

form.addEventListener('submit', async (event) => {
  event.preventDefault();
  errorLine.textContent = '';
  let key;
  try {
    key = parseSendKey(keyInput.value);
  } catch (err) {
    errorLine.textContent = err instanceof SendKeyError ? err.message : 'This send key could not be read.';
    return;
  }
  saveButton.disabled = true;
  let previous;
  try {
    const granted = await api.permissions.request({ origins: [originPattern(key)] });
    if (!granted) {
      errorLine.textContent = `Allow the extension to reach ${new URL(key.server).host}, or it cannot save.`;
      return;
    }
    previous = await storedKey();
    await api.storage.local.set({ [STORAGE_KEY]: key });
    keyInput.value = '';
    showConnected(key);
  } catch (err) {
    console.warn('Could not keep the send key.', err);
    errorLine.textContent = 'Could not keep the send key. Try again.';
    return;
  } finally {
    saveButton.disabled = false;
  }
  if (previous === null || previous.server === key.server) {
    return;
  }
  try {
    await api.permissions.remove({ origins: [originPattern(previous)] });
  } catch (err) {
    console.warn('Could not remove the permission for the old server.', err);
    errorLine.textContent = 'The send key was saved, but the permission for the old server could not be removed.';
  }
});

removeButton.addEventListener('click', async () => {
  errorLine.textContent = '';
  let previous;
  try {
    previous = await storedKey();
    await api.storage.local.remove(STORAGE_KEY);
    showConnected(null);
  } catch (err) {
    console.warn('Could not remove the send key.', err);
    errorLine.textContent = 'Could not remove the send key. Try again.';
    return;
  }
  if (previous === null) {
    return;
  }
  try {
    await api.permissions.remove({ origins: [originPattern(previous)] });
  } catch (err) {
    console.warn('Could not remove the permission for the server.', err);
    errorLine.textContent = 'The send key was removed, but the permission for the server could not be.';
  }
});

load().catch((err) => {
  console.warn('Could not read the stored send key.', err);
  errorLine.textContent = 'Could not read the stored send key.';
});
