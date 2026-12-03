// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { bootstrapApplication } from '@angular/platform-browser';
import { AppComponent } from './app/app.component';
import { appConfig } from './app/app.config';

const LEGACY_VAULT_DB_NAME = 'yank-web-vault';

function deleteLegacySeedStorage(): void {
  if (typeof indexedDB === 'undefined' || typeof indexedDB.deleteDatabase !== 'function') {
    return;
  }
  try {
    const request = indexedDB.deleteDatabase(LEGACY_VAULT_DB_NAME);
    request.onerror = () => {
      console.warn('Could not delete legacy browser seed storage.');
    };
  } catch (err) {
    console.warn('Could not delete legacy browser seed storage.', err);
  }
}

function normalizeShareEntryUrl(): void {
  const { pathname, hash } = window.location;
  if ((pathname === '/s' || pathname === '/s/') && hash.length > 1 && !hash.startsWith('#/s/')) {
    const body = hash.slice(1).replace(/^\/?s\//, '');
    window.history.replaceState(null, '', `/#/s/${body}`);
    return;
  }
  if (hash.startsWith('#s/')) {
    window.history.replaceState(null, '', `${pathname}${window.location.search}#/${hash.slice(1)}`);
    return;
  }
  const legacyMatch = /^\/s\/([0-9a-fA-F]{32})\/?$/.exec(pathname);
  if (legacyMatch && hash.length > 1 && !hash.includes('/')) {
    window.history.replaceState(null, '', `/#/s-legacy/${legacyMatch[1].toLowerCase()}/${hash.slice(1)}`);
  }
}

deleteLegacySeedStorage();
normalizeShareEntryUrl();

bootstrapApplication(AppComponent, appConfig).catch((err: unknown) => {
  console.error(err);
});
