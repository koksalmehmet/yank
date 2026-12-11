// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import type { FileDescriptor } from '../crypto/protocol';
import { canonicalJsonString, type RecordEnvelope } from './sync.models';

/** The webhook token the "Save from the browser" switch makes. Items sent with it are saved, not imported as clips. */
export const BROWSER_SAVE_TOKEN_NAME = 'Save from the browser';
/** The attachment of such an item that carries a page's readable text. */
export const BROWSER_PAGE_TEXT_ATTACHMENT = 'page.txt';

export const SAVED_COLLECTION = 'saved';
export const NOTICES_COLLECTION = 'notices';
export const SETTINGS_COLLECTION = 'settings';
/** The settings record's id: 16 zero bytes. */
export const SETTINGS_RECORD_ID = '00000000000000000000000000000000';

export const NOTE_MAX_BYTES = 64 * 1024;
export const PAGE_TEXT_MAX_BYTES = 2 * 1024 * 1024;
export const TRANSCRIPT_MAX_BYTES = 8 * 1024 * 1024;
export const PAGE_ADDRESS_MAX_CHARS = 2048;
export const PAGE_TITLE_MAX_CHARS = 256;
export const NOTE_NAME_MAX_CHARS = 80;
export const FILE_NAME_MAX_CHARS = 255;
export const DEVICE_NAME_MAX_BYTES = 64;
export const MEETING_SUMMARY_MAX_BYTES = 64 * 1024;
export const MEETING_DECISIONS_MAX = 200;
export const MEETING_DECISION_MAX_CHARS = 1024;
export const MEETING_TODOS_MAX = 200;
export const MEETING_TODO_TEXT_MAX_CHARS = 1024;
export const MEETING_SPEAKERS_MAX = 16;
export const GROUP_NAME_MAX_CHARS = 64;

export const PAGE_TEXT_FILE = 'text';
export const MEETING_TRANSCRIPT_FILE = 'transcript';
export const FILE_CONTENT_FILE = 'content';
export const MEETING_AUDIO_MIME = 'audio/mp4';
export const VOICE_NAME_PREFIX = 'Voice memo';

/** The item's own fields, as written: `{"saved": {...}}` holds one of these. */
export type SavedWire = Record<string, unknown>;

export interface SavedTodo {
  readonly id: string;
  readonly text: string;
  readonly done: boolean;
  readonly owner: string | null;
  readonly due: number | null;
}

/** A due value below this many is in seconds; the sync formats store milliseconds. */
const DUE_SECONDS_BELOW = 1e11;
const MS_PER_DAY = 24 * 60 * 60 * 1000;
const MS_PER_SECOND = 1000;
const SECONDS_PER_MINUTE = 60;
const CLOCK_SECONDS_DIGITS = 2;
/** A due day this many days after the meeting or sooner is shown as a weekday, later ones as a date. */
const DUE_WEEKDAY_MAX_DAYS = 6;
/** The owner a to-do carries when this person is the speaker. */
const YOU_LABEL = 'You';

function startOfDay(ms: number): number {
  const date = new Date(ms);
  return new Date(date.getFullYear(), date.getMonth(), date.getDate()).getTime();
}

/**
 * The words beside a to-do: who owns it and when it is due, such as "You · Fri", or "You · 19 Dec" when the day is more
 * than six days after the meeting. The owner reads "You" when it is one of this person's own speaker names. Days follow
 * the Gregorian calendar whatever the device's calendar setting.
 */
export function todoDetail(todo: SavedTodo, meetingStartedAt: number, youNames: readonly string[]): string | null {
  let owner = todo.owner;
  if (owner !== null) {
    const lowered = owner.trim().toLowerCase();
    if (lowered === YOU_LABEL.toLowerCase() || youNames.some((name) => name.trim().toLowerCase() === lowered)) {
      owner = YOU_LABEL;
    }
  }
  let due: string | null = null;
  if (todo.due !== null) {
    const dueMs = todo.due < DUE_SECONDS_BELOW ? todo.due * 1000 : todo.due;
    const days = Math.round((startOfDay(dueMs) - startOfDay(meetingStartedAt)) / MS_PER_DAY);
    const style: Intl.DateTimeFormatOptions =
      days >= 0 && days <= DUE_WEEKDAY_MAX_DAYS ? { weekday: 'short' } : { day: 'numeric', month: 'short' };
    due = new Intl.DateTimeFormat(undefined, { ...style, calendar: 'gregory' }).format(new Date(dueMs));
  }
  const parts = [owner, due].filter((part): part is string => part !== null);
  return parts.length === 0 ? null : parts.join(' · ');
}

export function formatClock(ms: number): string {
  const seconds = Math.floor(ms / MS_PER_SECOND);
  const rest = String(seconds % SECONDS_PER_MINUTE).padStart(CLOCK_SECONDS_DIGITS, '0');
  return `${Math.floor(seconds / SECONDS_PER_MINUTE)}:${rest}`;
}

/** The speaker id of this person's own lane in a meeting. */
export const YOUR_SPEAKER_ID = 'S1';

export interface SavedSpeaker {
  readonly id: string;
  readonly name: string;
}

interface SavedCommon {
  readonly id: string;
  readonly position: number;
  readonly createdAt: number;
  readonly name: string;
  readonly keyword: string | null;
  readonly group: string | null;
  readonly deviceName: string | null;
  readonly openedAt: number | null;
  readonly dismissedAt: number | null;
  readonly files: Record<string, FileDescriptor>;
  readonly wire: SavedWire;
  /** The whole stored envelope, so a write carries the keys this client does not know. */
  readonly envelope: RecordEnvelope;
}

export interface SavedNote extends SavedCommon {
  readonly kind: 'note';
  readonly text: string;
  readonly renamed: boolean;
}

export interface SavedPage extends SavedCommon {
  readonly kind: 'page';
  readonly address: string;
  readonly title: string;
  readonly readIndex: number;
  readonly hasText: boolean;
}

export interface SavedMeeting extends SavedCommon {
  readonly kind: 'meeting';
  readonly startedAt: number;
  readonly endedAt: number | null;
  readonly speakers: readonly SavedSpeaker[];
  readonly summary: string;
  readonly decisions: readonly string[];
  readonly todos: readonly SavedTodo[];
  readonly hasTranscript: boolean;
  readonly hasAudio: boolean;
}

export interface SavedFile extends SavedCommon {
  readonly kind: 'file';
  readonly fileName: string;
  readonly mime: string;
  readonly size: number;
  readonly sha256: string;
  readonly kept: boolean;
  readonly origin: string | null;
}

export interface SavedVoice extends SavedCommon {
  readonly kind: 'voice';
  readonly durationMs: number;
  readonly mime: string;
  readonly transcript: string | null;
  readonly hasAudio: boolean;
}

export type SavedRecordEntry = SavedNote | SavedPage | SavedMeeting | SavedFile | SavedVoice;

export interface TranscriptSegment {
  readonly speaker: string;
  readonly start: number;
  readonly end: number;
  readonly text: string;
}

function isObject(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

/** The value of a field object `{value, changedAt}`, or undefined when the field is absent or malformed. */
export function fieldValue(wire: Record<string, unknown>, key: string): unknown {
  const field = wire[key];
  return isObject(field) && 'value' in field ? field['value'] : undefined;
}

function fieldClock(wire: Record<string, unknown>, key: string): number {
  const field = wire[key];
  if (isObject(field) && typeof field['changedAt'] === 'number' && Number.isFinite(field['changedAt'])) {
    return field['changedAt'];
  }
  return 0;
}

function stringField(wire: Record<string, unknown>, key: string): string | null {
  const value = fieldValue(wire, key);
  return typeof value === 'string' ? value : null;
}

function nonEmptyField(wire: Record<string, unknown>, key: string): string | null {
  const value = stringField(wire, key);
  return value !== null && value.length > 0 ? value : null;
}

function boolField(wire: Record<string, unknown>, key: string): boolean | null {
  const value = fieldValue(wire, key);
  return typeof value === 'boolean' ? value : null;
}

function intField(wire: Record<string, unknown>, key: string): number | null {
  const value = fieldValue(wire, key);
  return typeof value === 'number' && Number.isInteger(value) ? value : null;
}

function parseStrings(value: unknown): readonly string[] {
  return Array.isArray(value) ? value.filter((entry): entry is string => typeof entry === 'string') : [];
}

export function parseTodos(value: unknown): readonly SavedTodo[] {
  if (!Array.isArray(value)) {
    return [];
  }
  const todos: SavedTodo[] = [];
  for (const entry of value) {
    if (!isObject(entry) || typeof entry['id'] !== 'string' || typeof entry['text'] !== 'string') {
      continue;
    }
    todos.push({
      id: entry['id'],
      text: entry['text'],
      done: entry['done'] === true,
      owner: typeof entry['owner'] === 'string' && entry['owner'].length > 0 ? entry['owner'] : null,
      due: typeof entry['due'] === 'number' && Number.isInteger(entry['due']) ? entry['due'] : null,
    });
  }
  return todos;
}

function parseSpeakers(value: unknown): readonly SavedSpeaker[] {
  if (!Array.isArray(value)) {
    return [];
  }
  const speakers: SavedSpeaker[] = [];
  for (const entry of value) {
    if (isObject(entry) && typeof entry['id'] === 'string' && typeof entry['name'] === 'string') {
      speakers.push({ id: entry['id'], name: entry['name'] });
    }
  }
  return speakers;
}

/** Whether a stored address is an http or https address a link may open. */
export function isWebAddress(address: string): boolean {
  try {
    const parsed = new URL(address);
    return (parsed.protocol === 'http:' || parsed.protocol === 'https:') && parsed.hostname.length > 0;
  } catch {
    return false;
  }
}

/** A live item of a kind this client shows, or null for a deleted record, an unknown kind or a malformed item. */
export function parseSavedRecord(id: string, position: number, envelope: RecordEnvelope): SavedRecordEntry | null {
  const wire = envelope.item['saved'];
  if (!isObject(wire) || boolField(wire, 'deleted') === true) {
    return null;
  }
  const name = stringField(wire, 'name');
  const createdAt = typeof wire['createdAt'] === 'number' ? wire['createdAt'] : 0;
  if (name === null) {
    return null;
  }
  const deviceName = typeof wire['deviceName'] === 'string' && wire['deviceName'].length > 0 ? wire['deviceName'] : null;
  const common: SavedCommon = {
    id,
    position,
    createdAt,
    name,
    keyword: nonEmptyField(wire, 'keyword'),
    group: nonEmptyField(wire, 'group'),
    deviceName,
    openedAt: intField(wire, 'openedAt'),
    dismissedAt: intField(wire, 'dismissedAt'),
    files: envelope.files ?? {},
    wire,
    envelope,
  };
  switch (wire['kind']) {
    case 'note': {
      const text = stringField(wire, 'text');
      return text === null ? null : { ...common, kind: 'note', text, renamed: boolField(wire, 'renamed') === true };
    }
    case 'page': {
      const address = stringField(wire, 'address');
      if (address === null || !isWebAddress(address)) {
        return null;
      }
      return {
        ...common,
        kind: 'page',
        address,
        title: stringField(wire, 'title') ?? '',
        readIndex: Math.max(0, intField(wire, 'readIndex') ?? 0),
        hasText: boolField(wire, 'hasText') === true && common.files[PAGE_TEXT_FILE] !== undefined,
      };
    }
    case 'meeting': {
      const startedAt = intField(wire, 'startedAt');
      if (startedAt === null) {
        return null;
      }
      return {
        ...common,
        kind: 'meeting',
        startedAt,
        endedAt: intField(wire, 'endedAt'),
        speakers: parseSpeakers(fieldValue(wire, 'speakers')),
        summary: stringField(wire, 'summary') ?? '',
        decisions: parseStrings(fieldValue(wire, 'decisions')),
        todos: parseTodos(fieldValue(wire, 'todos')),
        hasTranscript: boolField(wire, 'hasTranscript') === true && common.files[MEETING_TRANSCRIPT_FILE] !== undefined,
        hasAudio: boolField(wire, 'hasAudio') === true && common.files[FILE_CONTENT_FILE] !== undefined,
      };
    }
    case 'file': {
      const fileName = typeof wire['fileName'] === 'string' ? wire['fileName'] : null;
      const sha256 = typeof wire['sha256'] === 'string' ? wire['sha256'] : null;
      if (fileName === null || sha256 === null) {
        return null;
      }
      return {
        ...common,
        kind: 'file',
        fileName,
        mime: typeof wire['type'] === 'string' && wire['type'].length > 0 ? wire['type'] : 'application/octet-stream',
        size: typeof wire['size'] === 'number' && wire['size'] >= 0 ? wire['size'] : 0,
        sha256,
        kept: boolField(wire, 'kept') === true,
        origin: typeof wire['origin'] === 'string' ? wire['origin'] : null,
      };
    }
    case 'voice': {
      const durationMs = typeof wire['durationMs'] === 'number' && Number.isInteger(wire['durationMs']) ? wire['durationMs'] : null;
      const mime = typeof wire['mime'] === 'string' && wire['mime'].length > 0 ? wire['mime'] : null;
      if (durationMs === null || durationMs < 0 || mime === null) {
        return null;
      }
      return {
        ...common,
        kind: 'voice',
        durationMs,
        mime,
        transcript: nonEmptyField(wire, 'transcript'),
        hasAudio: common.files[FILE_CONTENT_FILE] !== undefined,
      };
    }
    default:
      return null;
  }
}

/** The item with one field set to `value`. Its clock is at least `now` and always later than the one it replaces. */
export function withField(wire: SavedWire, key: string, value: unknown, now: number): SavedWire {
  const previous = wire[key];
  return { ...wire, [key]: { ...(isObject(previous) ? previous : {}), value, changedAt: Math.max(now, fieldClock(wire, key) + 1) } };
}

function isField(value: unknown): value is Record<string, unknown> {
  return isObject(value) && 'value' in value && typeof value['changedAt'] === 'number';
}

function compareUtf8(a: string, b: string): number {
  const encoder = new TextEncoder();
  const left = encoder.encode(a);
  const right = encoder.encode(b);
  const shared = Math.min(left.length, right.length);
  for (let index = 0; index < shared; index++) {
    if (left[index] !== right[index]) {
      return left[index] - right[index];
    }
  }
  return left.length - right.length;
}

function mergedField(key: string, a: Record<string, unknown>, b: Record<string, unknown>): Record<string, unknown> {
  const clockA = fieldClock({ field: a }, 'field');
  const clockB = fieldClock({ field: b }, 'field');
  if (clockA !== clockB) {
    return clockA > clockB ? a : b;
  }
  if (key === 'deleted' && a['value'] !== b['value']) {
    return a['value'] === true ? a : b;
  }
  return compareUtf8(canonicalJsonString(a['value']), canonicalJsonString(b['value'])) >= 0 ? a : b;
}

export function mergeLostSavedWrite(lost: RecordEnvelope, replay: RecordEnvelope, theirs: RecordEnvelope): RecordEnvelope {
  const mine = lost.item['saved'];
  const other = theirs.item['saved'];
  const replayed = replay.item['saved'];
  if (!isObject(mine) || !isObject(other) || !isObject(replayed) || boolField(replayed, 'deleted') === true) {
    return replay;
  }
  const merged: SavedWire = { ...mine };
  for (const [key, theirValue] of Object.entries(other)) {
    const mineValue = mine[key];
    if (isField(mineValue) && isField(theirValue)) {
      merged[key] = mergedField(key, mineValue, theirValue);
    } else if (key === 'createdAt' && typeof mineValue === 'number' && typeof theirValue === 'number') {
      merged[key] = Math.min(mineValue, theirValue);
    } else {
      merged[key] = theirValue;
    }
  }
  return { ...replay, item: { ...replay.item, saved: merged } };
}

/** Sets several fields at once; see `withField`. */
export function withFields(wire: SavedWire, fields: Readonly<Record<string, unknown>>, now: number): SavedWire {
  let next = wire;
  for (const [key, value] of Object.entries(fields)) {
    next = withField(next, key, value, now);
  }
  return next;
}

export interface NewSavedItem {
  readonly kind: SavedRecordEntry['kind'];
  readonly name: string;
  readonly group: string | null;
  /** Fields that carry a clock, by key. */
  readonly fields: Readonly<Record<string, unknown>>;
  /** Plain attributes with no clock, such as a file's size. */
  readonly attributes: Readonly<Record<string, unknown>>;
  readonly deviceName: string;
  readonly deviceOrigin: string;
}

export function newSavedWire(spec: NewSavedItem, now: number): SavedWire {
  const wire: SavedWire = {
    kind: spec.kind,
    createdAt: now,
    deviceOrigin: spec.deviceOrigin,
    deviceName: truncateUtf8(spec.deviceName, DEVICE_NAME_MAX_BYTES),
    ...spec.attributes,
  };
  const fields: Record<string, unknown> = { name: spec.name, deleted: false, ...spec.fields };
  if (spec.group !== null) {
    fields['group'] = spec.group;
  }
  return withFields(wire, fields, now);
}

/** A deleted item: every field keeps its clock, the name becomes empty and every other value null, and `deleted` becomes true. */
export function deletedSavedWire(wire: SavedWire, now: number): SavedWire {
  const next: SavedWire = {};
  for (const [key, value] of Object.entries(wire)) {
    if (isObject(value) && 'value' in value && 'changedAt' in value) {
      next[key] = { ...value, value: key === 'name' ? '' : null };
    } else {
      next[key] = value;
    }
  }
  return withField(next, 'deleted', true, now);
}

/** A note's name while it has not been renamed: its first non-empty line, cut to 80 characters. */
export function noteNameFromText(text: string): string {
  const line = text.split(/\r?\n/).find((part) => part.trim().length > 0)?.trim() ?? '';
  return Array.from(line).slice(0, NOTE_NAME_MAX_CHARS).join('');
}

/** Cuts text to at most `maxBytes` of UTF-8 without splitting a character. */
export function truncateUtf8(text: string, maxBytes: number): string {
  const encoder = new TextEncoder();
  if (encoder.encode(text).byteLength <= maxBytes) {
    return text;
  }
  let result = '';
  let used = 0;
  for (const character of text) {
    const size = encoder.encode(character).byteLength;
    if (used + size > maxBytes) {
      break;
    }
    result += character;
    used += size;
  }
  return result;
}

export interface Sentence {
  readonly text: string;
  /** True when a blank line follows, so a reader starts a new paragraph. */
  readonly endsParagraph: boolean;
}

const SENTENCE_END_MARKS = new Set(['.', '!', '?', '\u2026']);
const CJK_END_MARKS = new Set(['\u3002', '\uff01', '\uff1f']);
const CLOSING_MARKS = new Set(['\u201d', '\u2019', '"', "'", ')', ']', '\u00bb', '\u300d', '\u300f', '\uff09', '\u3011', '\u3015', '\u300b']);
const PARAGRAPH_BREAK = /\n[ \t]*\n\s*/;
const LINE_BREAK = /[ \t]*\n[ \t]*/g;
const WHITESPACE = /\s/;

/** One paragraph's sentences, by the shared rule every platform follows (feature contract "Page text and reading position"). */
function paragraphSentences(paragraph: string): string[] {
  const sentences: string[] = [];
  let start = 0;
  let index = 0;
  while (index < paragraph.length) {
    const mark = paragraph[index];
    if (!SENTENCE_END_MARKS.has(mark) && !CJK_END_MARKS.has(mark)) {
      index += 1;
      continue;
    }
    let end = index;
    let cjk = false;
    while (end < paragraph.length && (SENTENCE_END_MARKS.has(paragraph[end]) || CJK_END_MARKS.has(paragraph[end]))) {
      cjk ||= CJK_END_MARKS.has(paragraph[end]);
      end += 1;
    }
    while (end < paragraph.length && CLOSING_MARKS.has(paragraph[end])) {
      end += 1;
    }
    if (cjk || end === paragraph.length || WHITESPACE.test(paragraph[end])) {
      const sentence = paragraph.slice(start, end).trim();
      if (sentence.length > 0) {
        sentences.push(sentence);
      }
      start = end;
    }
    index = end;
  }
  const rest = paragraph.slice(start).trim();
  if (rest.length > 0) {
    sentences.push(rest);
  }
  return sentences;
}

/** Splits text into the sentences `readIndex` counts. */
export function splitSentences(text: string): readonly Sentence[] {
  const sentences: Sentence[] = [];
  for (const block of text.replace(/\r\n?/g, '\n').split(PARAGRAPH_BREAK)) {
    const parts = paragraphSentences(block.replace(LINE_BREAK, ' ').trim());
    parts.forEach((part, position) => sentences.push({ text: part, endsParagraph: position === parts.length - 1 }));
  }
  return sentences;
}

export type NoticeType = 'keep-awake' | 'meeting' | 'typed-text';

export interface SyncedNotice {
  readonly id: string;
  readonly position: number;
  readonly type: NoticeType;
  readonly from: string;
  readonly to: string | null;
  readonly createdAt: number;
  readonly expires: number;
  readonly title: string | null;
  readonly body: string | null;
  readonly detail: Record<string, unknown> | null;
}

/** A live notice this client understands, 'deleted' for a tombstone, or null for anything else. */
export function parseNotice(id: string, position: number, item: Record<string, unknown>): SyncedNotice | 'deleted' | null {
  if (typeof item['deletedAt'] === 'number') {
    return 'deleted';
  }
  const notice = item['notice'];
  if (!isObject(notice)) {
    return null;
  }
  const type = notice['type'];
  if (type !== 'keep-awake' && type !== 'meeting' && type !== 'typed-text') {
    return null;
  }
  if (typeof notice['from'] !== 'string' || typeof notice['createdAt'] !== 'number' || typeof notice['expires'] !== 'number') {
    return null;
  }
  return {
    id,
    position,
    type,
    from: notice['from'],
    to: typeof notice['to'] === 'string' ? notice['to'] : null,
    createdAt: notice['createdAt'],
    expires: notice['expires'],
    title: typeof notice['title'] === 'string' ? notice['title'] : null,
    body: typeof notice['body'] === 'string' ? notice['body'] : null,
    detail: isObject(notice['detail']) ? notice['detail'] : null,
  };
}

export interface VocabularyTerm {
  readonly term: string;
  readonly soundsLike: readonly string[];
}

export interface WordReplacement {
  readonly from: string;
  readonly to: string;
}

export interface DigestSetting {
  readonly enabled: boolean;
  /** Minutes after midnight in this device's own time zone, 0 to 1439. */
  readonly minutes: number;
}

export const VOCABULARY_MAX = 500;
export const REPLACEMENTS_MAX = 500;
export const TERM_MAX_CHARS = 64;
export const SOUNDS_LIKE_MAX = 8;
export const SOUNDS_LIKE_MIN_CHARS = 2;
export const REPLACEMENT_FROM_MAX_CHARS = 128;
export const REPLACEMENT_TO_MAX_CHARS = 256;
export const DIGEST_DEFAULT: DigestSetting = { enabled: true, minutes: 480 };
export const DIGEST_MAX_MINUTES = 1439;
export const SPEECH_LANGUAGE_AUTO = 'auto';

/** The settings fields this client reads. A value of the wrong type or range reads as absent. */
export interface SyncedSettingsView {
  readonly vocabulary: readonly VocabularyTerm[];
  readonly replacements: readonly WordReplacement[];
  readonly speechLanguage: string;
  readonly digest: DigestSetting;
}

export const DEFAULT_SETTINGS_VIEW: SyncedSettingsView = {
  vocabulary: [],
  replacements: [],
  speechLanguage: SPEECH_LANGUAGE_AUTO,
  digest: DIGEST_DEFAULT,
};

/** The length of a text in characters as the sync format counts them: Unicode scalar values, not UTF-16 units. */
export function scalarCount(text: string): number {
  return Array.from(text).length;
}

function parseVocabulary(value: unknown): readonly VocabularyTerm[] | null {
  if (!Array.isArray(value) || value.length > VOCABULARY_MAX) {
    return null;
  }
  const terms: VocabularyTerm[] = [];
  for (const entry of value) {
    if (!isObject(entry) || typeof entry['term'] !== 'string' || entry['term'].length < 1 || scalarCount(entry['term']) > TERM_MAX_CHARS) {
      return null;
    }
    const soundsLike = Array.isArray(entry['soundsLike'])
      ? entry['soundsLike'].filter(
          (item): item is string =>
            typeof item === 'string' && scalarCount(item) >= SOUNDS_LIKE_MIN_CHARS && scalarCount(item) <= TERM_MAX_CHARS
        )
      : [];
    terms.push({ term: entry['term'], soundsLike: soundsLike.slice(0, SOUNDS_LIKE_MAX) });
  }
  return terms;
}

function parseReplacements(value: unknown): readonly WordReplacement[] | null {
  if (!Array.isArray(value) || value.length > REPLACEMENTS_MAX) {
    return null;
  }
  const replacements: WordReplacement[] = [];
  for (const entry of value) {
    if (
      !isObject(entry) ||
      typeof entry['from'] !== 'string' ||
      typeof entry['to'] !== 'string' ||
      entry['from'].length < 1 ||
      scalarCount(entry['from']) > REPLACEMENT_FROM_MAX_CHARS ||
      scalarCount(entry['to']) > REPLACEMENT_TO_MAX_CHARS
    ) {
      return null;
    }
    replacements.push({ from: entry['from'], to: entry['to'] });
  }
  return replacements;
}

function parseDigest(value: unknown): DigestSetting | null {
  if (!isObject(value) || typeof value['enabled'] !== 'boolean') {
    return null;
  }
  const minutes = value['minutes'];
  if (typeof minutes !== 'number' || !Number.isInteger(minutes) || minutes < 0 || minutes > DIGEST_MAX_MINUTES) {
    return null;
  }
  return { enabled: value['enabled'], minutes };
}

export function parseSettingsView(item: Record<string, unknown>): SyncedSettingsView {
  const language = fieldValue(item, 'speechLanguage');
  return {
    vocabulary: parseVocabulary(fieldValue(item, 'vocabulary')) ?? DEFAULT_SETTINGS_VIEW.vocabulary,
    replacements: parseReplacements(fieldValue(item, 'replacements')) ?? DEFAULT_SETTINGS_VIEW.replacements,
    speechLanguage: typeof language === 'string' && language.length > 0 ? language : SPEECH_LANGUAGE_AUTO,
    digest: parseDigest(fieldValue(item, 'digest')) ?? DIGEST_DEFAULT,
  };
}

/** The record a device writes when it has never chosen the retention: no opinion, largest history limit. */
export function emptySettingsItem(): Record<string, unknown> {
  return { historyLimit: 1000, updatedAt: 0 };
}
