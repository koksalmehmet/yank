// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Injectable, computed, inject, signal } from '@angular/core';
import {
  base64UrlDecode,
  base64UrlEncode,
  frame,
  hexDecode,
  hexEncode,
  normalizeServerAddress,
  randomBytes,
  u64be,
  utf8Decode,
  utf8Encode,
} from '../crypto/bytes';
import { InboxNeedsAnotherDeviceError } from '../crypto/post-quantum';
import {
  FileDescriptor,
  OpenedInboxItem,
  SharePayload,
  openFile,
  openInboxItem,
  openRecord,
  sealFile,
  sealRecord,
  sealShare,
} from '../crypto/protocol';
import { sha256 } from '../crypto/primitives';
import {
  ClipEntry,
  ClipWire,
  InboxListItem,
  LiveClipWire,
  RecordEnvelope,
  RemoteRecord,
  ShareExpiryChoice,
  canonicalJsonString,
  classifyClip,
  clipTitle,
  detectImageMime,
} from '../models/sync.models';
import { ActiveSession, AuthService } from './auth.service';
import { ServerConfigService } from './server-config.service';
import { AccountAuth, ApiError, DetachedAccountAuth, SyncApiService } from './sync-api.service';

export interface LoadedImageFile {
  readonly blobUrl: string;
  readonly bytes: Uint8Array<ArrayBuffer>;
  readonly mime: string;
  readonly ext: string;
  readonly label: string;
  readonly sizeBytes: number;
  readonly width: number | null;
  readonly height: number | null;
}

const inlineTextBytes = 50_000;
const textPreviewChars = 500;
const millisPerSecond = 1000;
const deleteUndoWindowMs = 10_000;
const closeDeleteCollection = 'local-close-deletes';
const closeDeleteStoragePrefix = 'yank.pendingCloseDeletes:';
const inboxTokenNameMaxBytes = 64;
const inboxCommitAttempts = 3;
const inboxCommitRetryMs = 250;
const recordWriteRefusedStatuses: ReadonlySet<number> = new Set([400, 401, 403, 404, 410, 413, 423, 429]);

export interface UnreadableInboxItem {
  readonly id: string;
}

interface StoredCloseDeleteEntry {
  readonly clipId: string;
  readonly salt: string;
  readonly ciphertext: string;
}

interface CloseDeletePayload {
  readonly v: 1;
  readonly clipId: string;
  readonly clipTitle: string;
  readonly basedOnPosition: number;
  readonly deletedAt: number;
  readonly files: Record<string, FileDescriptor>;
}

export interface PendingDeleteEntry {
  readonly clip: ClipEntry;
  readonly deletedAt: number;
  sealedJournal: StoredCloseDeleteEntry | null;
  fireKeepalive: (() => Promise<Response>) | null;
  keepaliveFileDeletes: readonly (() => Promise<Response>)[];
}

export interface DeleteErrorNotice {
  readonly clipId: string;
  readonly clipTitle: string;
  readonly message: string;
}

type InboxImportOutcome = 'imported' | 'retry' | 'unreadable' | 'waiting';

interface PendingInboxCommit {
  readonly idHex: string;
  readonly envelope: RecordEnvelope;
  readonly live: LiveClipWire;
  readonly writeSalt: Uint8Array;
  readonly ciphertext: Uint8Array;
  readonly uploaded: readonly string[];
}

function isPlainRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

function parseStoredCloseDeleteEntry(value: unknown): StoredCloseDeleteEntry | null {
  if (!isPlainRecord(value)) {
    return null;
  }
  const clipId = value['clipId'];
  const salt = value['salt'];
  const ciphertext = value['ciphertext'];
  if (typeof clipId !== 'string' || typeof salt !== 'string' || typeof ciphertext !== 'string') {
    return null;
  }
  return { clipId, salt, ciphertext };
}

function parseFileDescriptorRecord(value: unknown): Record<string, FileDescriptor> | null {
  if (!isPlainRecord(value)) {
    return null;
  }
  const out: Record<string, FileDescriptor> = {};
  for (const [key, entry] of Object.entries(value)) {
    if (!isPlainRecord(entry)) {
      return null;
    }
    const id = entry['id'];
    const k = entry['key'];
    const length = entry['length'];
    const chunks = entry['chunks'];
    const sha256Hex = entry['sha256'];
    if (
      typeof id !== 'string' ||
      typeof k !== 'string' ||
      typeof length !== 'number' ||
      !Number.isFinite(length) ||
      typeof chunks !== 'number' ||
      !Number.isFinite(chunks) ||
      typeof sha256Hex !== 'string'
    ) {
      return null;
    }
    out[key] = { id, key: k, length, chunks, sha256: sha256Hex };
  }
  return out;
}

function parseCloseDeletePayload(value: unknown, expectedClipId: string): CloseDeletePayload | null {
  if (!isPlainRecord(value) || value['v'] !== 1 || value['clipId'] !== expectedClipId) {
    return null;
  }
  const clipTitle = value['clipTitle'];
  const basedOnPosition = value['basedOnPosition'];
  const deletedAt = value['deletedAt'];
  const files = parseFileDescriptorRecord(value['files']);
  if (
    typeof clipTitle !== 'string' ||
    typeof basedOnPosition !== 'number' ||
    !Number.isFinite(basedOnPosition) ||
    typeof deletedAt !== 'number' ||
    !Number.isFinite(deletedAt) ||
    files === null
  ) {
    return null;
  }
  return { v: 1, clipId: expectedClipId, clipTitle, basedOnPosition, deletedAt, files };
}

function isInboxTokenKind(kind: string): kind is 'webhook' | 'agent' | 'email' {
  return kind === 'webhook' || kind === 'agent' || kind === 'email';
}

function isInboxTokenName(name: string): boolean {
  const bytes = utf8Encode(name);
  if (bytes.byteLength < 1 || bytes.byteLength > inboxTokenNameMaxBytes) {
    return false;
  }
  for (const char of name) {
    const code = char.codePointAt(0) ?? 0;
    if (code < 0x20 || code === 0x7f) {
      return false;
    }
  }
  return true;
}

interface PlannedInboxClip {
  readonly idHex: string;
  readonly live: LiveClipWire;
  readonly files: Record<string, FileDescriptor>;
  readonly uploads: readonly { readonly idHex: string; readonly stored: Uint8Array }[];
}

@Injectable({ providedIn: 'root' })
export class ClipStoreService {
  private readonly api = inject(SyncApiService);
  private readonly auth = inject(AuthService);
  private readonly serverConfig = inject(ServerConfigService);

  private readonly clipsMap = signal<Map<string, ClipEntry>>(new Map());
  private readonly imageCache = signal<Map<string, LoadedImageFile>>(new Map());
  private readonly fullTextCache = signal<Map<string, string>>(new Map());
  private readonly loadingFiles = signal<Set<string>>(new Set());
  private readonly syncStatusState = signal<'idle' | 'syncing' | 'live' | 'error'>('idle');
  private readonly syncErrorState = signal<string | null>(null);
  private readonly initialSyncDoneState = signal(false);
  private readonly lastSyncedAtState = signal<number | null>(null);
  private readonly pendingDeletesState = signal<ReadonlyMap<string, PendingDeleteEntry>>(new Map());
  private readonly committingDeleteIdsState = signal<ReadonlySet<string>>(new Set());
  private readonly lastRestoredClipIdState = signal<string | null>(null);
  private readonly deleteErrorState = signal<DeleteErrorNotice | null>(null);
  private readonly unreadableInboxState = signal<readonly UnreadableInboxItem[]>([]);
  private readonly inboxWaitingOnAnotherDeviceState = signal(false);

  private bookmark = 0;
  private maxWaitSeconds = 25;
  private loopAbort: AbortController | null = null;
  private retrySleepAbort: AbortController | null = null;
  private pendingBatchTimer: ReturnType<typeof setTimeout> | null = null;
  private loopRunning = false;
  private pageUnloading = false;
  private generation = 0;
  private loopOwner: string | null = null;
  private inboxCount: number | null = null;
  private readonly inFlightFiles = new Map<string, Promise<Uint8Array<ArrayBuffer>>>();
  private readonly inFlightDeletes = new Set<Promise<void>>();
  private readonly pendingInboxCommits = new Map<string, PendingInboxCommit>();

  constructor() {
    if (typeof window !== 'undefined') {
      window.addEventListener('pagehide', () => {
        this.pageUnloading = true;
        this.flushPendingDeletesSync();
      });
      window.addEventListener('pageshow', () => {
        this.pageUnloading = false;
        this.retrySync();
      });
      window.addEventListener('online', () => {
        this.retrySync();
      });
    }
  }

  private sessionKey(): string | null {
    const session = this.auth.session();
    if (!session) {
      return null;
    }
    return `${session.serverOrigin}:${session.keys.accountHeader}`;
  }

  private isCurrent(gen: number, expected: string): boolean {
    return this.generation === gen && this.sessionKey() === expected;
  }

  readonly syncStatus = this.syncStatusState.asReadonly();
  readonly syncError = this.syncErrorState.asReadonly();
  readonly initialSyncDone = this.initialSyncDoneState.asReadonly();
  readonly lastSyncedAt = this.lastSyncedAtState.asReadonly();
  readonly pendingDeletes = computed<readonly PendingDeleteEntry[]>(() => [...this.pendingDeletesState().values()]);
  readonly lastRestoredClipId = this.lastRestoredClipIdState.asReadonly();
  readonly deleteError = this.deleteErrorState.asReadonly();
  readonly unreadableInbox = this.unreadableInboxState.asReadonly();
  readonly inboxWaitingOnAnotherDevice = this.inboxWaitingOnAnotherDeviceState.asReadonly();

  readonly liveClips = computed<readonly ClipEntry[]>(() => {
    const pending = this.pendingDeletesState();
    const committing = this.committingDeleteIdsState();
    const entries: ClipEntry[] = [];
    for (const clip of this.clipsMap().values()) {
      if (clip.deletedAt === null && !pending.has(clip.id) && !committing.has(clip.id)) {
        entries.push(clip);
      }
    }
    entries.sort((a, b) => {
      if (a.isPinned !== b.isPinned) {
        return a.isPinned ? -1 : 1;
      }
      if (b.timestamp !== a.timestamp) {
        return b.timestamp - a.timestamp;
      }
      return b.position - a.position;
    });
    return entries;
  });

  readonly images = this.imageCache.asReadonly();
  readonly fullTexts = this.fullTextCache.asReadonly();
  readonly fileLoading = this.loadingFiles.asReadonly();

  startSync(): void {
    const owner = this.sessionKey();
    if (!owner) {
      return;
    }
    if (this.loopRunning && this.loopOwner === owner) {
      return;
    }
    if (this.loopRunning) {
      this.stopSync();
    }
    this.loopOwner = owner;
    this.loopRunning = true;
    this.loopAbort = new AbortController();
    void this.runLoop(this.loopAbort.signal, this.generation, owner);
  }

  stopSync(): void {
    this.generation += 1;
    this.loopOwner = null;
    this.loopRunning = false;
    if (this.retrySleepAbort) {
      this.retrySleepAbort.abort();
      this.retrySleepAbort = null;
    }
    if (this.loopAbort) {
      this.loopAbort.abort();
      this.loopAbort = null;
    }
    if (this.pendingBatchTimer !== null) {
      clearTimeout(this.pendingBatchTimer);
      this.pendingBatchTimer = null;
    }
    for (const item of this.pendingDeletesState().values()) {
      item.fireKeepalive = null;
      item.keepaliveFileDeletes = [];
    }
    this.pendingDeletesState.set(new Map());
    this.committingDeleteIdsState.set(new Set());
    this.lastRestoredClipIdState.set(null);
    this.deleteErrorState.set(null);
    this.bookmark = 0;
    this.inboxCount = null;
    this.pendingInboxCommits.clear();
    this.unreadableInboxState.set([]);
    this.inboxWaitingOnAnotherDeviceState.set(false);
    for (const img of this.imageCache().values()) {
      URL.revokeObjectURL(img.blobUrl);
    }
    this.clipsMap.set(new Map());
    this.imageCache.set(new Map());
    this.fullTextCache.set(new Map());
    this.loadingFiles.set(new Set());
    this.inFlightFiles.clear();
    this.syncStatusState.set('idle');
    this.syncErrorState.set(null);
    this.initialSyncDoneState.set(false);
    this.lastSyncedAtState.set(null);
  }

  retrySync(): void {
    if (this.retrySleepAbort) {
      this.retrySleepAbort.abort();
      this.retrySleepAbort = null;
      return;
    }
    if (!this.loopRunning && this.sessionKey()) {
      this.startSync();
    }
  }

  dismissDeleteError(): void {
    this.deleteErrorState.set(null);
  }

  clearLastRestoredClipId(): void {
    this.lastRestoredClipIdState.set(null);
  }

  scheduleDelete(clip: ClipEntry): void {
    const gen = this.generation;
    const owner = this.sessionKey();
    if (!owner || this.pendingDeletesState().has(clip.id) || this.committingDeleteIdsState().has(clip.id)) {
      return;
    }
    this.deleteErrorState.set(null);
    const deletedAt = Date.now();
    const entry: PendingDeleteEntry = {
      clip,
      deletedAt,
      sealedJournal: null,
      fireKeepalive: null,
      keepaliveFileDeletes: [],
    };
    const next = new Map(this.pendingDeletesState());
    next.set(clip.id, entry);
    this.pendingDeletesState.set(next);
    this.restartBatchDeleteTimer();
    void this.prepareKeepaliveDelete(entry, gen, owner);
  }

  undoPendingDeletes(): readonly ClipEntry[] {
    const current = this.pendingDeletesState();
    if (current.size === 0) {
      return [];
    }
    if (this.pendingBatchTimer !== null) {
      clearTimeout(this.pendingBatchTimer);
      this.pendingBatchTimer = null;
    }
    const restored: ClipEntry[] = [];
    for (const entry of current.values()) {
      entry.fireKeepalive = null;
      entry.keepaliveFileDeletes = [];
      restored.push(entry.clip);
    }
    this.pendingDeletesState.set(new Map());
    this.lastRestoredClipIdState.set(restored[restored.length - 1].id);
    return restored;
  }

  detachDeletesForSignOut(): Promise<void> {
    const pendingItems = [...this.pendingDeletesState().values()];
    if (this.pendingBatchTimer !== null) {
      clearTimeout(this.pendingBatchTimer);
      this.pendingBatchTimer = null;
    }
    for (const entry of pendingItems) {
      entry.fireKeepalive = null;
      entry.keepaliveFileDeletes = [];
    }
    this.pendingDeletesState.set(new Map());

    const active = this.auth.session();
    if (active) {
      this.clearCloseDeleteJournal(active.serverOrigin, active.keys.accountHeader);
    }
    const existingTasks = [...this.inFlightDeletes];
    const detached =
      active && pendingItems.length > 0
        ? this.api.snapshotDetachedAuth(active.serverOrigin, active.grantId)
        : null;
    if (!active || !detached || pendingItems.length === 0) {
      return Promise.allSettled(existingTasks).then(() => undefined);
    }

    const accountId = new Uint8Array(active.keys.accountId);
    const dataKey = new Uint8Array(active.keys.dataKey);
    const detachedBatch = Promise.allSettled(
      pendingItems.map((item) =>
        this.deleteClipWithCredentials(item.clip, item.deletedAt, accountId, dataKey, null, detached, null)
      )
    ).finally(() => {
      accountId.fill(0);
      dataKey.fill(0);
    });
    return Promise.allSettled([...existingTasks, detachedBatch]).then(() => undefined);
  }

  private restartBatchDeleteTimer(): void {
    if (this.pendingBatchTimer !== null) {
      clearTimeout(this.pendingBatchTimer);
    }
    this.pendingBatchTimer = setTimeout(() => {
      this.pendingBatchTimer = null;
      void this.commitPendingBatch();
    }, deleteUndoWindowMs);
  }

  private flushPendingDeletesSync(): void {
    const current = this.pendingDeletesState();
    if (current.size === 0) {
      return;
    }
    if (this.pendingBatchTimer !== null) {
      clearTimeout(this.pendingBatchTimer);
      this.pendingBatchTimer = null;
    }
    const active = this.auth.session();
    const gen = this.generation;
    const owner = this.sessionKey();
    const items = [...current.values()];
    this.pendingDeletesState.set(new Map());

    if (active) {
      const journalEntries = items
        .map((item) => item.sealedJournal)
        .filter((entry): entry is StoredCloseDeleteEntry => entry !== null);
      if (journalEntries.length > 0) {
        this.appendCloseDeleteJournal(active.serverOrigin, active.keys.accountHeader, journalEntries);
      }
    }

    for (const item of items) {
      const firePut = item.fireKeepalive;
      const fireFiles = item.keepaliveFileDeletes;
      item.fireKeepalive = null;
      item.keepaliveFileDeletes = [];
      if (firePut) {
        void this.runKeepaliveCloseDelete(item, firePut, fireFiles, active, gen, owner);
      } else {
        void this.runFallbackCloseDelete(item, active, gen, owner);
      }
    }
  }

  private async runKeepaliveCloseDelete(
    item: PendingDeleteEntry,
    firePut: () => Promise<Response>,
    fireFiles: readonly (() => Promise<Response>)[],
    active: ActiveSession | null,
    gen: number,
    owner: string | null
  ): Promise<void> {
    try {
      const response = await firePut();
      if (response.ok) {
        let parsedPosition = item.clip.position + 1;
        try {
          const body: unknown = await response.json();
          if (isPlainRecord(body) && typeof body['position'] === 'number' && Number.isFinite(body['position'])) {
            parsedPosition = body['position'];
          }
        } catch (err) {
          console.warn('Could not read deletion position response on tab close.', err);
        }
        if (owner && this.isCurrent(gen, owner)) {
          this.installDeletedTombstone(item.clip.id, parsedPosition, item.deletedAt);
        }
        const headers = this.auth.authHeaders;
        let allFilesCleaned = true;
        if (fireFiles.length > 0) {
          for (const deleteFile of fireFiles) {
            try {
              const fileRes = await deleteFile();
              if (!fileRes.ok && fileRes.status !== 404) {
                allFilesCleaned = false;
              }
            } catch (err) {
              allFilesCleaned = false;
              console.warn('Could not delete a file of the removed clip on tab close.', err);
            }
          }
        } else if (headers) {
          allFilesCleaned = await this.deleteClipFiles(headers, null, item.clip.files);
        } else if (Object.keys(item.clip.files).length > 0) {
          allFilesCleaned = false;
        }
        if (allFilesCleaned && active) {
          this.removeCloseDeleteJournalEntry(active.serverOrigin, active.keys.accountHeader, item.clip.id);
        }
        return;
      }
      if (owner && this.isCurrent(gen, owner)) {
        await this.reconcileLiveCloseDeleteFailure(item, active, gen, owner);
      }
    } catch (err) {
      console.warn('Could not flush pending clip deletion on tab close.', err);
      if (owner && this.isCurrent(gen, owner)) {
        await this.reconcileLiveCloseDeleteFailure(item, active, gen, owner);
      }
    }
  }

  private async runFallbackCloseDelete(
    item: PendingDeleteEntry,
    active: ActiveSession | null,
    gen: number,
    owner: string | null
  ): Promise<void> {
    try {
      await this.deleteClip(item.clip, item.deletedAt);
      if (active) {
        this.removeCloseDeleteJournalEntry(active.serverOrigin, active.keys.accountHeader, item.clip.id);
      }
    } catch (err) {
      console.warn('Could not flush clip deletion on tab close.', err);
      if (!this.pageUnloading && active && owner && this.isCurrent(gen, owner)) {
        this.removeCloseDeleteJournalEntry(active.serverOrigin, active.keys.accountHeader, item.clip.id);
        this.deleteErrorState.set({
          clipId: item.clip.id,
          clipTitle: item.clip.title,
          message: 'Could not delete clip. It was restored.',
        });
      }
    }
  }

  private async reconcileLiveCloseDeleteFailure(
    item: PendingDeleteEntry,
    active: ActiveSession | null,
    gen: number,
    owner: string
  ): Promise<void> {
    try {
      await this.deleteClip(item.clip, item.deletedAt);
      if (active) {
        this.removeCloseDeleteJournalEntry(active.serverOrigin, active.keys.accountHeader, item.clip.id);
      }
    } catch (err) {
      console.warn('Could not reconcile clip deletion after close conflict.', err);
      if (!this.pageUnloading && this.isCurrent(gen, owner)) {
        if (active) {
          this.removeCloseDeleteJournalEntry(active.serverOrigin, active.keys.accountHeader, item.clip.id);
        }
        this.deleteErrorState.set({
          clipId: item.clip.id,
          clipTitle: item.clip.title,
          message: 'Could not delete clip. It was restored.',
        });
      }
    }
  }

  private async prepareKeepaliveDelete(entry: PendingDeleteEntry, gen: number, owner: string): Promise<void> {
    const active = this.auth.session();
    const headers = this.auth.authHeaders;
    if (!active || !headers || !this.isCurrent(gen, owner)) {
      return;
    }
    try {
      const clipIdBytes = hexDecode(entry.clip.id);
      const journalPayload: CloseDeletePayload = {
        v: 1,
        clipId: entry.clip.id,
        clipTitle: entry.clip.title,
        basedOnPosition: entry.clip.position,
        deletedAt: entry.deletedAt,
        files: entry.clip.files,
      };
      const sealedJournal = await sealRecord(
        utf8Encode(JSON.stringify(journalPayload)),
        active.keys.accountId,
        active.keys.dataKey,
        closeDeleteCollection,
        clipIdBytes
      );
      if (!this.isCurrent(gen, owner) || !this.pendingDeletesState().has(entry.clip.id)) {
        return;
      }
      entry.sealedJournal = {
        clipId: entry.clip.id,
        salt: base64UrlEncode(sealedJournal.writeSalt),
        ciphertext: base64UrlEncode(sealedJournal.ciphertext),
      };

      const envelope: RecordEnvelope = {
        v: 1,
        files: {},
        item: { deletedAt: entry.deletedAt },
      };
      const sealed = await sealRecord(
        utf8Encode(canonicalJsonString(envelope)),
        active.keys.accountId,
        active.keys.dataKey,
        'clips',
        clipIdBytes
      );
      if (!this.isCurrent(gen, owner) || !this.pendingDeletesState().has(entry.clip.id)) {
        return;
      }
      const fire = await this.api.prepareKeepalivePutRecord(
        headers,
        'clips',
        entry.clip.id,
        sealed.writeSalt,
        sealed.ciphertext,
        entry.clip.position
      );
      const fileDeletes: (() => Promise<Response>)[] = [];
      for (const descriptor of Object.values(entry.clip.files)) {
        const fileIdHex = hexEncode(base64UrlDecode(descriptor.id));
        fileDeletes.push(await this.api.prepareKeepaliveDeleteFile(headers, fileIdHex));
      }
      if (this.isCurrent(gen, owner) && this.pendingDeletesState().has(entry.clip.id)) {
        entry.fireKeepalive = fire;
        entry.keepaliveFileDeletes = fileDeletes;
      }
    } catch (err) {
      console.warn('Could not prepare keepalive deletion.', err);
    }
  }

  private async commitPendingBatch(): Promise<void> {
    const current = this.pendingDeletesState();
    if (current.size === 0) {
      return;
    }
    const entries = [...current.values()];
    for (const entry of entries) {
      entry.fireKeepalive = null;
      entry.keepaliveFileDeletes = [];
    }
    this.pendingDeletesState.set(new Map());

    const gen = this.generation;
    const owner = this.sessionKey();
    if (!owner) {
      return;
    }
    const ids = entries.map((entry) => entry.clip.id);
    const nextCommitting = new Set(this.committingDeleteIdsState());
    for (const id of ids) {
      nextCommitting.add(id);
    }
    this.committingDeleteIdsState.set(nextCommitting);

    const failed: ClipEntry[] = [];
    try {
      await Promise.all(
        entries.map(async (entry) => {
          try {
            await this.deleteClip(entry.clip, entry.deletedAt);
          } catch (err) {
            console.warn('Could not delete the clip.', err);
            failed.push(entry.clip);
          }
        })
      );
      if (failed.length > 0 && this.isCurrent(gen, owner)) {
        const first = failed[0];
        this.deleteErrorState.set({
          clipId: first.id,
          clipTitle: first.title,
          message:
            failed.length > 1
              ? `Could not delete ${failed.length} clips. They were restored.`
              : 'Could not delete clip. It was restored.',
        });
      }
    } finally {
      if (this.isCurrent(gen, owner)) {
        const doneCommitting = new Set(this.committingDeleteIdsState());
        for (const id of ids) {
          doneCommitting.delete(id);
        }
        this.committingDeleteIdsState.set(doneCommitting);
      }
    }
  }

  async ensureTextLoaded(clip: ClipEntry): Promise<string> {
    const gen = this.generation;
    const owner = this.sessionKey();
    if (!owner) {
      throw new Error('Not signed in');
    }
    const existing = this.fullTextCache().get(clip.id);
    if (existing !== undefined) {
      return existing;
    }
    const descriptor = clip.files['text'];
    if (!descriptor) {
      return clip.textContent ?? '';
    }
    const bytes = await this.downloadAndOpenFile(clip.id, 'text', descriptor);
    if (!this.isCurrent(gen, owner)) {
      throw new Error('Not signed in');
    }
    const text = utf8Decode(bytes);
    if (!this.isCurrent(gen, owner)) {
      throw new Error('Not signed in');
    }
    const next = new Map(this.fullTextCache());
    next.set(clip.id, text);
    this.fullTextCache.set(next);
    return text;
  }

  async ensureImageLoaded(clip: ClipEntry): Promise<LoadedImageFile | null> {
    const gen = this.generation;
    const owner = this.sessionKey();
    if (!owner) {
      throw new Error('Not signed in');
    }
    const existing = this.imageCache().get(clip.id);
    if (existing) {
      return existing;
    }
    const descriptor = clip.files['image'];
    if (!descriptor) {
      return null;
    }
    const bytes = await this.downloadAndOpenFile(clip.id, 'image', descriptor);
    if (!this.isCurrent(gen, owner)) {
      return null;
    }
    const info = detectImageMime(bytes);
    const blob = new Blob([bytes], { type: info.mime });
    const blobUrl = URL.createObjectURL(blob);
    const dimensions = await this.readImageDimensions(blobUrl);
    if (!this.isCurrent(gen, owner)) {
      URL.revokeObjectURL(blobUrl);
      return null;
    }
    const loaded: LoadedImageFile = {
      blobUrl,
      bytes,
      mime: info.mime,
      ext: info.ext,
      label: info.label,
      sizeBytes: bytes.byteLength,
      width: dimensions.width,
      height: dimensions.height,
    };
    const next = new Map(this.imageCache());
    next.set(clip.id, loaded);
    this.imageCache.set(next);
    return loaded;
  }

  async createTextClip(text: string): Promise<ClipEntry> {
    const active = this.auth.session();
    const headers = this.auth.authHeaders;
    if (!active || !headers) {
      throw new Error('Not signed in');
    }
    const trimmed = text;
    if (!trimmed.trim()) {
      throw new Error('Clip text cannot be empty');
    }
    const idBytes = randomBytes(16);
    const idHex = hexEncode(idBytes);
    const nowMs = Date.now();
    const liveClip: LiveClipWire = {
      type: 'text',
      timestamp: nowMs,
      sourceApp: 'Yank Web',
      textContent: trimmed,
      hasTextFile: false,
      hasImageFile: false,
      hasRichFile: false,
      hasRichContent: false,
      isPinned: false,
      isBookmarked: false,
      tags: [],
      isTruncated: false,
      aiTags: [],
      modifiedAt: nowMs,
      deviceOrigin: active.sessionName,
    };
    const envelope: RecordEnvelope = {
      v: 1,
      files: {},
      item: { clip: liveClip },
    };
    const sealed = await sealRecord(
      utf8Encode(canonicalJsonString(envelope)),
      active.keys.accountId,
      active.keys.dataKey,
      'clips',
      idBytes
    );
    const position = await this.api.putRecord(
      headers,
      'clips',
      idHex,
      sealed.writeSalt,
      sealed.ciphertext,
      null
    );
    const entry = this.buildClipEntry(idHex, position, envelope, { clip: liveClip });
    if (this.sessionKey() === `${active.serverOrigin}:${active.keys.accountHeader}`) {
      const next = new Map(this.clipsMap());
      next.set(entry.id, entry);
      this.clipsMap.set(next);
    }
    return entry;
  }

  async deleteClip(clip: ClipEntry, initialDeletedAt = Date.now()): Promise<void> {
    const active = this.auth.session();
    const headers = this.auth.authHeaders;
    const owner = this.sessionKey();
    if (!active || !headers || !owner) {
      throw new Error('Not signed in');
    }
    const gen = this.generation;
    const detached = this.api.snapshotDetachedAuth(active.serverOrigin, active.grantId);
    const accountId = new Uint8Array(active.keys.accountId);
    const dataKey = new Uint8Array(active.keys.dataKey);
    const task = this.deleteClipWithCredentials(
      clip,
      initialDeletedAt,
      accountId,
      dataKey,
      headers,
      detached,
      { gen, owner }
    ).finally(() => {
      accountId.fill(0);
      dataKey.fill(0);
    });
    const tracked = task.then(
      () => undefined,
      () => undefined
    );
    this.inFlightDeletes.add(tracked);
    try {
      await task;
    } finally {
      this.inFlightDeletes.delete(tracked);
    }
  }

  private async deleteClipWithCredentials(
    clip: ClipEntry,
    initialDeletedAt: number,
    accountId: Uint8Array,
    dataKey: Uint8Array,
    headers: AccountAuth | null,
    detached: DetachedAccountAuth | null,
    liveOwner: { readonly gen: number; readonly owner: string } | null
  ): Promise<void> {
    const idBytes = hexDecode(clip.id);
    let basePosition = clip.position;
    let replacedFiles: Record<string, FileDescriptor> = clip.files;
    let deletedAt = initialDeletedAt;

    for (let attempt = 0; attempt < 3; attempt++) {
      const stillCurrent = liveOwner !== null && this.isCurrent(liveOwner.gen, liveOwner.owner);
      const useHeaders = stillCurrent ? headers : null;
      if (!useHeaders && !detached) {
        return;
      }
      const envelope: RecordEnvelope = {
        v: 1,
        files: {},
        item: { deletedAt },
      };
      const sealed = await sealRecord(
        utf8Encode(canonicalJsonString(envelope)),
        accountId,
        dataKey,
        'clips',
        idBytes
      );
      try {
        const position = useHeaders
          ? await this.api.putRecord(useHeaders, 'clips', clip.id, sealed.writeSalt, sealed.ciphertext, basePosition)
          : await this.api.putRecordDetached(
              detached!,
              'clips',
              clip.id,
              sealed.writeSalt,
              sealed.ciphertext,
              basePosition
            );
        if (liveOwner && this.isCurrent(liveOwner.gen, liveOwner.owner)) {
          this.installDeletedTombstone(clip.id, position, deletedAt);
        }
        const cleanupHeaders =
          liveOwner && this.isCurrent(liveOwner.gen, liveOwner.owner) ? headers : null;
        await this.deleteClipFiles(cleanupHeaders, detached, replacedFiles);
        return;
      } catch (err) {
        if (!(err instanceof ApiError) || err.status !== 412 || !err.conflictRecord) {
          throw err;
        }
        const decoded = await this.decodeRemoteRecord(err.conflictRecord, accountId, dataKey);
        if (!decoded) {
          throw new Error('Could not open the current copy of this clip.');
        }
        if (decoded.deletedAt !== null) {
          deletedAt = Math.max(deletedAt, decoded.deletedAt);
        } else if (this.liveCopyWins(decoded, deletedAt)) {
          if (liveOwner && this.isCurrent(liveOwner.gen, liveOwner.owner)) {
            const next = new Map(this.clipsMap());
            next.set(decoded.id, decoded);
            this.clipsMap.set(next);
          }
          return;
        }
        basePosition = err.conflictRecord.position;
        replacedFiles = { ...replacedFiles, ...decoded.files };
      }
    }
    throw new Error('Could not delete clip after conflict retries.');
  }

  private installDeletedTombstone(clipId: string, position: number, deletedAt: number): void {
    const envelope: RecordEnvelope = {
      v: 1,
      files: {},
      item: { deletedAt },
    };
    const tombstone = this.buildClipEntry(clipId, position, envelope, { deletedAt });
    const next = new Map(this.clipsMap());
    next.set(clipId, tombstone);
    this.clipsMap.set(next);
    const cachedImage = this.imageCache().get(clipId);
    if (cachedImage) {
      URL.revokeObjectURL(cachedImage.blobUrl);
      const nextImages = new Map(this.imageCache());
      nextImages.delete(clipId);
      this.imageCache.set(nextImages);
    }
    const nextTexts = new Map(this.fullTextCache());
    nextTexts.delete(clipId);
    this.fullTextCache.set(nextTexts);
  }

  private async deleteClipFiles(
    headers: AccountAuth | null,
    detached: DetachedAccountAuth | null,
    files: Record<string, FileDescriptor>
  ): Promise<boolean> {
    let allCleaned = true;
    for (const descriptor of Object.values(files)) {
      try {
        const fileIdHex = hexEncode(base64UrlDecode(descriptor.id));
        if (headers) {
          await this.api.deleteFile(headers, fileIdHex);
        } else if (detached) {
          await this.api.deleteFileDetached(detached, fileIdHex);
        } else {
          allCleaned = false;
        }
      } catch (err) {
        allCleaned = false;
        console.warn('Could not delete a file of the removed clip.', err);
      }
    }
    return allCleaned;
  }

  private closeDeleteStorageKey(serverOrigin: string, accountHeader: string): string {
    return `${closeDeleteStoragePrefix}${normalizeServerAddress(serverOrigin)}:${accountHeader}`;
  }

  private loadCloseDeleteJournal(serverOrigin: string, accountHeader: string): StoredCloseDeleteEntry[] {
    try {
      const raw = window.localStorage.getItem(this.closeDeleteStorageKey(serverOrigin, accountHeader));
      if (!raw) {
        return [];
      }
      const parsed: unknown = JSON.parse(raw);
      if (!Array.isArray(parsed)) {
        return [];
      }
      const entries: StoredCloseDeleteEntry[] = [];
      for (const item of parsed) {
        const entry = parseStoredCloseDeleteEntry(item);
        if (entry) {
          entries.push(entry);
        }
      }
      return entries;
    } catch (err) {
      console.warn('Could not read pending close-delete state.', err);
      return [];
    }
  }

  private saveCloseDeleteJournal(
    serverOrigin: string,
    accountHeader: string,
    entries: readonly StoredCloseDeleteEntry[]
  ): void {
    const key = this.closeDeleteStorageKey(serverOrigin, accountHeader);
    try {
      if (entries.length === 0) {
        window.localStorage.removeItem(key);
      } else {
        window.localStorage.setItem(key, JSON.stringify(entries));
      }
    } catch (err) {
      console.warn('Could not update pending close-delete state.', err);
    }
  }

  private appendCloseDeleteJournal(
    serverOrigin: string,
    accountHeader: string,
    added: readonly StoredCloseDeleteEntry[]
  ): void {
    const byId = new Map<string, StoredCloseDeleteEntry>();
    for (const existing of this.loadCloseDeleteJournal(serverOrigin, accountHeader)) {
      byId.set(existing.clipId, existing);
    }
    for (const entry of added) {
      byId.set(entry.clipId, entry);
    }
    this.saveCloseDeleteJournal(serverOrigin, accountHeader, [...byId.values()]);
  }

  private removeCloseDeleteJournalEntry(serverOrigin: string, accountHeader: string, clipId: string): void {
    const current = this.loadCloseDeleteJournal(serverOrigin, accountHeader);
    const filtered = current.filter((entry) => entry.clipId !== clipId);
    if (filtered.length !== current.length) {
      this.saveCloseDeleteJournal(serverOrigin, accountHeader, filtered);
    }
  }

  private clearCloseDeleteJournal(serverOrigin: string, accountHeader: string): void {
    this.saveCloseDeleteJournal(serverOrigin, accountHeader, []);
  }

  private async reconcilePendingCloseDeletes(
    headers: AccountAuth,
    active: ActiveSession,
    gen: number,
    owner: string
  ): Promise<void> {
    const storedEntries = this.loadCloseDeleteJournal(active.serverOrigin, active.keys.accountHeader);
    if (storedEntries.length === 0) {
      return;
    }
    const failedTitles: { readonly clipId: string; readonly clipTitle: string }[] = [];

    for (const stored of storedEntries) {
      if (!this.isCurrent(gen, owner)) {
        return;
      }
      let payload: CloseDeletePayload | null = null;
      try {
        const plain = await openRecord(
          base64UrlDecode(stored.salt),
          base64UrlDecode(stored.ciphertext),
          active.keys.accountId,
          active.keys.dataKey,
          closeDeleteCollection,
          hexDecode(stored.clipId)
        );
        const parsed: unknown = JSON.parse(utf8Decode(plain));
        payload = parseCloseDeletePayload(parsed, stored.clipId);
      } catch (err) {
        console.warn('Discarding unreadable close-delete journal entry.', err);
      }
      if (!payload) {
        this.removeCloseDeleteJournalEntry(active.serverOrigin, active.keys.accountHeader, stored.clipId);
        continue;
      }

      let remote: RemoteRecord | 'missing';
      try {
        remote = await this.api.getRecord(headers, 'clips', payload.clipId);
      } catch (err) {
        if (err instanceof ApiError && err.status === 404) {
          remote = 'missing';
        } else {
          console.warn('Could not verify close-time deletion on return.', err);
          failedTitles.push({ clipId: payload.clipId, clipTitle: payload.clipTitle });
          this.removeCloseDeleteJournalEntry(active.serverOrigin, active.keys.accountHeader, stored.clipId);
          continue;
        }
      }
      if (!this.isCurrent(gen, owner)) {
        return;
      }

      if (remote === 'missing') {
        const cleaned = await this.deleteClipFiles(headers, null, payload.files);
        if (cleaned) {
          this.removeCloseDeleteJournalEntry(active.serverOrigin, active.keys.accountHeader, stored.clipId);
        }
        continue;
      }

      const decoded = await this.decodeRemoteRecord(remote, active.keys.accountId, active.keys.dataKey);
      if (!this.isCurrent(gen, owner)) {
        return;
      }
      if (!decoded) {
        failedTitles.push({ clipId: payload.clipId, clipTitle: payload.clipTitle });
        this.removeCloseDeleteJournalEntry(active.serverOrigin, active.keys.accountHeader, stored.clipId);
        continue;
      }

      if (decoded.deletedAt !== null) {
        const next = new Map(this.clipsMap());
        next.set(decoded.id, decoded);
        this.clipsMap.set(next);
        const cleaned = await this.deleteClipFiles(headers, null, payload.files);
        if (cleaned) {
          this.removeCloseDeleteJournalEntry(active.serverOrigin, active.keys.accountHeader, stored.clipId);
        }
        continue;
      }

      if (this.liveCopyWins(decoded, payload.deletedAt)) {
        const next = new Map(this.clipsMap());
        next.set(decoded.id, decoded);
        this.clipsMap.set(next);
        this.removeCloseDeleteJournalEntry(active.serverOrigin, active.keys.accountHeader, stored.clipId);
        continue;
      }

      try {
        await this.deleteClip(decoded, payload.deletedAt);
        await this.deleteClipFiles(headers, null, payload.files);
        this.removeCloseDeleteJournalEntry(active.serverOrigin, active.keys.accountHeader, stored.clipId);
      } catch (err) {
        console.warn('Could not reconcile pending deletion on return.', err);
        if (this.isCurrent(gen, owner)) {
          const next = new Map(this.clipsMap());
          next.set(decoded.id, decoded);
          this.clipsMap.set(next);
        }
        this.removeCloseDeleteJournalEntry(active.serverOrigin, active.keys.accountHeader, stored.clipId);
        failedTitles.push({ clipId: payload.clipId, clipTitle: payload.clipTitle });
      }
    }

    if (failedTitles.length > 0 && this.isCurrent(gen, owner)) {
      const first = failedTitles[0];
      this.deleteErrorState.set({
        clipId: first.clipId,
        clipTitle: first.clipTitle,
        message:
          failedTitles.length > 1
            ? `Could not delete ${failedTitles.length} clips. They were restored.`
            : 'Could not delete clip. It was restored.',
      });
    }
  }

  private liveCopyWins(entry: ClipEntry, deletedAt: number): boolean {
    if (entry.deletedAt !== null) {
      return false;
    }
    if (entry.timestamp > deletedAt) {
      return true;
    }
    const clocks: number[] = [];
    if (entry.isPinned) {
      clocks.push(this.protectionClock(entry, 'pinnedAt'));
    }
    if (entry.isBookmarked) {
      clocks.push(this.protectionClock(entry, 'bookmarkedAt'));
    }
    if (entry.tags.length > 0) {
      clocks.push(this.protectionClock(entry, 'tagsAt'));
    }
    for (const clock of clocks) {
      if (clock > deletedAt) {
        return true;
      }
    }
    return false;
  }

  private protectionClock(entry: ClipEntry, field: 'pinnedAt' | 'bookmarkedAt' | 'tagsAt'): number {
    const clip = entry.rawEnvelope.item['clip'];
    if (typeof clip !== 'object' || clip === null || Array.isArray(clip)) {
      return entry.modifiedAt;
    }
    const clocks = Object.getOwnPropertyDescriptor(clip, 'annotationClocks')?.value;
    if (typeof clocks !== 'object' || clocks === null || Array.isArray(clocks)) {
      return entry.modifiedAt;
    }
    const value = Object.getOwnPropertyDescriptor(clocks, field)?.value;
    return typeof value === 'number' && Number.isFinite(value) ? value : entry.modifiedAt;
  }

  async createShareLink(clip: ClipEntry, choice: ShareExpiryChoice): Promise<string> {
    const headers = this.auth.authHeaders;
    const owner = this.sessionKey();
    if (!headers || !owner) {
      throw new Error('Not signed in');
    }
    let payload: SharePayload;
    if (clip.type === 'image') {
      const loaded = await this.ensureImageLoaded(clip);
      if (!loaded) {
        throw new Error('Image data is not available.');
      }
      payload = {
        v: 1,
        kind: 'image',
        name: clip.title.endsWith(`.${loaded.ext}`) ? clip.title : `clip.${loaded.ext}`,
        mime: loaded.mime,
        data: base64UrlEncode(loaded.bytes),
      };
    } else {
      const fullText = await this.ensureTextLoaded(clip);
      if (this.sessionKey() !== owner) {
        throw new Error('Not signed in');
      }
      payload = {
        v: 1,
        kind: 'text',
        text: fullText,
      };
    }

    const nowSec = Math.floor(Date.now() / 1000);
    const oneDay = 24 * 60 * 60;
    const sevenDays = 7 * oneDay;
    const oneView = choice === 'one-view';
    const expiresAt = choice === '1-day' ? nowSec + oneDay : nowSec + sevenDays;

    if (this.sessionKey() !== owner) {
      throw new Error('Not signed in');
    }
    const sealed = await sealShare(payload);
    await this.api.createShare(headers, sealed.idHex, sealed.ciphertext, expiresAt, oneView);
    const serverOrigin = this.serverConfig.requireOrigin();
    return `${window.location.origin}/#/s/${encodeURIComponent(serverOrigin)}/${sealed.idHex}/${sealed.keyFragment}`;
  }

  private async runLoop(signal: AbortSignal, gen: number, owner: string): Promise<void> {
    try {
      const info = await this.api.getInfo();
      if (this.isCurrent(gen, owner)) {
        this.maxWaitSeconds = Math.max(0, Math.min(info.maxWaitSeconds, 25));
      }
    } catch {
      if (this.isCurrent(gen, owner)) {
        this.maxWaitSeconds = 20;
      }
    }

    let waitSeconds = 0;
    let failures = 0;
    let reconciledCloseDeletes = false;

    while (!signal.aborted && this.isCurrent(gen, owner)) {
      const active = this.auth.session();
      const headers = this.auth.authHeaders;
      if (!active || !headers) {
        break;
      }
      if (waitSeconds === 0) {
        this.syncStatusState.set('syncing');
      }
      if (!reconciledCloseDeletes) {
        await this.reconcilePendingCloseDeletes(headers, active, gen, owner);
        reconciledCloseDeletes = true;
        if (!this.isCurrent(gen, owner)) {
          break;
        }
      }
      try {
        const page = await this.api.getChanges(headers, this.bookmark, waitSeconds, signal);
        if (!this.isCurrent(gen, owner)) {
          break;
        }
        failures = 0;
        this.syncErrorState.set(null);
        if (page.records.length > 0) {
          await this.applyRemoteRecords(page.records, active.keys.accountId, active.keys.dataKey, gen, owner);
        }
        if (!this.isCurrent(gen, owner)) {
          break;
        }
        this.bookmark = page.next;
        if (page.inbox > 0 && page.inbox !== this.inboxCount) {
          const imported = await this.collectInbox(headers, active, gen, owner);
          if (!this.isCurrent(gen, owner)) {
            break;
          }
          if (imported) {
            this.inboxCount = page.inbox;
          }
        } else if (page.inbox === 0) {
          this.inboxCount = 0;
          this.inboxWaitingOnAnotherDeviceState.set(false);
        }
        this.lastSyncedAtState.set(Date.now());
        if (!page.more) {
          this.initialSyncDoneState.set(true);
          this.syncStatusState.set('live');
        }
        waitSeconds = page.more ? 0 : this.maxWaitSeconds;
      } catch (err) {
        if (signal.aborted || !this.isCurrent(gen, owner)) {
          break;
        }
        if (!this.auth.isSignedIn()) {
          break;
        }
        if (err instanceof ApiError && err.status === 401 && err.code === 'oidc-required') {
          break;
        }
        if (err instanceof ApiError && err.status === 400 && err.code === 'invalid_grant') {
          break;
        }
        if (err instanceof ApiError && err.status === 410) {
          this.syncStatusState.set('error');
          this.syncErrorState.set('Session expired.');
          await this.auth.signOut(false, false, true, true, 'Your account key changed on another device. Sign in again to continue.');
          break;
        }
        failures = Math.min(failures + 1, 5);
        this.syncStatusState.set('error');
        this.syncErrorState.set('Reconnecting to sync server…');
        const delayMs = Math.min(15000, 1000 * 2 ** (failures - 1));
        await this.delayRetry(delayMs, signal);
        waitSeconds = 0;
      }
    }
    if (this.generation === gen) {
      this.loopRunning = false;
    }
  }

  private async applyRemoteRecords(
    records: readonly RemoteRecord[],
    accountId: Uint8Array,
    dataKey: Uint8Array,
    gen: number,
    owner: string
  ): Promise<void> {
    const next = new Map(this.clipsMap());
    let changed = false;
    for (const record of records) {
      if (!this.isCurrent(gen, owner)) {
        return;
      }
      if (record.collection !== 'clips') {
        continue;
      }
      const existing = next.get(record.id);
      if (existing && existing.position >= record.position) {
        continue;
      }
      const entry = await this.decodeRemoteRecord(record, accountId, dataKey);
      if (!this.isCurrent(gen, owner)) {
        return;
      }
      if (entry) {
        next.set(entry.id, entry);
        changed = true;
      }
    }
    if (changed && this.isCurrent(gen, owner)) {
      this.clipsMap.set(next);
    }
  }

  private async decodeRemoteRecord(
    record: RemoteRecord,
    accountId: Uint8Array,
    dataKey: Uint8Array
  ): Promise<ClipEntry | null> {
    try {
      const plain = await openRecord(
        base64UrlDecode(record.salt),
        base64UrlDecode(record.ciphertext),
        accountId,
        dataKey,
        record.collection,
        hexDecode(record.id)
      );
      const envelope = JSON.parse(utf8Decode(plain)) as RecordEnvelope;
      if (envelope.v !== 1 || typeof envelope.item !== 'object' || envelope.item === null) {
        return null;
      }
      const wire = envelope.item as unknown as ClipWire;
      return this.buildClipEntry(record.id, record.position, envelope, wire);
    } catch {
      return null;
    }
  }

  private buildClipEntry(
    id: string,
    position: number,
    envelope: RecordEnvelope,
    wire: ClipWire
  ): ClipEntry {
    if (typeof wire.deletedAt === 'number') {
      return {
        id,
        position,
        deletedAt: wire.deletedAt,
        type: 'text',
        displayKind: 'text',
        swatchColor: null,
        title: '',
        timestamp: wire.deletedAt,
        modifiedAt: wire.deletedAt,
        sourceApp: null,
        deviceOrigin: '',
        textContent: null,
        isPinned: false,
        isBookmarked: false,
        tags: [],
        ocrText: null,
        searchIndex: null,
        aiTags: [],
        originalSizeBytes: null,
        sourceAddress: null,
        files: {},
        rawEnvelope: envelope,
      };
    }
    const clip = wire.clip;
    if (!clip) {
      throw new Error('Malformed clip record');
    }
    const classified = classifyClip(clip.type, clip.textContent ?? null);
    return {
      id,
      position,
      deletedAt: null,
      type: clip.type,
      displayKind: classified.kind,
      swatchColor: classified.swatch,
      title: clipTitle(clip.type, clip.textContent ?? null, clip.ocrText ?? null, clip.sourceApp ?? null),
      timestamp: clip.timestamp,
      modifiedAt: clip.modifiedAt,
      sourceApp: clip.sourceApp ?? null,
      deviceOrigin: clip.deviceOrigin ?? '',
      textContent: clip.textContent ?? null,
      isPinned: Boolean(clip.isPinned),
      isBookmarked: Boolean(clip.isBookmarked),
      tags: Array.isArray(clip.tags) ? clip.tags : [],
      ocrText: clip.ocrText ?? null,
      searchIndex: clip.searchIndex ?? null,
      aiTags: Array.isArray(clip.aiTags) ? clip.aiTags : [],
      originalSizeBytes: typeof clip.originalSizeBytes === 'number' ? clip.originalSizeBytes : null,
      sourceAddress: clip.source?.address ?? null,
      files: envelope.files ?? {},
      rawEnvelope: envelope,
    };
  }

  private async downloadAndOpenFile(
    clipId: string,
    kind: string,
    descriptor: FileDescriptor
  ): Promise<Uint8Array<ArrayBuffer>> {
    const headers = this.auth.authHeaders;
    if (!headers) {
      throw new Error('Not signed in');
    }
    const gen = this.generation;
    const key = `${clipId}:${kind}`;
    const existing = this.inFlightFiles.get(key);
    if (existing) {
      return existing;
    }
    const nextLoading = new Set(this.loadingFiles());
    nextLoading.add(key);
    this.loadingFiles.set(nextLoading);
    const flight: { current: Promise<Uint8Array<ArrayBuffer>> | null } = { current: null };
    const task = (async () => {
      try {
        const fileIdHex = hexEncode(base64UrlDecode(descriptor.id));
        const storedBytes = await this.api.getFile(headers, fileIdHex);
        return await openFile(storedBytes, descriptor);
      } finally {
        if (flight.current !== null && this.inFlightFiles.get(key) === flight.current) {
          this.inFlightFiles.delete(key);
        }
        if (this.generation === gen) {
          const doneLoading = new Set(this.loadingFiles());
          doneLoading.delete(key);
          this.loadingFiles.set(doneLoading);
        }
      }
    })();
    flight.current = task;
    this.inFlightFiles.set(key, task);
    return task;
  }

  private readImageDimensions(url: string): Promise<{ readonly width: number | null; readonly height: number | null }> {
    return new Promise((resolve) => {
      const img = new Image();
      img.onload = () => resolve({ width: img.naturalWidth || null, height: img.naturalHeight || null });
      img.onerror = () => resolve({ width: null, height: null });
      img.src = url;
    });
  }

  async discardUnreadableInboxItem(id: string): Promise<void> {
    const headers = this.auth.authHeaders;
    const owner = this.sessionKey();
    if (!headers || !owner) {
      throw new Error('Not signed in');
    }
    if (!this.unreadableInboxState().some((item) => item.id === id)) {
      return;
    }
    await this.api.deleteInboxItem(headers, id);
    if (this.sessionKey() !== owner) {
      return;
    }
    this.forgetUnreadable(id);
    this.pendingInboxCommits.delete(id);
  }

  private async collectInbox(
    headers: AccountAuth,
    active: ActiveSession,
    gen: number,
    owner: string
  ): Promise<boolean> {
    let after: string | undefined;
    let retryLater = false;
    try {
      for (;;) {
        if (!this.isCurrent(gen, owner)) {
          return false;
        }
        const page = await this.api.listInbox(headers, after);
        for (const item of page.items) {
          if (!this.isCurrent(gen, owner)) {
            return false;
          }
          let outcome: InboxImportOutcome;
          try {
            outcome = await this.importInboxItem(headers, active, item, gen, owner);
          } catch (err) {
            console.warn('Could not import an inbox item.', item.id, err);
            retryLater = true;
            continue;
          }
          if (!this.isCurrent(gen, owner)) {
            return false;
          }
          if (outcome === 'waiting') {
            if (this.isCurrent(gen, owner)) {
              this.inboxWaitingOnAnotherDeviceState.set(true);
            }
            continue;
          }
          if (outcome === 'unreadable') {
            this.noteUnreadable(item.id, gen, owner);
            continue;
          }
          if (outcome !== 'imported') {
            retryLater = true;
            continue;
          }
          try {
            await this.api.deleteInboxItem(headers, item.id);
            this.forgetUnreadable(item.id);
          } catch (err) {
            console.warn('Could not remove an imported inbox item.', item.id, err);
            retryLater = true;
          }
        }
        if (!page.more || !page.next || page.next === after) {
          break;
        }
        after = page.next;
      }
      return !retryLater;
    } catch (err) {
      console.warn('Could not collect inbox items.', err);
      return false;
    }
  }

  private async importInboxItem(
    headers: AccountAuth,
    active: ActiveSession,
    item: InboxListItem,
    gen: number,
    owner: string
  ): Promise<InboxImportOutcome> {
    let opened: OpenedInboxItem;
    try {
      opened = await openInboxItem(
        base64UrlDecode(item.enc),
        base64UrlDecode(item.ciphertext),
        active.keys.inboxKey,
        active.keys.xwingSeed,
        active.keys.accountId,
        hexDecode(item.id)
      );
    } catch (err) {
      if (err instanceof InboxNeedsAnotherDeviceError) {
        return 'waiting';
      }
      console.warn('Could not open an inbox item.', item.id, err);
      return 'unreadable';
    }
    const attribution = this.inboxAttribution(item, opened);
    const kind = attribution.kind;
    const label = this.inboxSourceLabel(kind, attribution.source, opened.sender);
    const when = opened.receivedAt * millisPerSecond;
    const plans: PlannedInboxClip[] = [];
    if (kind === 'email') {
      const notes: string[] = [];
      const attachments: PlannedInboxClip[] = [];
      for (let index = 0; index < opened.attachments.length; index++) {
        const attachment = opened.attachments[index];
        const idHex = await this.inboxAttachmentId(hexDecode(item.id), index);
        const mime = attachment.mime.toLowerCase();
        if (mime.startsWith('image/') && !mime.includes('svg')) {
          let bytes: Uint8Array<ArrayBuffer>;
          try {
            bytes = base64UrlDecode(attachment.data);
          } catch (err) {
            console.warn('Could not read an inbox image.', item.id, err);
            return 'unreadable';
          }
          attachments.push(await this.planImageClip(idHex, bytes, label, when));
        } else if ((mime.startsWith('text/') || mime === 'application/json')) {
          let bytes: Uint8Array<ArrayBuffer>;
          try {
            bytes = base64UrlDecode(attachment.data);
          } catch (err) {
            console.warn('Could not read an inbox attachment.', item.id, err);
            return 'unreadable';
          }
          const text = this.utf8Text(bytes);
          if (text !== null && text.length > 0) {
            attachments.push(await this.planTextClip(idHex, text, label, when));
          } else {
            notes.push(`[Attachment: ${attachment.name} (${attachment.mime})]`);
          }
        } else {
          notes.push(`[Attachment: ${attachment.name} (${attachment.mime})]`);
        }
      }
      const sections: string[] = [];
      const subject = opened.title?.trim();
      if (subject) {
        sections.push(subject);
      }
      if (opened.text.length > 0) {
        sections.push(opened.text);
      }
      if (notes.length > 0) {
        sections.push(notes.join('\n'));
      }
      if (sections.length > 0) {
        plans.push(await this.planTextClip(item.id, sections.join('\n\n'), label, when));
      }
      plans.push(...attachments);
    } else if (opened.text.length > 0) {
      plans.push(await this.planTextClip(item.id, opened.text, label, when));
    } else {
      console.warn('Inbox item has no text to save.', item.id);
      return 'unreadable';
    }
    if (!this.isCurrent(gen, owner)) {
      return 'retry';
    }
    let waitingOnWrite = false;
    for (const plan of plans) {
      const outcome = await this.storeInboxClip(headers, active, plan, gen, owner);
      if (!this.isCurrent(gen, owner)) {
        return 'retry';
      }
      if (outcome === 'retry') {
        waitingOnWrite = true;
      }
    }
    if (waitingOnWrite) {
      return 'retry';
    }
    return 'imported';
  }

  private utf8Text(bytes: Uint8Array): string | null {
    try {
      return new TextDecoder('utf-8', { fatal: true }).decode(bytes);
    } catch (err) {
      console.warn('Ignoring an inbox attachment that is not UTF-8.', err);
      return null;
    }
  }

  private inboxAttribution(
    item: InboxListItem,
    opened: OpenedInboxItem
  ): { readonly kind: string; readonly source: string } {
    if (item.kind === undefined && item.source === undefined) {
      return { kind: opened.kind ?? '', source: opened.source ?? '' };
    }
    const kind = item.kind ?? '';
    const source = item.source ?? '';
    if (kind !== '' && !isInboxTokenKind(kind)) {
      console.warn('Inbox item lists an invalid token kind.', item.id);
    }
    if (source !== '' && !isInboxTokenName(source)) {
      console.warn('Inbox item lists an invalid token name.', item.id);
    }
    return { kind, source };
  }

  private inboxSourceLabel(kind: string, source: string, sender: string | undefined): string {
    if (kind === 'email') {
      const from = sender?.trim();
      return from ? `From email · ${from}` : 'From email';
    }
    if ((kind === 'webhook' || kind === 'agent') && isInboxTokenName(source)) {
      return `From ${kind} · ${source}`;
    }
    if (kind === 'webhook' || kind === 'agent') {
      return `From ${kind}`;
    }
    return 'From inbox';
  }

  private noteUnreadable(id: string, gen: number, owner: string): void {
    if (!this.isCurrent(gen, owner)) {
      return;
    }
    this.unreadableInboxState.update((items) => {
      if (items.some((item) => item.id === id)) {
        return items;
      }
      return [...items, { id }];
    });
  }

  private forgetUnreadable(id: string): void {
    this.unreadableInboxState.update((items) => (items.some((item) => item.id === id) ? items.filter((item) => item.id !== id) : items));
  }

  private async inboxAttachmentId(itemId: Uint8Array, index: number): Promise<string> {
    const digest = await sha256(frame(utf8Encode('yank-sync/1/inbox-attachment'), itemId, u64be(index)));
    return hexEncode(digest.subarray(0, 16));
  }

  private async planTextClip(idHex: string, text: string, source: string, when: number): Promise<PlannedInboxClip> {
    const encoded = utf8Encode(text);
    const live = this.inboxLiveClip('text', source, when);
    if (encoded.byteLength <= inlineTextBytes) {
      return {
        idHex,
        live: { ...live, textContent: text, hasTextFile: false },
        files: {},
        uploads: [],
      };
    }
    const sealed = await sealFile(encoded);
    const preview = Array.from(text).slice(0, textPreviewChars).join('');
    return {
      idHex,
      live: {
        ...live,
        textContent: preview,
        hasTextFile: true,
        originalSizeBytes: encoded.byteLength,
      },
      files: { text: sealed.descriptor },
      uploads: [{ idHex: hexEncode(base64UrlDecode(sealed.descriptor.id)), stored: sealed.storedBytes }],
    };
  }

  private async planImageClip(
    idHex: string,
    bytes: Uint8Array<ArrayBuffer>,
    source: string,
    when: number
  ): Promise<PlannedInboxClip> {
    const sealed = await sealFile(bytes);
    return {
      idHex,
      live: { ...this.inboxLiveClip('image', source, when), hasImageFile: true },
      files: { image: sealed.descriptor },
      uploads: [{ idHex: hexEncode(base64UrlDecode(sealed.descriptor.id)), stored: sealed.storedBytes }],
    };
  }

  private inboxLiveClip(type: 'text' | 'image', source: string, when: number): LiveClipWire {
    return {
      type,
      timestamp: when,
      sourceApp: source,
      hasTextFile: false,
      hasImageFile: false,
      hasRichFile: false,
      hasRichContent: false,
      isPinned: false,
      isBookmarked: false,
      tags: [],
      isTruncated: false,
      aiTags: [],
      modifiedAt: when,
      deviceOrigin: '',
    };
  }

  private async storeInboxClip(
    headers: AccountAuth,
    active: ActiveSession,
    plan: PlannedInboxClip,
    gen: number,
    owner: string
  ): Promise<'stored' | 'exists' | 'retry'> {
    try {
      const pending = this.pendingInboxCommits.get(plan.idHex) ?? (await this.prepareInboxCommit(headers, active, plan));
      if (!pending) {
        return 'retry';
      }
      return await this.commitInboxClip(headers, active, pending, gen, owner);
    } catch (err) {
      console.warn('Could not store an inbox clip.', plan.idHex, err);
      return 'retry';
    }
  }

  private async prepareInboxCommit(
    headers: AccountAuth,
    active: ActiveSession,
    plan: PlannedInboxClip
  ): Promise<PendingInboxCommit | null> {
    const uploaded: string[] = [];
    try {
      for (const upload of plan.uploads) {
        await this.api.putFile(headers, upload.idHex, upload.stored);
        uploaded.push(upload.idHex);
      }
      const envelope: RecordEnvelope = { v: 1, files: plan.files, item: { clip: plan.live } };
      const sealed = await sealRecord(
        utf8Encode(canonicalJsonString(envelope)),
        active.keys.accountId,
        active.keys.dataKey,
        'clips',
        hexDecode(plan.idHex)
      );
      const pending: PendingInboxCommit = {
        idHex: plan.idHex,
        envelope,
        live: plan.live,
        writeSalt: sealed.writeSalt,
        ciphertext: sealed.ciphertext,
        uploaded,
      };
      this.pendingInboxCommits.set(plan.idHex, pending);
      return pending;
    } catch (err) {
      console.warn('Could not store an inbox clip.', plan.idHex, err);
      await this.releaseUnreferenced(headers, active, uploaded, null);
      return null;
    }
  }

  private async commitInboxClip(
    headers: AccountAuth,
    active: ActiveSession,
    pending: PendingInboxCommit,
    gen: number,
    owner: string
  ): Promise<'stored' | 'exists' | 'retry'> {
    for (let attempt = 1; attempt <= inboxCommitAttempts; attempt++) {
      if (!this.isCurrent(gen, owner)) {
        return 'retry';
      }
      try {
        const position = await this.api.putRecord(
          headers,
          'clips',
          pending.idHex,
          pending.writeSalt,
          pending.ciphertext,
          null
        );
        this.pendingInboxCommits.delete(pending.idHex);
        this.installInboxClip(pending, position, gen, owner);
        return 'stored';
      } catch (err) {
        const outcome = await this.reconcileInboxWrite(headers, active, pending, err, gen, owner);
        if (outcome !== 'again') {
          return outcome;
        }
        if (attempt === inboxCommitAttempts) {
          console.warn('Inbox clip write is still unconfirmed; keeping the uploaded file.', pending.idHex);
          return 'retry';
        }
        const signal = this.loopAbort?.signal ?? new AbortController().signal;
        await this.delay(inboxCommitRetryMs, signal);
      }
    }
    return 'retry';
  }

  private async reconcileInboxWrite(
    headers: AccountAuth,
    active: ActiveSession,
    pending: PendingInboxCommit,
    err: unknown,
    gen: number,
    owner: string
  ): Promise<'exists' | 'retry' | 'again'> {
    if (err instanceof ApiError && (err.status === 412 || err.status === 409)) {
      const record = err.conflictRecord ?? (await this.readCommittedInboxClip(headers, pending.idHex));
      if (record === 'missing') {
        return 'again';
      }
      if (record) {
        await this.finishExistingInboxClip(headers, active, pending, record, gen, owner);
        return 'exists';
      }
      console.warn('Could not confirm an inbox clip.', pending.idHex, err);
      return 'retry';
    }
    if (err instanceof ApiError && recordWriteRefusedStatuses.has(err.status)) {
      await this.releaseUnreferenced(headers, active, pending.uploaded, null);
      this.pendingInboxCommits.delete(pending.idHex);
      console.warn('The sync server refused an inbox clip.', pending.idHex, err);
      return 'retry';
    }
    const record = await this.readCommittedInboxClip(headers, pending.idHex);
    if (record === 'missing') {
      // A follow-up GET can pass the PUT, so 404 does not prove the file is unused.
      return 'again';
    }
    if (record) {
      await this.finishExistingInboxClip(headers, active, pending, record, gen, owner);
      return 'exists';
    }
    console.warn('Could not confirm an inbox clip.', pending.idHex, err);
    return 'retry';
  }

  private async readCommittedInboxClip(
    headers: AccountAuth,
    idHex: string
  ): Promise<RemoteRecord | 'missing' | null> {
    try {
      return await this.api.getRecord(headers, 'clips', idHex);
    } catch (err) {
      if (err instanceof ApiError && err.status === 404) {
        return 'missing';
      }
      console.warn('Could not read an inbox clip after an uncertain write.', idHex, err);
      return null;
    }
  }

  private async finishExistingInboxClip(
    headers: AccountAuth,
    active: ActiveSession,
    pending: PendingInboxCommit,
    record: RemoteRecord,
    gen: number,
    owner: string
  ): Promise<void> {
    const entry = await this.releaseUnreferenced(headers, active, pending.uploaded, record);
    this.pendingInboxCommits.delete(pending.idHex);
    if (entry && this.isCurrent(gen, owner)) {
      const next = new Map(this.clipsMap());
      next.set(entry.id, entry);
      this.clipsMap.set(next);
    }
  }

  private installInboxClip(pending: PendingInboxCommit, position: number, gen: number, owner: string): void {
    if (!this.isCurrent(gen, owner)) {
      return;
    }
    const entry = this.buildClipEntry(pending.idHex, position, pending.envelope, { clip: pending.live });
    const next = new Map(this.clipsMap());
    next.set(entry.id, entry);
    this.clipsMap.set(next);
  }

  private async releaseUnreferenced(
    headers: AccountAuth,
    active: ActiveSession,
    uploaded: readonly string[],
    record: RemoteRecord | null
  ): Promise<ClipEntry | null> {
    let keep: Set<string> | null = null;
    let entry: ClipEntry | null = null;
    if (record) {
      entry = await this.decodeRemoteRecord(record, active.keys.accountId, active.keys.dataKey);
      if (!entry) {
        return null;
      }
      keep = new Set<string>();
      for (const descriptor of Object.values(entry.files)) {
        keep.add(hexEncode(base64UrlDecode(descriptor.id)));
      }
    } else {
      keep = new Set<string>();
    }
    for (const idHex of uploaded) {
      if (keep.has(idHex)) {
        continue;
      }
      try {
        await this.api.deleteFile(headers, idHex);
      } catch (err) {
        console.warn('Could not delete an inbox file the saved clip does not use.', err);
      }
    }
    return entry;
  }

  private delay(ms: number, signal: AbortSignal): Promise<void> {
    return new Promise((resolve) => {
      const timer = setTimeout(resolve, ms);
      signal.addEventListener(
        'abort',
        () => {
          clearTimeout(timer);
          resolve();
        },
        { once: true }
      );
    });
  }

  private delayRetry(ms: number, loopSignal: AbortSignal): Promise<void> {
    const controller = new AbortController();
    this.retrySleepAbort = controller;
    return new Promise((resolve) => {
      const finish = () => {
        clearTimeout(timer);
        if (this.retrySleepAbort === controller) {
          this.retrySleepAbort = null;
        }
        loopSignal.removeEventListener('abort', finish);
        controller.signal.removeEventListener('abort', finish);
        resolve();
      };
      const timer = setTimeout(finish, ms);
      loopSignal.addEventListener('abort', finish, { once: true });
      controller.signal.addEventListener('abort', finish, { once: true });
    });
  }
}
