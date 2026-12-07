// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Injectable, computed, effect, inject, signal, untracked } from '@angular/core';
import { base64UrlDecode, base64UrlEncode, hexDecode, normalizeServerAddress, utf8Decode, utf8Encode } from '../crypto/bytes';
import { loadLibraryCheckpoint, saveLibraryCheckpoint, StoredLibraryCheckpoint } from '../crypto/device-store';
import {
  isLibraryId,
  libraryGenesis,
  libraryHistoryStart,
  LibraryMembership,
  LibraryMembershipRecord,
  parseLibraryMembership,
  sameLibraryCheckpoint,
  ServerLibraryCheckpoint,
  serverLibraryCheckpoint,
  verifyLibraryHistory,
} from '../crypto/library-history';
import { x25519PublicFromPrivate } from '../crypto/primitives';
import {
  AccountKeys,
  LIBRARY_FORMAT,
  openLibraryMeta,
  openLibrarySnippet,
  openRecord,
  sealRecord,
} from '../crypto/protocol';
import {
  LibrarySnippetItem,
  LibrarySummary,
  LoadedLibrary,
} from '../models/sync.models';
import { ActiveSession, AuthService } from './auth.service';
import { AccountAuth, ApiError, SyncApiService } from './sync-api.service';

function fieldValue(field: unknown): unknown {
  return typeof field === 'object' && field !== null && 'value' in field ? field.value : undefined;
}

const localLibraryCollection = 'local-library-checkpoints';

function sessionKey(session: ActiveSession | null): string | null {
  if (!session) {
    return null;
  }
  return `${session.serverOrigin}:${session.keys.accountHeader}`;
}

@Injectable({ providedIn: 'root' })
export class LibraryStoreService {
  private readonly api = inject(SyncApiService);
  private readonly auth = inject(AuthService);

  private readonly librariesState = signal<readonly LoadedLibrary[]>([]);
  private readonly loadingState = signal(false);
  private readonly errorState = signal<string | null>(null);
  private readonly ownerSessionKey = signal<string | null>(null);
  private readonly currentSessionKey = computed(() => sessionKey(this.auth.session()));

  private generation = 0;
  private lastObservedSessionKey: string | null = null;

  readonly libraries = computed<readonly LoadedLibrary[]>(() => {
    const activeKey = this.currentSessionKey();
    if (!activeKey || activeKey !== this.ownerSessionKey()) {
      return [];
    }
    return this.librariesState();
  });

  readonly loading = computed<boolean>(() => {
    const activeKey = this.currentSessionKey();
    if (!activeKey || activeKey !== this.ownerSessionKey()) {
      return false;
    }
    return this.loadingState();
  });

  readonly error = computed<string | null>(() => {
    const activeKey = this.currentSessionKey();
    if (!activeKey || activeKey !== this.ownerSessionKey()) {
      return null;
    }
    return this.errorState();
  });

  constructor() {
    effect(() => {
      const nextKey = this.currentSessionKey();
      if (nextKey !== this.lastObservedSessionKey) {
        this.lastObservedSessionKey = nextKey;
        untracked(() => this.clear());
      }
    });
  }

  clear(): void {
    this.generation += 1;
    this.ownerSessionKey.set(null);
    this.librariesState.set([]);
    this.loadingState.set(false);
    this.errorState.set(null);
  }

  private isCurrent(gen: number, expectedSessionKey: string): boolean {
    return this.generation === gen && sessionKey(this.auth.session()) === expectedSessionKey;
  }

  async refresh(): Promise<void> {
    const active = this.auth.session();
    const headers = this.auth.authHeaders;
    const activeKey = sessionKey(active);
    if (!active || !headers || !activeKey) {
      this.clear();
      return;
    }
    const gen = ++this.generation;
    if (this.ownerSessionKey() !== activeKey) {
      this.librariesState.set([]);
      this.ownerSessionKey.set(activeKey);
    }
    this.loadingState.set(true);
    this.errorState.set(null);
    try {
      const summaries = await this.api.listLibraries(headers);
      if (!this.isCurrent(gen, activeKey)) {
        return;
      }
      const loaded: LoadedLibrary[] = [];
      const previousLibraries = new Map(this.librariesState().map((library) => [library.id, library]));

      for (const summary of summaries) {
        if (!this.isCurrent(gen, activeKey)) {
          return;
        }
        if (summary.format !== LIBRARY_FORMAT || !isLibraryId(summary.id)) {
          continue;
        }
        const library = await this.loadLibrary(headers, active.keys, summary, previousLibraries.get(summary.id));
        if (library) {
          loaded.push(library);
        }
      }

      if (!this.isCurrent(gen, activeKey)) {
        return;
      }
      loaded.sort((a, b) => a.name.localeCompare(b.name));
      this.ownerSessionKey.set(activeKey);
      this.librariesState.set(loaded);
    } catch (err) {
      if (!this.isCurrent(gen, activeKey)) {
        return;
      }
      this.librariesState.set([]);
      this.errorState.set(err instanceof Error ? err.message : 'Could not load libraries.');
    } finally {
      if (this.isCurrent(gen, activeKey)) {
        this.loadingState.set(false);
      }
    }
  }

  private async loadLibrary(
    headers: AccountAuth,
    keys: AccountKeys,
    summary: LibrarySummary,
    previous?: LoadedLibrary
  ): Promise<LoadedLibrary | null> {
    const { id } = summary;
    const server = normalizeServerAddress(headers.serverOrigin);
    const storageKey = JSON.stringify([server, keys.accountHeader, id]);
    const libraryId = hexDecode(id);
    const closed = summary.closed === true || previous?.closed === true;
    const closesAt = summary.closesAt ?? previous?.closesAt ?? null;
    let accepted: LibraryMembership | undefined;
    try {
      let saved = await loadLibraryCheckpoint(storageKey);
      if (saved) {
        accepted = await this.openMembership(saved, keys, localLibraryCollection, libraryId);
      }
      const record = await this.api.getRecord(headers, 'libraries', id);
      const synced = await this.openMembership(record, keys, 'libraries', libraryId);
      // On first use the account record supplies the finalized owner checkpoint or the member's saved membership.
      const pinned = accepted ?? synced;
      const isOwner = pinned.owner === keys.accountHeader;
      const genesis = await libraryGenesis(libraryId, hexDecode(pinned.owner), base64UrlDecode(pinned.o));
      if (pinned.owner !== summary.owner || synced.owner !== pinned.owner || synced.o !== pinned.o
        || (isOwner && pinned.o !== base64UrlEncode(await x25519PublicFromPrivate(keys.inboxKey)))
        || (pinned.epoch === 1 && pinned.r !== genesis)
        || (synced.epoch === 1 && synced.r !== genesis)
        || (synced.join?.epoch === 1 && synced.join.r !== genesis)) {
        throw new Error('Library membership conflicts with the pinned owner or genesis checkpoint');
      }
      const start = accepted && !isOwner ? libraryHistoryStart(accepted, synced) : pinned;
      if (synced.epoch === start.epoch && !sameLibraryCheckpoint(synced, start)) {
        throw new Error('Library membership conflicts with the accepted checkpoint');
      }
      if (!accepted) {
        saved = await this.persistMembership(storageKey, saved, start, keys, libraryId);
        accepted = start;
      }
      const target = serverLibraryCheckpoint(summary.epoch, summary.r, summary.parentR, genesis);
      // A summary only describes the latest commit. History can supply missing rotations and expose older conflicts.
      let history: unknown;
      try {
        history = await this.api.getLibraryHistory(headers, id);
      } catch (err) {
        if (closed && err instanceof ApiError && err.status === 404) {
          return null;
        }
        throw err;
      }
      const verified = await verifyLibraryHistory(start, synced, target, history, {
        server, libraryId, accountId: keys.accountId, inboxKey: keys.inboxKey,
      });
      if (synced.epoch > verified.epoch) {
        throw new Error('Server library checkpoint is older than the synced checkpoint');
      }
      if (synced.epoch === verified.epoch && synced.r !== verified.r) {
        throw new Error('Synced library checkpoint conflicts with authenticated history');
      }
      if (verified.owner === keys.accountHeader && verified.r !== synced.r && verified.r !== synced.pending?.r) {
        throw new Error('The library owner checkpoint does not match authenticated history');
      }
      if (start !== pinned || !sameLibraryCheckpoint(verified, start)) {
        saved = await this.persistMembership(storageKey, saved, verified, keys, libraryId);
        accepted = verified;
      }

      const key = base64UrlDecode(verified.key);
      let name: string;
      let snippets: readonly LibrarySnippetItem[];
      try {
        name = await openLibraryMeta(
          base64UrlDecode(summary.metaSalt), base64UrlDecode(summary.metaCiphertext), libraryId, verified.epoch, key
        );
        snippets = await this.loadLibrarySnippets(headers, id, libraryId, name, target, genesis, key);
      } catch (err) {
        if (closed && err instanceof ApiError && err.status === 404) {
          return null;
        }
        throw err;
      } finally {
        key.fill(0);
      }
      const current = await loadLibraryCheckpoint(storageKey);
      if (current?.ciphertext !== saved?.ciphertext || current?.salt !== saved?.salt) {
        throw new Error('The saved library checkpoint changed during refresh');
      }
      return {
        id, name, owner: verified.owner, epoch: verified.epoch, memberCount: summary.members.length,
        closed, closesAt, updatesUnverified: false, snippets,
      };
    } catch (err) {
      console.warn('Could not verify library updates.', id, err);
      return {
        id,
        name: previous?.name ?? accepted?.name ?? 'Shared library',
        owner: previous?.owner ?? accepted?.owner ?? summary.owner,
        epoch: previous?.epoch ?? accepted?.epoch ?? 0,
        memberCount: previous?.memberCount ?? 0,
        closed: closed || (err instanceof ApiError && err.status === 409 && err.code === 'library-closed'),
        closesAt,
        updatesUnverified: true,
        snippets: previous?.snippets ?? [],
      };
    }
  }

  private async openMembership(
    record: StoredLibraryCheckpoint, keys: AccountKeys, collection: string, id: Uint8Array
  ): Promise<LibraryMembershipRecord> {
    const salt = base64UrlDecode(record.salt);
    if (salt.byteLength !== 32) {
      throw new Error('Invalid library membership salt');
    }
    const plain = await openRecord(
      salt, base64UrlDecode(record.ciphertext), keys.accountId, keys.dataKeys, collection, id
    );
    try {
      return parseLibraryMembership(plain);
    } finally {
      plain.fill(0);
    }
  }

  private async persistMembership(
    storageKey: string,
    saved: StoredLibraryCheckpoint | null,
    membership: LibraryMembership,
    keys: AccountKeys,
    id: Uint8Array
  ): Promise<StoredLibraryCheckpoint> {
    if (this.auth.session()?.keys !== keys) {
      throw new Error('The library session changed during refresh');
    }
    const { v, name, owner, key, epoch, r, o, join } = membership;
    const plain = utf8Encode(JSON.stringify({ v, name, owner, key, epoch, r, o, join }));
    const dataKey = keys.dataKey.slice();
    const sealed = await sealRecord(plain, keys.accountId.slice(), dataKey, localLibraryCollection, id)
      .finally(() => {
        dataKey.fill(0);
        plain.fill(0);
      });
    const checkpoint = { salt: base64UrlEncode(sealed.writeSalt), ciphertext: base64UrlEncode(sealed.ciphertext) };
    await saveLibraryCheckpoint(storageKey, saved, checkpoint);
    return checkpoint;
  }

  private async loadLibrarySnippets(
    headers: AccountAuth,
    libraryIdHex: string,
    libraryIdBytes: Uint8Array,
    libraryName: string,
    checkpoint: ServerLibraryCheckpoint,
    genesis: string,
    key: Uint8Array
  ): Promise<readonly LibrarySnippetItem[]> {
    const byId = new Map<string, LibrarySnippetItem>();
    let after = 0;

    for (;;) {
      const page = await this.api.getLibraryChanges(headers, libraryIdHex, after);
      const pageCheckpoint = serverLibraryCheckpoint(page.epoch, page.r, page.parentR, genesis);
      if (!sameLibraryCheckpoint(pageCheckpoint, checkpoint) || pageCheckpoint.parentR !== checkpoint.parentR) {
        throw new Error('Library changes do not match the accepted checkpoint');
      }
      if (page.more && (!Number.isSafeInteger(page.next) || page.next <= after)) {
        throw new Error('Library changes cursor did not advance');
      }
      for (const rec of page.snippets) {
        if (rec.epoch !== checkpoint.epoch) {
          throw new Error('Library snippet does not match the accepted epoch');
        }
        if (!isLibraryId(rec.id)) {
          throw new Error('Invalid library snippet ID');
        }
        const plain = await openLibrarySnippet(
          base64UrlDecode(rec.salt),
          base64UrlDecode(rec.ciphertext),
          libraryIdBytes,
          rec.epoch,
          hexDecode(rec.id),
          key
        );
        let parsed: unknown;
        try {
          parsed = JSON.parse(utf8Decode(plain));
        } finally {
          plain.fill(0);
        }
        // Snippet payloads either include v: 1 or omit v and use personal snippet fields directly.
        if (typeof parsed !== 'object' || parsed === null || Array.isArray(parsed)
          || ('v' in parsed && parsed.v !== 1)) {
          throw new Error('Invalid library snippet payload');
        }
        if ('deleted' in parsed && fieldValue(parsed.deleted) === true) {
          byId.delete(rec.id);
          continue;
        }
        const name = 'name' in parsed ? fieldValue(parsed.name) : undefined;
        const textField = 'text' in parsed ? fieldValue(parsed.text) : undefined;
        const keyword = 'keyword' in parsed ? fieldValue(parsed.keyword) : undefined;
        if (typeof name !== 'string' || !name) {
          throw new Error('Invalid library snippet name');
        }
        const text = typeof textField === 'string' ? textField : '';
        byId.set(rec.id, {
          id: rec.id,
          libraryId: libraryIdHex,
          libraryName,
          name,
          keyword: typeof keyword === 'string' ? keyword.trim() || null : null,
          text,
          previewLine: compactPreview(text),
        });
      }
      if (!page.more) {
        break;
      }
      after = page.next;
    }

    return [...byId.values()].sort((a, b) => a.name.localeCompare(b.name));
  }
}

function compactPreview(text: string): string {
  const line = text
    .split(/\r?\n/)
    .map((part) => part.trim())
    .find((part) => part.length > 0);
  if (!line) {
    return '';
  }
  return line.length > 100 ? line.slice(0, 99) + '…' : line;
}
