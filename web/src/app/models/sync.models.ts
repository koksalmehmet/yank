// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { FileDescriptor } from '../crypto/protocol';

export type ClipType = 'text' | 'image';

export interface ClipAnnotationClocks {
  readonly pinnedAt: number;
  readonly bookmarkedAt: number;
  readonly tagsAt: number;
}

export interface ClipSourceWire {
  readonly address?: string;
  readonly changedAt: number;
}

export interface LiveClipWire {
  readonly type: ClipType;
  readonly timestamp: number;
  readonly sourceApp?: string;
  readonly deviceName?: string;
  readonly textContent?: string;
  readonly hasTextFile: boolean;
  readonly hasImageFile: boolean;
  readonly hasRichFile: boolean;
  readonly hasRichContent: boolean;
  readonly isPinned: boolean;
  readonly isBookmarked: boolean;
  readonly tags: readonly string[];
  readonly ocrText?: string;
  readonly isTruncated: boolean;
  readonly originalSizeBytes?: number;
  readonly searchIndex?: string;
  readonly aiTags: readonly string[];
  readonly aiTitle?: string;
  readonly aiEnrichedAt?: number;
  readonly modifiedAt: number;
  readonly deviceOrigin: string;
  readonly annotationClocks?: ClipAnnotationClocks;
  readonly source?: ClipSourceWire;
}

export interface ClipWire {
  readonly deletedAt?: number;
  readonly clip?: LiveClipWire;
}

export interface RecordEnvelope {
  readonly v: 1;
  readonly files: Record<string, FileDescriptor>;
  readonly item: Record<string, unknown>;
}

export type ClipDisplayKind = 'text' | 'link' | 'color' | 'code' | 'image';

export interface ClipEntry {
  readonly id: string;
  readonly position: number;
  readonly deletedAt: number | null;
  readonly type: ClipType;
  readonly displayKind: ClipDisplayKind;
  readonly swatchColor: string | null;
  readonly title: string;
  readonly timestamp: number;
  readonly modifiedAt: number;
  readonly sourceApp: string | null;
  readonly deviceName: string | null;
  readonly deviceOrigin: string;
  readonly textContent: string | null;
  readonly isPinned: boolean;
  readonly isBookmarked: boolean;
  readonly tags: readonly string[];
  readonly ocrText: string | null;
  readonly searchIndex: string | null;
  readonly aiTags: readonly string[];
  readonly originalSizeBytes: number | null;
  readonly sourceAddress: string | null;
  readonly files: Record<string, FileDescriptor>;
  readonly rawEnvelope: RecordEnvelope;
}

export interface RemoteRecord {
  readonly collection: string;
  readonly id: string;
  readonly position: number;
  readonly salt: string;
  readonly ciphertext: string;
}

export interface ChangePage {
  readonly records: readonly RemoteRecord[];
  readonly next: number;
  readonly more: boolean;
  readonly inbox: number;
  readonly libraries?: number;
}

export interface RecordListEntry {
  readonly collection: string;
  readonly id: string;
  readonly position: number;
}

export interface RecordListPage {
  readonly records: readonly RecordListEntry[];
  readonly next: string;
  readonly more: boolean;
}

export interface OidcServerConfig {
  readonly issuer: string;
  readonly clientId: string;
}

export interface ServerInfo {
  readonly versions: readonly number[];
  readonly maxRecordBytes: number;
  readonly maxFileBytes: number;
  readonly maxWaitSeconds: number;
  readonly push: boolean;
  readonly oidc?: OidcServerConfig;
  /** What this server can do, such as `key-rotation`. Missing on a server from before the feature list. */
  readonly features?: readonly string[];
}

export type GrantScope = 'account' | 'session';

export interface DeviceEntry {
  readonly id: string;
  readonly name: string;
  readonly kind: string;
  readonly createdAt: number;
  /** When the device last held a live sign-in; 0 when it has none. */
  readonly lastUsedAt: number;
  /** When the server last heard from the device. It writes this at most once an hour. */
  readonly lastSeenAt: number;
  readonly current: boolean;
  /** SHA-256 of the pairing request that approved this device, in unpadded base64url. */
  readonly requestHash: string | null;
  readonly thumbprint: string | null;
  readonly wrapKey: string | null;
  readonly mac: string | null;
  /** True while the device has not collected the wrap of the latest key. */
  readonly wrapPending: boolean;
}

export interface DeviceList {
  /** How many times the account key has been rotated. */
  readonly epoch: number;
  /** The recovery data, or null while the account has no recovery key of its own. */
  readonly recoveryData: RecoveryData | null;
  /** Unix seconds when the recovery key was last set, or null when the account has none. */
  readonly recoverySetAt: number | null;
  readonly devices: readonly DeviceEntry[];
}

export interface DeviceWrap {
  readonly epoch: number;
  readonly sender: DeviceWrapSender;
  readonly wrapped: string;
}

export interface DeviceWrapSender {
  readonly thumbprint: string;
  readonly wrapKey: string;
  /** The sender's device mac under the data key of each earlier epoch, oldest first. */
  readonly macs: readonly string[];
  readonly name: string;
  readonly kind: 'app' | 'browser';
}

export interface RotationRecovery {
  /** The recovery data's mac under the data key of the new epoch. */
  readonly mac: string;
  readonly blob: string;
}

/** What the server holds so that the recovery key can open the account, in unpadded base64url. */
export interface RecoveryData {
  readonly handle: string;
  readonly key: string;
  readonly sealKey: string;
  readonly mac: string;
}

export interface RotationWrap {
  readonly id: string;
  readonly wrapKey: string;
  readonly mac: string;
  readonly wrapped: string;
}

export interface AccountRotation {
  readonly from: number;
  readonly to: number;
  readonly remove: string;
  readonly authority: string;
  readonly recovery: RotationRecovery;
  readonly sender: DeviceWrapSender;
  readonly wraps: readonly RotationWrap[];
  readonly drop: readonly string[];
}

export interface PasskeySummary {
  readonly id: string;
  readonly credentialId: string;
  readonly userId: string;
  readonly name: string;
  readonly hasPrf: boolean;
  readonly hasWrappedSeed: boolean;
  readonly seedInvalidated: boolean;
  readonly created: number;
  readonly lastUsed?: number;
}

export interface PasskeyListResponse {
  readonly rpId: string;
  readonly userId: string;
  readonly passkeys: readonly PasskeySummary[];
}

export interface PasskeyBeginResponse {
  readonly challengeId: string;
  readonly publicKey: Record<string, unknown>;
}

export interface IssuedGrant {
  readonly accessToken: string;
  readonly refreshToken: string;
  readonly expiresIn: number;
  readonly grantId: string;
}

export type PasskeyLoginFinishResponse =
  | ({
      readonly status: 'ok';
      readonly accountId: string;
      readonly passkeyId: string;
      readonly credentialId: string;
      readonly prfSalt: string;
      readonly wrappedSeed: string;
    } & IssuedGrant)
  | {
      readonly status: 'pairing-required';
      readonly reason: 'no-prf' | 'rotated' | 'unwrapped';
      readonly accountId: string;
      readonly passkeyId: string;
      readonly credentialId: string;
      readonly hasPrf: boolean;
    };

export type InboxTokenKind = 'webhook' | 'agent' | 'email';

export interface InboxToken {
  readonly id: string;
  readonly name: string;
  readonly kind: InboxTokenKind;
  readonly created: number;
  readonly lastUsed?: number;
}

export interface LibraryMember {
  readonly accountId: string;
  readonly joinedAt: number;
  readonly inviteId?: string;
  readonly record?: string;
  readonly tag?: string;
}

interface LibrarySeal {
  readonly enc: string;
  readonly ciphertext: string;
}

export interface LibrarySummary {
  readonly id: string;
  readonly format: number;
  readonly owner: string;
  readonly epoch: number;
  readonly r?: string;
  readonly parentR?: string;
  readonly position: number;
  readonly metaSalt: string;
  readonly metaCiphertext: string;
  readonly members: readonly LibraryMember[];
  readonly keyBox?: LibrarySeal;
  readonly activation?: LibrarySeal;
  readonly rekeyRequired?: boolean;
  readonly closed?: boolean;
  readonly closesAt?: number;
}

export interface LibrarySnippetRecord {
  readonly id: string;
  readonly position: number;
  readonly epoch: number;
  readonly salt: string;
  readonly ciphertext: string;
}

export interface LibraryChangesPage {
  readonly epoch: number;
  readonly r?: string;
  readonly parentR?: string;
  readonly position: number;
  readonly metaSalt: string;
  readonly metaCiphertext: string;
  readonly keyBox?: LibrarySeal;
  readonly activation?: LibrarySeal;
  readonly snippets: readonly LibrarySnippetRecord[];
  readonly next: number;
  readonly more: boolean;
}

export interface LibrarySnippetItem {
  readonly id: string;
  readonly libraryId: string;
  readonly libraryName: string;
  readonly name: string;
  readonly keyword: string | null;
  readonly text: string;
  readonly previewLine: string;
}

export interface LoadedLibrary {
  readonly id: string;
  readonly name: string;
  readonly owner: string;
  readonly epoch: number;
  readonly memberCount: number;
  readonly closed: boolean;
  readonly closesAt: number | null;
  readonly updatesUnverified: boolean;
  readonly snippets: readonly LibrarySnippetItem[];
}

export interface CreatedInboxToken {
  readonly id: string;
  readonly token: string;
}

export interface InboxListItem {
  readonly id: string;
  readonly enc: string;
  readonly ciphertext: string;
  readonly receivedAt: number;
  readonly source?: string;
  readonly kind?: string;
}

export interface InboxPage {
  readonly items: readonly InboxListItem[];
  readonly next: string;
  readonly more: boolean;
}

export interface PublicShareInfo {
  readonly expiresAt: number;
  readonly oneView: boolean;
  readonly ciphertext?: string;
}

export type ShareExpiryChoice = 'one-view' | '1-day' | '7-days';

export function canonicalJsonString(value: unknown): string {
  if (value === null || typeof value !== 'object') {
    return JSON.stringify(value);
  }
  if (Array.isArray(value)) {
    return '[' + value.map((item) => canonicalJsonString(item)).join(',') + ']';
  }
  const obj = value as Record<string, unknown>;
  const keys = Object.keys(obj)
    .filter((key) => obj[key] !== undefined)
    .sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
  return '{' + keys.map((key) => `${JSON.stringify(key)}:${canonicalJsonString(obj[key])}`).join(',') + '}';
}

export function detectCssColor(text: string): string | null {
  const trimmed = text.trim();
  if (!trimmed || trimmed.length > 48 || /\s{2,}|\n/.test(trimmed)) {
    return null;
  }
  if (/^#([0-9a-fA-F]{3}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8})$/.test(trimmed)) {
    return trimmed;
  }
  if (/^rgba?\(\s*\d{1,3}\s*,\s*\d{1,3}\s*,\s*\d{1,3}(\s*,\s*(0|1|0?\.\d+))?\s*\)$/i.test(trimmed)) {
    return trimmed;
  }
  if (/^hsla?\(\s*\d{1,3}\s*,\s*\d{1,3}%\s*,\s*\d{1,3}%(\s*,\s*(0|1|0?\.\d+))?\s*\)$/i.test(trimmed)) {
    return trimmed;
  }
  return null;
}

export function isLinkText(text: string): boolean {
  const trimmed = text.trim();
  if (!trimmed || /\s/.test(trimmed)) {
    return false;
  }
  try {
    const parsed = new URL(trimmed);
    return (parsed.protocol === 'http:' || parsed.protocol === 'https:') && parsed.hostname.length > 0;
  } catch {
    return false;
  }
}

export function looksLikeCode(text: string): boolean {
  if (text.includes('{') && text.includes('}')) {
    return true;
  }
  if (text.includes('```')) {
    return true;
  }
  const signals = [
    'func ',
    'function ',
    'const ',
    'let ',
    'var ',
    'def ',
    'class ',
    'import ',
    '#include',
    '=>',
    '</',
    'println',
    'console.',
    'public ',
    'private ',
    'return ',
    '$ ',
    'sudo ',
    'npm ',
    'git ',
    'curl ',
  ];
  if (signals.some((sig) => text.includes(sig))) {
    return true;
  }
  const lines = text.split('\n');
  const indented = lines.filter((line) => line.startsWith('  ') || line.startsWith('\t'));
  return lines.length >= 3 && indented.length >= 2;
}

export function classifyClip(type: ClipType, text: string | null): { readonly kind: ClipDisplayKind; readonly swatch: string | null } {
  if (type === 'image') {
    return { kind: 'image', swatch: null };
  }
  const value = text ?? '';
  const swatch = detectCssColor(value);
  if (swatch) {
    return { kind: 'color', swatch };
  }
  if (isLinkText(value)) {
    return { kind: 'link', swatch: null };
  }
  if (looksLikeCode(value)) {
    return { kind: 'code', swatch: null };
  }
  return { kind: 'text', swatch: null };
}

export function clipTitle(type: ClipType, text: string | null, ocrText: string | null, sourceApp: string | null): string {
  if (type === 'image') {
    if (ocrText && ocrText.trim().length > 0 && ocrText !== 'No text found in this image.') {
      return firstLine(ocrText, 80);
    }
    return sourceApp ? `Image from ${sourceApp}` : 'Image';
  }
  const value = (text ?? '').trim();
  if (!value) {
    return 'Empty clip';
  }
  return firstLine(value, 120);
}

function firstLine(text: string, limit: number): string {
  const line = text.split(/\r?\n/).find((part) => part.trim().length > 0)?.trim() ?? text.trim();
  return line.length > limit ? line.slice(0, limit - 1) + '…' : line;
}

export type SavedKind = 'text' | 'link';

export interface SavedEntry {
  readonly id: string;
  readonly position: number;
  readonly kind: SavedKind;
  readonly name: string;
  readonly keyword: string | null;
  readonly content: string;
  readonly group: string | null;
}

export const SAVED_TEXT_COLLECTION = 'snippets';
export const SAVED_LINK_COLLECTION = 'quicklinks';

function wireFieldValue(item: Record<string, unknown>, key: string): unknown {
  const field = item[key];
  return typeof field === 'object' && field !== null && 'value' in field ? field.value : undefined;
}

function nonEmptyString(value: unknown): string | null {
  return typeof value === 'string' && value.length > 0 ? value : null;
}

export function parseSavedItem(
  collection: string,
  id: string,
  position: number,
  item: Record<string, unknown>
): SavedEntry | null {
  if (wireFieldValue(item, 'deleted') === true) {
    return null;
  }
  const isLink = collection === SAVED_LINK_COLLECTION;
  const name = nonEmptyString(wireFieldValue(item, 'name'));
  const content = nonEmptyString(wireFieldValue(item, isLink ? 'address' : 'text'));
  if (name === null || content === null) {
    return null;
  }
  return {
    id,
    position,
    kind: isLink ? 'link' : 'text',
    name,
    keyword: nonEmptyString(wireFieldValue(item, 'keyword')),
    content,
    group: nonEmptyString(wireFieldValue(item, 'group')),
  };
}

export function formatCompactAge(timestampMs: number, nowMs = Date.now()): string {
  const seconds = Math.max(0, Math.floor((nowMs - timestampMs) / 1000));
  if (seconds < 60) {
    return 'now';
  }
  if (seconds < 3600) {
    return `${Math.floor(seconds / 60)}m`;
  }
  if (seconds < 86400) {
    return `${Math.floor(seconds / 3600)}h`;
  }
  if (seconds < 604800) {
    return `${Math.floor(seconds / 86400)}d`;
  }
  return `${Math.floor(seconds / 604800)}w`;
}

export function formatRelativeUsed(timestampSec: number, nowMs = Date.now()): string {
  const seconds = Math.max(0, Math.floor(nowMs / 1000 - timestampSec));
  if (seconds < 60) {
    return 'just now';
  }
  if (seconds < 3600) {
    return `${Math.floor(seconds / 60)}m ago`;
  }
  if (seconds < 86400) {
    return `${Math.floor(seconds / 3600)}h ago`;
  }
  const days = Math.floor(seconds / 86400);
  return days === 1 ? '1 day ago' : `${days} days ago`;
}

export function formatShortDate(timestampSec: number): string {
  const date = new Date(timestampSec * 1000);
  const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  return `${date.getDate()} ${months[date.getMonth()]}`;
}

export function formatByteSize(bytes: number): string {
  if (bytes < 1024) {
    return `${bytes} B`;
  }
  if (bytes < 1024 * 1024) {
    return `${Math.round(bytes / 1024)} KB`;
  }
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
}

export function detectImageMime(bytes: Uint8Array): { readonly mime: string; readonly ext: string; readonly label: string } {
  if (bytes.byteLength >= 8 && bytes[0] === 0x89 && bytes[1] === 0x50 && bytes[2] === 0x4e && bytes[3] === 0x47) {
    return { mime: 'image/png', ext: 'png', label: 'PNG image' };
  }
  if (bytes.byteLength >= 3 && bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) {
    return { mime: 'image/jpeg', ext: 'jpg', label: 'JPEG image' };
  }
  if (
    bytes.byteLength >= 12 &&
    bytes[0] === 0x52 &&
    bytes[1] === 0x49 &&
    bytes[2] === 0x46 &&
    bytes[3] === 0x46 &&
    bytes[8] === 0x57 &&
    bytes[9] === 0x45 &&
    bytes[10] === 0x42 &&
    bytes[11] === 0x50
  ) {
    return { mime: 'image/webp', ext: 'webp', label: 'WebP image' };
  }
  if (bytes.byteLength >= 6 && bytes[0] === 0x47 && bytes[1] === 0x49 && bytes[2] === 0x46) {
    return { mime: 'image/gif', ext: 'gif', label: 'GIF image' };
  }
  return { mime: 'image/png', ext: 'png', label: 'Image' };
}

export function detectBrowserName(): string {
  const ua = navigator.userAgent;
  let browser = 'Browser';
  if (ua.includes('Firefox/')) {
    browser = 'Firefox';
  } else if (ua.includes('Edg/')) {
    browser = 'Edge';
  } else if (ua.includes('Chrome/') && !ua.includes('Edg/')) {
    browser = 'Chrome';
  } else if (ua.includes('Safari/') && !ua.includes('Chrome/')) {
    browser = 'Safari';
  }
  let platform = '';
  if (ua.includes('iPhone')) {
    platform = 'iPhone';
  } else if (ua.includes('iPad')) {
    platform = 'iPad';
  } else if (ua.includes('Macintosh') || ua.includes('Mac OS X')) {
    platform = 'Mac';
  } else if (ua.includes('Windows')) {
    platform = 'Windows';
  } else if (ua.includes('Linux')) {
    platform = 'Linux';
  }
  return platform ? `${browser} on ${platform}` : browser;
}
