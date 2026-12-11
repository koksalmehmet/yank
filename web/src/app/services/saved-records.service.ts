// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Injectable, computed, inject, signal } from '@angular/core';
import { base64UrlDecode, hexEncode, randomBytes, utf8Decode, utf8Encode } from '../crypto/bytes';
import { SealedFileBlob, openFileBlob, sealFileBlob, storedFileLength } from '../crypto/file-stream';
import { PendingUpload, deletePendingUpload, loadPendingUploads, savePendingUpload } from '../crypto/device-store';
import { FileDescriptor, GCM_TAG_SIZE, fileChunkCount, openFile, sealFile } from '../crypto/protocol';
import {
  FILE_CONTENT_FILE,
  FILE_NAME_MAX_CHARS,
  MEETING_DECISIONS_MAX,
  MEETING_DECISION_MAX_CHARS,
  MEETING_SPEAKERS_MAX,
  MEETING_SUMMARY_MAX_BYTES,
  MEETING_TODOS_MAX,
  MEETING_TODO_TEXT_MAX_CHARS,
  MEETING_TRANSCRIPT_FILE,
  NOTE_MAX_BYTES,
  PAGE_ADDRESS_MAX_CHARS,
  PAGE_TEXT_FILE,
  PAGE_TEXT_MAX_BYTES,
  PAGE_TITLE_MAX_CHARS,
  SAVED_COLLECTION,
  SavedFile,
  SavedMeeting,
  SavedNote,
  SavedPage,
  SavedRecordEntry,
  SavedSpeaker,
  SavedTodo,
  SavedVoice,
  SavedWire,
  TRANSCRIPT_MAX_BYTES,
  TranscriptSegment,
  VOICE_NAME_PREFIX,
  deletedSavedWire,
  fieldValue,
  isWebAddress,
  mergeLostSavedWrite,
  newSavedWire,
  noteNameFromText,
  parseSavedRecord,
  parseTodos,
  scalarCount,
  truncateUtf8,
  withField,
  withFields,
} from '../models/saved.models';
import { RecordEnvelope } from '../models/sync.models';
import { AuthService } from './auth.service';
import { CollectionSink, RecordWriterService, SinkRecord, StoredEnvelope } from './record-writer.service';
import { SyncApiService } from './sync-api.service';
import { isTransientFailure } from './sync-http';

/** Something the person must fix in a save form; its message is meant to be shown as it is. */
export class SavedFormError extends Error {}

/** Note text the person wrote but that could not be saved as they left it. */
export interface UnsavedNote {
  readonly text: string;
  readonly message: string;
}

/** The written part of a meeting: what the notes say. */
export interface MeetingNoteContent {
  readonly summary: string;
  readonly decisions: readonly string[];
  readonly todos: readonly SavedTodo[];
}

export interface NewMeeting extends MeetingNoteContent {
  readonly name: string;
  readonly startedAt: number;
  readonly endedAt: number;
  readonly speakers: readonly SavedSpeaker[];
  readonly segments: readonly TranscriptSegment[];
}

export interface VoiceRecording {
  readonly audio: Blob;
  readonly durationMs: number;
  readonly startedAt: number;
}

type UploadReport = (doneBytes: number, totalBytes: number) => void;

interface UploadHome {
  readonly address: string;
  readonly accountId: string;
}

interface KeptVoiceUpload {
  readonly home: UploadHome;
  readonly idHex: string;
}

type PendingItem =
  | { readonly kind: 'file'; readonly fileName: string; readonly type: string; readonly size: number; readonly group: string | null }
  | { readonly kind: 'voice'; readonly durationMs: number; readonly mime: string; readonly startedAt: number; readonly group: string | null };

function asRecord(value: unknown): Record<string, unknown> | null {
  return typeof value === 'object' && value !== null && !Array.isArray(value) ? (value as Record<string, unknown>) : null;
}

function readPendingItem(text: string): PendingItem | null {
  let parsed: unknown;
  try {
    parsed = JSON.parse(text);
  } catch {
    return null;
  }
  const item = asRecord(parsed);
  if (item === null) {
    return null;
  }
  const group = item['group'];
  if (group !== null && typeof group !== 'string') {
    return null;
  }
  if (item['kind'] === 'file' && typeof item['fileName'] === 'string' && typeof item['type'] === 'string' && typeof item['size'] === 'number') {
    return { kind: 'file', fileName: item['fileName'], type: item['type'], size: item['size'], group };
  }
  if (item['kind'] === 'voice' && typeof item['durationMs'] === 'number' && typeof item['mime'] === 'string' && typeof item['startedAt'] === 'number') {
    return { kind: 'voice', durationMs: item['durationMs'], mime: item['mime'], startedAt: item['startedAt'], group };
  }
  return null;
}

function readDescriptor(bytes: Uint8Array): FileDescriptor | null {
  let parsed: unknown;
  try {
    parsed = JSON.parse(utf8Decode(bytes));
  } catch {
    return null;
  }
  const value = asRecord(parsed);
  if (
    value === null ||
    typeof value['id'] !== 'string' ||
    typeof value['key'] !== 'string' ||
    typeof value['sha256'] !== 'string' ||
    typeof value['length'] !== 'number' ||
    typeof value['chunks'] !== 'number'
  ) {
    return null;
  }
  return { id: value['id'], key: value['key'], sha256: value['sha256'], length: value['length'], chunks: value['chunks'] };
}

function fileIdHex(descriptor: FileDescriptor): string {
  return hexEncode(base64UrlDecode(descriptor.id));
}

const UPLOAD_STAGES = 2;

function stagedProgress(report: UploadReport | undefined, size: number): { readonly sealing: UploadReport | undefined; readonly sending: UploadReport | undefined } {
  const total = size * UPLOAD_STAGES;
  return {
    sealing: report ? (done: number) => report(done, total) : undefined,
    sending: report
      ? (done: number, sealedTotal: number) => report(size + (sealedTotal === 0 ? 0 : Math.floor((done / sealedTotal) * size)), total)
      : undefined,
  };
}

function voiceKey(recording: VoiceRecording): string {
  return `voice:${recording.startedAt}`;
}

function uploadKey(file: File): string {
  return `${file.name}:${file.size}:${file.lastModified}`;
}

function audioType(mime: string): string {
  return mime.split(';')[0].trim();
}

function voiceName(startedAt: number): string {
  const when = new Intl.DateTimeFormat(undefined, { day: 'numeric', month: 'short', hour: '2-digit', minute: '2-digit' }).format(startedAt);
  return `${VOICE_NAME_PREFIX} · ${when}`;
}

function savedWire(envelope: RecordEnvelope): SavedWire | null {
  const wire = envelope.item['saved'];
  return typeof wire === 'object' && wire !== null && !Array.isArray(wire) ? (wire as SavedWire) : null;
}

function toStored(entry: SavedRecordEntry): StoredEnvelope {
  return { envelope: entry.envelope, position: entry.position };
}

/** The Saved items beside text and links: notes, pages, meetings and files. */
@Injectable({ providedIn: 'root' })
export class SavedRecordsService implements CollectionSink {
  readonly collection = SAVED_COLLECTION;

  private readonly api = inject(SyncApiService);
  private readonly auth = inject(AuthService);
  private readonly writer = inject(RecordWriterService);
  private readonly entries = signal<ReadonlyMap<string, SavedRecordEntry>>(new Map());
  private readonly positions = new Map<string, number>();
  private readonly pageTexts = new Map<string, string>();
  private readonly sealedUploads = new Map<string, SealedFileBlob>();
  private readonly keptVoiceUploads = new Map<string, KeptVoiceUpload>();
  private resuming = false;

  /** Note text that could not be saved as the person left it, by note id; a note not yet saved has the id it will be created with. */
  readonly unsavedNotes = signal<ReadonlyMap<string, UnsavedNote>>(new Map());
  /** The newest failure of such a save, for the page to show until it is dismissed. */
  readonly backgroundError = signal<{ readonly message: string; readonly noteKey: string } | null>(null);
  readonly uploadStatus = signal<string | null>(null);
  readonly uploadFailure = signal<string | null>(null);

  /** Live items, newest first. */
  readonly items = computed<readonly SavedRecordEntry[]>(() =>
    [...this.entries().values()].sort((a, b) => b.createdAt - a.createdAt)
  );

  /** What Saved shows: every item except file clips, which "Keep clips for" deletes. */
  readonly library = computed<readonly SavedRecordEntry[]>(() =>
    this.items().filter((item) => item.kind !== 'file' || item.kept)
  );

  wantsRecord(id: string, position: number): boolean {
    const known = this.positions.get(id);
    return known === undefined || known < position;
  }

  apply(records: readonly SinkRecord[]): void {
    const next = new Map(this.entries());
    for (const record of records) {
      this.positions.set(record.id, record.position);
      const entry = parseSavedRecord(record.id, record.position, record.envelope);
      if (entry) {
        next.set(record.id, entry);
      } else {
        next.delete(record.id);
      }
    }
    this.entries.set(next);
  }

  reset(): void {
    this.backgroundError.set(null);
    this.unsavedNotes.set(new Map());
    this.entries.set(new Map());
    this.positions.clear();
    this.pageTexts.clear();
    this.sealedUploads.clear();
    for (const kept of this.keptVoiceUploads.values()) {
      deletePendingUpload(kept.home.address, kept.home.accountId, kept.idHex).catch((err: unknown) => {
        console.warn('Could not forget a voice memo left from this sign-in.', err);
      });
    }
    this.uploadStatus.set(null);
    this.uploadFailure.set(null);
  }

  find(id: string): SavedRecordEntry | null {
    return this.entries().get(id) ?? null;
  }

  keepUnsavedNote(key: string, note: UnsavedNote): void {
    this.unsavedNotes.update((all) => new Map(all).set(key, note));
    this.backgroundError.set({ message: note.message, noteKey: key });
  }

  clearUnsavedNote(key: string): void {
    if (!this.unsavedNotes().has(key)) {
      return;
    }
    this.unsavedNotes.update((all) => {
      const next = new Map(all);
      next.delete(key);
      return next;
    });
    if (this.backgroundError()?.noteKey === key) {
      this.backgroundError.set(null);
    }
  }

  async createNote(text: string, group: string | null, idHex?: string): Promise<SavedNote> {
    const body = this.checkNoteText(text);
    const entry = await this.create(
      'note',
      noteNameFromText(body),
      group,
      { text: body, renamed: false },
      {},
      {},
      idHex,
      (id, current, fresh) => this.noteOverExisting(id, current, fresh, body)
    );
    return entry as SavedNote;
  }

  async updateNoteText(note: SavedNote, text: string): Promise<SavedNote> {
    const body = this.checkNoteText(text);
    if (body === note.text) {
      return note;
    }
    const updated = await this.edit(note, (wire, now) =>
      withFields(
        wire,
        note.renamed ? { text: body } : { text: body, name: noteNameFromText(body) },
        now
      )
    );
    return updated as SavedNote;
  }

  async rename(entry: SavedRecordEntry, name: string): Promise<SavedRecordEntry> {
    const trimmed = name.trim();
    if (!trimmed) {
      throw new SavedFormError('Give it a name.');
    }
    return this.edit(entry, (wire, now) =>
      withFields(wire, entry.kind === 'note' ? { name: trimmed, renamed: true } : { name: trimmed }, now)
    );
  }

  async setGroup(entry: SavedRecordEntry, group: string | null): Promise<SavedRecordEntry> {
    return this.edit(entry, (wire, now) => withField(wire, 'group', group, now));
  }

  /** Deletes the item. Its files go from the server only after the server has accepted the record without them. */
  async remove(entry: SavedRecordEntry): Promise<void> {
    const removedFiles = Object.values(entry.files);
    const now = Date.now();
    await this.writeEdit(entry, (current) => {
      const wire = savedWire(current.envelope);
      return wire === null ? null : { v: 1, files: {}, item: { ...current.envelope.item, saved: deletedSavedWire(wire, now) } };
    });
    this.pageTexts.delete(entry.id);
    await this.deleteFiles(removedFiles);
  }

  /**
   * Saves a page. An address that already has a live page updates that record instead of adding another.
   * `text` is the readable text, or null when only the address is kept.
   */
  async savePage(address: string, title: string, text: string | null, group: string | null, idHex?: string): Promise<SavedPage> {
    if (!isWebAddress(address) || scalarCount(address) > PAGE_ADDRESS_MAX_CHARS) {
      throw new SavedFormError('Enter an address that starts with http:// or https://.');
    }
    const pageTitle = Array.from(title.trim()).slice(0, PAGE_TITLE_MAX_CHARS).join('');
    const keptText = text !== null && utf8Encode(text).byteLength <= PAGE_TEXT_MAX_BYTES && text.trim().length > 0 ? text : null;
    const existing = this.items().find((item): item is SavedPage => item.kind === 'page' && item.address === address);
    const name = pageTitle || address;
    const textFile = keptText === null ? null : await sealFile(utf8Encode(keptText));
    if (textFile) {
      await this.uploadSealed(textFile.descriptor, textFile.storedBytes);
    }
    const files: Record<string, FileDescriptor> = textFile ? { [PAGE_TEXT_FILE]: textFile.descriptor } : {};
    try {
      if (existing) {
        const replaced = existing.files[PAGE_TEXT_FILE];
        const updated = (await this.edit(
          existing,
          (wire, now) =>
            withFields(
              wire,
              // A save that could not read the page keeps the title saved before.
              pageTitle ? { title: pageTitle, hasText: textFile !== null || existing.hasText } : { hasText: textFile !== null || existing.hasText },
              now
            ),
          textFile ? (current) => ({ ...current, ...files }) : undefined
        )) as SavedPage;
        if (textFile && replaced) {
          await this.deleteFiles([replaced]);
        }
        if (keptText !== null) {
          this.pageTexts.set(updated.id, keptText);
        }
        return updated;
      }
      const created = (await this.create(
        'page',
        name,
        group,
        { address, title: pageTitle, readIndex: 0, hasText: textFile !== null },
        {},
        files,
        idHex
      )) as SavedPage;
      if (keptText !== null) {
        this.pageTexts.set(created.id, keptText);
      }
      return created;
    } catch (err) {
      if (textFile) {
        await this.deleteFiles([textFile.descriptor]);
      }
      throw err;
    }
  }

  /**
   * Saves an inbox item sealed with a save marker. A page is the address with the readable text when the sender
   * included it; a note is the text. The record's id is the inbox item's id, so two devices importing the same item
   * write one record. A page already saved under the same address, and a note with the same text, are kept as they are.
   */
  async importSaved(itemIdHex: string, save: 'page' | 'note', text: string, title: string | undefined, pageText: string | null): Promise<void> {
    if (this.find(itemIdHex)) {
      return;
    }
    if (save === 'page') {
      await this.savePage(text.trim(), title ?? '', pageText, null, itemIdHex);
      return;
    }
    const note = truncateUtf8(text, NOTE_MAX_BYTES);
    if (!this.items().some((item) => item.kind === 'note' && item.text === note)) {
      await this.createNote(note, null, itemIdHex);
    }
  }

  async setReadIndex(page: SavedPage, index: number): Promise<void> {
    if (index === page.readIndex) {
      return;
    }
    await this.edit(page, (wire, now) => withField(wire, 'readIndex', index, now));
  }

  /** Saves a file picked on this computer. A file with the same SHA-256 as a live one changes nothing. */
  async saveFile(file: File, group: string | null, onProgress?: UploadReport): Promise<SavedFile> {
    const fileName = Array.from(file.name).slice(0, FILE_NAME_MAX_CHARS).join('') || 'File';
    await this.checkFileSize(file.size);
    const key = uploadKey(file);
    const progress = stagedProgress(onProgress, file.size);
    const sealed = await this.sealOnce(key, file, progress.sealing);
    const sha256 = hexEncode(base64UrlDecode(sealed.descriptor.sha256));
    const duplicate = this.items().find((item): item is SavedFile => item.kind === 'file' && item.sha256 === sha256);
    if (duplicate?.kept) {
      this.sealedUploads.delete(key);
      return duplicate;
    }
    if (duplicate) {
      // The same file is already a file clip: keeping it moves it into Saved instead of uploading it again.
      this.sealedUploads.delete(key);
      return (await this.edit(duplicate, (wire, now) => withField(wire, 'kept', true, now))) as SavedFile;
    }
    const item: PendingItem = { kind: 'file', fileName, type: file.type || 'application/octet-stream', size: file.size, group };
    await this.rememberUpload(sealed.descriptor, file, item);
    await this.sendSealed(key, sealed, progress.sending);
    return (await this.finishUpload(key, item, sealed.descriptor)) as SavedFile;
  }

  async saveVoice(recording: VoiceRecording, group: string | null, onProgress?: UploadReport): Promise<SavedVoice> {
    const size = recording.audio.size;
    await this.checkFileSize(size);
    const key = voiceKey(recording);
    const progress = stagedProgress(onProgress, size);
    const sealed = await this.sealOnce(key, recording.audio, progress.sealing);
    const item: PendingItem = {
      kind: 'voice',
      durationMs: recording.durationMs,
      mime: audioType(recording.audio.type),
      startedAt: recording.startedAt,
      group,
    };
    const home = await this.rememberUpload(sealed.descriptor, recording.audio, item);
    if (home !== null) {
      this.keptVoiceUploads.set(key, { home, idHex: fileIdHex(sealed.descriptor) });
    }
    await this.sendSealed(key, sealed, progress.sending);
    const saved = (await this.finishUpload(key, item, sealed.descriptor)) as SavedVoice;
    this.keptVoiceUploads.delete(key);
    return saved;
  }

  async abandonVoice(recording: VoiceRecording): Promise<void> {
    const key = voiceKey(recording);
    const sealed = this.sealedUploads.get(key);
    const kept = this.keptVoiceUploads.get(key);
    this.sealedUploads.delete(key);
    this.keptVoiceUploads.delete(key);
    const idHex = kept?.idHex ?? (sealed ? fileIdHex(sealed.descriptor) : null);
    if (idHex !== null) {
      await this.dropUpload(idHex, kept?.home);
    }
  }

  async resumeUploads(): Promise<void> {
    const active = this.auth.session();
    if (!active || this.resuming) {
      return;
    }
    this.resuming = true;
    try {
      for (const entry of await loadPendingUploads(active.serverOrigin, active.keys.accountHeader)) {
        await this.finishPending(entry);
      }
    } finally {
      this.resuming = false;
      this.uploadStatus.set(null);
    }
  }

  async markOpened(entry: SavedRecordEntry): Promise<void> {
    if (entry.openedAt === null) {
      await this.stamp(entry, 'openedAt');
    }
  }

  async dismiss(entry: SavedRecordEntry): Promise<void> {
    if (entry.dismissedAt === null) {
      await this.stamp(entry, 'dismissedAt');
    }
  }

  async saveMeeting(meeting: NewMeeting): Promise<SavedMeeting> {
    const transcript = utf8Encode(JSON.stringify({ segments: meeting.segments }));
    if (transcript.byteLength > TRANSCRIPT_MAX_BYTES) {
      throw new SavedFormError('This recording is too long to save as a transcript.');
    }
    const sealed = await sealFile(transcript);
    await this.uploadSealed(sealed.descriptor, sealed.storedBytes);
    try {
      return (await this.create(
        'meeting',
        meeting.name,
        null,
        {
          startedAt: meeting.startedAt,
          endedAt: meeting.endedAt,
          speakers: meeting.speakers.slice(0, MEETING_SPEAKERS_MAX),
          ...this.meetingNoteFields(meeting),
          hasTranscript: true,
        },
        {},
        { [MEETING_TRANSCRIPT_FILE]: sealed.descriptor }
      )) as SavedMeeting;
    } catch (err) {
      await this.deleteFiles([sealed.descriptor]);
      throw err;
    }
  }

  /** Adds written notes to a meeting that is already saved. */
  async setMeetingNotes(meeting: SavedMeeting, notes: MeetingNoteContent): Promise<SavedMeeting> {
    const updated = await this.edit(meeting, (wire, now) => withFields(wire, this.meetingNoteFields(notes), now));
    return updated as SavedMeeting;
  }

  async setTodoDone(meeting: SavedMeeting, todoId: string, done: boolean): Promise<SavedMeeting> {
    const updated = await this.edit(meeting, (wire, now) =>
      withField(
        wire,
        'todos',
        parseTodos(fieldValue(wire, 'todos')).map((todo) => this.todoWire(todo.id === todoId ? { ...todo, done } : todo)),
        now
      )
    );
    return updated as SavedMeeting;
  }

  /** The readable text of a saved page. */
  async loadPageText(page: SavedPage): Promise<string> {
    const cached = this.pageTexts.get(page.id);
    if (cached !== undefined) {
      return cached;
    }
    const descriptor = page.files[PAGE_TEXT_FILE];
    if (!descriptor) {
      return '';
    }
    const text = utf8Decode(await this.downloadSmall(descriptor));
    this.pageTexts.set(page.id, text);
    return text;
  }

  async loadTranscript(meeting: SavedMeeting): Promise<readonly TranscriptSegment[]> {
    const descriptor = meeting.files[MEETING_TRANSCRIPT_FILE];
    if (!descriptor) {
      return [];
    }
    const parsed: unknown = JSON.parse(utf8Decode(await this.downloadSmall(descriptor)));
    const segments = typeof parsed === 'object' && parsed !== null ? (parsed as { segments?: unknown }).segments : undefined;
    if (!Array.isArray(segments)) {
      return [];
    }
    const result: TranscriptSegment[] = [];
    for (const entry of segments) {
      if (typeof entry === 'object' && entry !== null) {
        const segment = entry as Record<string, unknown>;
        if (
          typeof segment['speaker'] === 'string' &&
          typeof segment['text'] === 'string' &&
          typeof segment['start'] === 'number' &&
          typeof segment['end'] === 'number'
        ) {
          result.push({ speaker: segment['speaker'], text: segment['text'], start: segment['start'], end: segment['end'] });
        }
      }
    }
    return result;
  }

  /** Downloads and opens a saved file, four chunks per request, resuming a request that fails. */
  async downloadFile(
    file: Pick<SavedFile | SavedVoice, 'files' | 'mime'>,
    onProgress?: (done: number, total: number) => void,
    signal?: AbortSignal
  ): Promise<Blob> {
    const descriptor = file.files[FILE_CONTENT_FILE];
    const headers = this.auth.authHeaders;
    if (!descriptor || !headers) {
      throw new Error('This file is not on the server.');
    }
    const idHex = hexEncode(base64UrlDecode(descriptor.id));
    return openFileBlob(
      descriptor,
      (start, end, abort) => this.api.getFileRange(headers, idHex, start, end, abort),
      file.mime,
      onProgress,
      signal
    );
  }

  private checkNoteText(text: string): string {
    if (!text.trim()) {
      throw new SavedFormError('Write something first.');
    }
    if (utf8Encode(text).byteLength > NOTE_MAX_BYTES) {
      throw new SavedFormError('A note can hold up to 64 KiB.');
    }
    return text;
  }

  private meetingNoteFields(notes: MeetingNoteContent): Readonly<Record<string, unknown>> {
    return {
      summary: truncateUtf8(notes.summary, MEETING_SUMMARY_MAX_BYTES),
      decisions: notes.decisions
        .slice(0, MEETING_DECISIONS_MAX)
        .map((decision) => Array.from(decision).slice(0, MEETING_DECISION_MAX_CHARS).join('')),
      todos: notes.todos.slice(0, MEETING_TODOS_MAX).map((todo) => this.todoWire(todo)),
    };
  }

  private todoWire(todo: SavedTodo): Record<string, unknown> {
    const text = Array.from(todo.text).slice(0, MEETING_TODO_TEXT_MAX_CHARS).join('');
    const wire: Record<string, unknown> = { id: todo.id, text, done: todo.done };
    if (todo.owner !== null) {
      wire['owner'] = todo.owner;
    }
    if (todo.due !== null) {
      wire['due'] = todo.due;
    }
    return wire;
  }

  private async downloadSmall(descriptor: FileDescriptor): Promise<Uint8Array<ArrayBuffer>> {
    const headers = this.auth.authHeaders;
    if (!headers) {
      throw new Error('Not signed in');
    }
    const stored = await this.api.getFile(headers, hexEncode(base64UrlDecode(descriptor.id)));
    return openFile(stored, descriptor);
  }

  private async uploadSealed(descriptor: FileDescriptor, stored: Uint8Array): Promise<void> {
    const headers = this.auth.authHeaders;
    if (!headers) {
      throw new Error('Not signed in');
    }
    await this.api.putFile(headers, hexEncode(base64UrlDecode(descriptor.id)), stored);
  }

  private async checkFileSize(size: number): Promise<void> {
    const info = await this.api.getInfo();
    if (size + 1 + GCM_TAG_SIZE * fileChunkCount(size) > info.maxFileBytes) {
      throw new SavedFormError(`Your server takes files up to ${Math.floor(info.maxFileBytes / (1024 * 1024))} MB.`);
    }
  }

  private async sealOnce(key: string, source: Blob, onProgress?: (doneBytes: number, totalBytes: number) => void): Promise<SealedFileBlob> {
    const kept = this.sealedUploads.get(key);
    if (kept) {
      return kept;
    }
    const sealed = await sealFileBlob(source, onProgress);
    this.sealedUploads.set(key, sealed);
    return sealed;
  }

  private async sendSealed(key: string, sealed: SealedFileBlob, onProgress?: UploadReport): Promise<void> {
    const headers = this.auth.authHeaders;
    if (!headers) {
      throw new Error('Not signed in');
    }
    try {
      await this.api.putFile(headers, fileIdHex(sealed.descriptor), sealed.blob, onProgress);
    } catch (err) {
      if (!isTransientFailure(err)) {
        this.sealedUploads.delete(key);
        await this.dropUpload(fileIdHex(sealed.descriptor));
      }
      throw err;
    }
  }

  private async finishUpload(key: string, item: PendingItem, descriptor: FileDescriptor): Promise<SavedRecordEntry> {
    try {
      const entry = await this.createFromUpload(item, descriptor);
      this.sealedUploads.delete(key);
      return entry;
    } catch (err) {
      if (!isTransientFailure(err)) {
        this.sealedUploads.delete(key);
        await this.deleteUnclaimedFile(descriptor);
        await this.forgetUpload(fileIdHex(descriptor));
      }
      throw err;
    }
  }

  private createFromUpload(item: PendingItem, descriptor: FileDescriptor): Promise<SavedRecordEntry> {
    const files = { [FILE_CONTENT_FILE]: descriptor };
    const idHex = fileIdHex(descriptor);
    const created =
      item.kind === 'file'
        ? this.create(
            'file',
            item.fileName,
            item.group,
            { kept: true },
            {
              fileName: item.fileName,
              type: item.type,
              size: item.size,
              sha256: hexEncode(base64UrlDecode(descriptor.sha256)),
              origin: 'save',
            },
            files,
            idHex,
            () => null
          )
        : this.create(
            'voice',
            voiceName(item.startedAt),
            item.group,
            {},
            { durationMs: Math.max(0, Math.round(item.durationMs)), mime: item.mime },
            files,
            idHex,
            () => null
          );
    return created.then(async (entry) => {
      await this.forgetUpload(idHex);
      return entry;
    });
  }

  private async finishPending(entry: PendingUpload): Promise<void> {
    const item = readPendingItem(entry.item);
    const descriptor = readDescriptor(entry.descriptor);
    if (item === null || descriptor === null) {
      await this.forgetUpload(entry.fileIdHex);
      return;
    }
    const name = item.kind === 'file' ? item.fileName : voiceName(item.startedAt);
    this.uploadStatus.set(`Finishing ${name}…`);
    try {
      const headers = this.auth.authHeaders;
      if (!headers) {
        throw new Error('Not signed in');
      }
      await this.api.putFileResuming(
        headers,
        entry.fileIdHex,
        storedFileLength(descriptor),
        async (chunk) => (await sealFileBlob(entry.source, undefined, descriptor, chunk)).blob
      );
      await this.createFromUpload(item, descriptor);
    } catch (err) {
      console.warn('Could not finish an unfinished upload.', err);
      if (!isTransientFailure(err)) {
        await this.dropUpload(entry.fileIdHex);
        await this.deleteUnclaimedFile(descriptor);
        this.uploadFailure.set(`${name} could not be added.`);
      }
    }
  }

  private async rememberUpload(descriptor: FileDescriptor, source: Blob, item: PendingItem): Promise<UploadHome | null> {
    const active = this.auth.session();
    if (!active) {
      return null;
    }
    const home: UploadHome = { address: active.serverOrigin, accountId: active.keys.accountHeader };
    try {
      await savePendingUpload(home.address, home.accountId, fileIdHex(descriptor), utf8Encode(JSON.stringify(descriptor)), source, JSON.stringify(item));
      return home;
    } catch (err) {
      console.warn('Could not keep this upload for a restart.', err);
      return null;
    }
  }

  private async forgetUpload(idHex: string, kept?: UploadHome): Promise<void> {
    const active = this.auth.session();
    const home = kept ?? (active ? { address: active.serverOrigin, accountId: active.keys.accountHeader } : null);
    if (home === null) {
      return;
    }
    try {
      await deletePendingUpload(home.address, home.accountId, idHex);
    } catch (err) {
      console.warn('Could not forget a finished upload.', err);
    }
  }

  private async dropUpload(idHex: string, kept?: UploadHome): Promise<void> {
    await this.forgetUpload(idHex, kept);
    const headers = this.auth.authHeaders;
    if (headers) {
      await this.api.cancelUpload(headers, idHex).catch((err: unknown) => {
        console.warn('Could not drop the unfinished upload from the server.', err);
      });
    }
  }

  private async deleteUnclaimedFile(descriptor: FileDescriptor): Promise<void> {
    if (this.find(fileIdHex(descriptor)) === null) {
      await this.deleteFiles([descriptor]);
    }
  }

  private async stamp(entry: SavedRecordEntry, key: 'openedAt' | 'dismissedAt'): Promise<void> {
    const now = Date.now();
    await this.writeEdit(entry, (current) => {
      const wire = savedWire(current.envelope);
      if (wire === null || fieldValue(wire, 'deleted') === true || typeof fieldValue(wire, key) === 'number') {
        return null;
      }
      return { v: 1, files: current.envelope.files, item: { ...current.envelope.item, saved: withField(wire, key, now, now) } };
    });
  }

  private async deleteFiles(descriptors: readonly FileDescriptor[]): Promise<void> {
    const headers = this.auth.authHeaders;
    if (!headers) {
      return;
    }
    for (const descriptor of descriptors) {
      try {
        await this.api.deleteFile(headers, hexEncode(base64UrlDecode(descriptor.id)));
      } catch (err) {
        console.warn('Could not remove a file from the server.', err);
      }
    }
  }

  /**
   * Writes a new item. Its id is random unless `chosenId` is given. When a chosen id already holds a record, as
   * after a save whose reply was lost, `onExisting` decides what to write over it; without it the save fails.
   */
  private async create(
    kind: SavedRecordEntry['kind'],
    name: string,
    group: string | null,
    fields: Readonly<Record<string, unknown>>,
    attributes: Readonly<Record<string, unknown>>,
    files: Record<string, FileDescriptor>,
    chosenId?: string,
    onExisting?: (id: string, current: StoredEnvelope, fresh: RecordEnvelope) => RecordEnvelope | null
  ): Promise<SavedRecordEntry> {
    const active = this.auth.session();
    if (!active) {
      throw new Error('Not signed in');
    }
    const idHex = chosenId ?? hexEncode(randomBytes(16));
    const wire = newSavedWire(
      { kind, name, group, fields, attributes, deviceName: active.sessionName, deviceOrigin: active.sessionName },
      Date.now()
    );
    const envelope: RecordEnvelope = { v: 1, files, item: { saved: wire } };
    const written = await this.writer.modify(SAVED_COLLECTION, idHex, null, (current) =>
      current === null ? envelope : (onExisting?.(idHex, current, envelope) ?? null)
    );
    const created = written && (written.envelope === envelope || onExisting !== undefined) ? this.install(idHex, written) : null;
    if (!created) {
      throw new Error('Could not save this item.');
    }
    return created;
  }

  /**
   * What to write when a new note's id already holds a record: nothing when it already has this text, the text
   * when it has other text, and the new note when the record is deleted or not a note.
   */
  private noteOverExisting(id: string, current: StoredEnvelope, fresh: RecordEnvelope, body: string): RecordEnvelope | null {
    const existing = parseSavedRecord(id, current.position, current.envelope);
    const wire = savedWire(current.envelope);
    if (existing === null || existing.kind !== 'note' || wire === null) {
      return fresh;
    }
    if (existing.text === body) {
      return null;
    }
    const fields = existing.renamed ? { text: body } : { text: body, name: noteNameFromText(body) };
    return { ...current.envelope, item: { ...current.envelope.item, saved: withFields(wire, fields, Date.now()) } };
  }

  /** Changes fields of an item that exists. `files` may replace the item's file table. */
  private async edit(
    entry: SavedRecordEntry,
    patch: (wire: SavedWire, now: number) => SavedWire,
    files?: (current: Record<string, FileDescriptor>) => Record<string, FileDescriptor>
  ): Promise<SavedRecordEntry> {
    const now = Date.now();
    const updated = await this.writeEdit(entry, (current) => {
      const wire = savedWire(current.envelope);
      if (wire === null || fieldValue(wire, 'deleted') === true) {
        return null;
      }
      return {
        v: 1,
        files: files ? files(current.envelope.files) : current.envelope.files,
        item: { ...current.envelope.item, saved: patch(wire, now) },
      };
    });
    if (!updated) {
      throw new Error('This item no longer exists.');
    }
    return updated;
  }

  /** Writes what `build` makes from the current copy. Returns the item as it now reads, or null once it is deleted. */
  private async writeEdit(
    entry: SavedRecordEntry,
    build: (current: StoredEnvelope) => RecordEnvelope | null
  ): Promise<SavedRecordEntry | null> {
    const written = await this.writer.modify(
      SAVED_COLLECTION,
      entry.id,
      toStored(entry),
      (current) => (current === null ? null : build(current)),
      mergeLostSavedWrite
    );
    return written ? this.install(entry.id, written) : null;
  }

  private install(id: string, written: StoredEnvelope): SavedRecordEntry | null {
    this.positions.set(id, written.position);
    const parsed = parseSavedRecord(id, written.position, written.envelope);
    const next = new Map(this.entries());
    if (parsed) {
      next.set(id, parsed);
    } else {
      next.delete(id);
    }
    this.entries.set(next);
    return parsed;
  }
}
