// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { base64UrlDecode, base64UrlEncode, concatBytes, frame, u64be, utf8Decode, utf8Encode } from './bytes';
import { sha256, unpadJson, x25519ImportPrivateKey, x25519PublicFromPrivate } from './primitives';
import { hpkeAuthOpen, LIBRARY_FORMAT } from './protocol';

const librarySecretLength = 32;

export interface LibraryCheckpoint {
  readonly epoch: number;
  readonly r: string;
}

export interface ServerLibraryCheckpoint extends LibraryCheckpoint {
  readonly parentR?: string;
}

interface LibraryJoinCheckpoint extends LibraryCheckpoint {
  readonly inviteId: string;
  readonly key: string;
}

export interface LibraryMembership extends LibraryCheckpoint {
  readonly v: typeof LIBRARY_FORMAT;
  readonly name: string;
  readonly owner: string;
  readonly o: string;
  readonly key: string;
  readonly join?: LibraryJoinCheckpoint;
}

export interface LibraryMembershipRecord extends LibraryMembership {
  readonly abandoned?: ReadonlySet<string>;
  readonly pending?: { readonly r: string };
}

interface LibraryRecipient {
  readonly server: string;
  readonly libraryId: Uint8Array;
  readonly accountId: Uint8Array;
  readonly inboxKey: Uint8Array;
}

interface OpenedBox extends LibraryCheckpoint {
  readonly parentR: string;
  readonly key: string;
}

function isObject(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

function isEpoch(value: unknown): value is number {
  return typeof value === 'number' && Number.isSafeInteger(value) && value >= 1;
}

export function isLibraryId(value: unknown): value is string {
  return typeof value === 'string' && /^[0-9a-f]{32}$/.test(value);
}

function secretBytes(value: unknown): Uint8Array<ArrayBuffer> {
  if (typeof value !== 'string') {
    throw new Error('Missing library key or checkpoint bytes');
  }
  const bytes = base64UrlDecode(value);
  if (bytes.byteLength !== librarySecretLength) {
    bytes.fill(0);
    throw new Error('Invalid library key or checkpoint length');
  }
  return bytes;
}

export function parseLibraryMembership(plain: Uint8Array): LibraryMembershipRecord {
  const value: unknown = JSON.parse(utf8Decode(plain));
  if (!isObject(value)) {
    throw new Error('Invalid library membership record');
  }
  const { v, name, owner, epoch, r, o, key, join, abandoned, pending } = value;
  if (v !== LIBRARY_FORMAT || typeof name !== 'string' || !name || !isLibraryId(owner)
    || !isEpoch(epoch) || typeof r !== 'string' || typeof o !== 'string' || typeof key !== 'string') {
    throw new Error('Invalid format 2 library membership record');
  }
  secretBytes(r);
  secretBytes(o);
  secretBytes(key).fill(0);
  const membership: LibraryMembership = { v, name, owner, epoch, r, o, key };
  const record: LibraryMembershipRecord = {
    ...membership, join: parseLibraryJoin(join, membership), abandoned: parseAbandonedRotations(abandoned),
  };
  if (record.join && record.abandoned?.has(record.join.r)) {
    throw new Error('The library join checkpoint was abandoned');
  }
  if (pending === undefined) {
    return record;
  }
  if (!isObject(pending) || typeof pending['r'] !== 'string') {
    throw new Error('Invalid pending library checkpoint');
  }
  secretBytes(pending['r']);
  return { ...record, pending: { r: pending['r'] } };
}

function parseLibraryJoin(value: unknown, membership: LibraryMembership): LibraryJoinCheckpoint | undefined {
  if (value === undefined) {
    return undefined;
  }
  if (!isObject(value)) {
    throw new Error('Invalid library join checkpoint');
  }
  const { inviteId, epoch, r, key } = value;
  if (!isLibraryId(inviteId) || !isEpoch(epoch) || epoch > membership.epoch
    || typeof r !== 'string' || typeof key !== 'string'
    || (epoch === membership.epoch && (r !== membership.r || key !== membership.key))) {
    throw new Error('Invalid library join checkpoint');
  }
  secretBytes(r);
  secretBytes(key).fill(0);
  return { inviteId, epoch, r, key };
}

function parseAbandonedRotations(value: unknown): ReadonlySet<string> | undefined {
  if (value === undefined) {
    return undefined;
  }
  if (!Array.isArray(value)) {
    throw new Error('Invalid abandoned library rotations');
  }
  const abandoned = new Set<string>();
  const rotations: readonly unknown[] = value;
  for (const r of rotations) {
    if (typeof r !== 'string') {
      throw new Error('Invalid abandoned library rotation');
    }
    secretBytes(r);
    abandoned.add(r);
  }
  return abandoned;
}

export function libraryHistoryStart(accepted: LibraryMembership, synced: LibraryMembershipRecord): LibraryMembership {
  const { join } = synced;
  if (!join || join.inviteId === accepted.join?.inviteId || join.epoch < accepted.epoch
    || (accepted.join && join.epoch <= accepted.join.epoch)) {
    return accepted;
  }
  return { ...synced, epoch: join.epoch, r: join.r, key: join.key };
}

export async function libraryGenesis(
  libraryId: Uint8Array, ownerId: Uint8Array, ownerKey: Uint8Array
): Promise<string> {
  return base64UrlEncode(await sha256(frame(utf8Encode('yank-sync/1/library-genesis'), libraryId, ownerId, ownerKey)));
}

export function serverLibraryCheckpoint(
  epoch: number, r: string | undefined, parentR: string | undefined, genesis: string
): ServerLibraryCheckpoint {
  if (!isEpoch(epoch) || (epoch === 1
    ? r !== undefined || parentR !== undefined
    : typeof r !== 'string' || typeof parentR !== 'string')) {
    throw new Error('Invalid server library checkpoint');
  }
  const checkpoint = r ?? genesis;
  secretBytes(checkpoint);
  if (parentR !== undefined) {
    secretBytes(parentR);
  }
  return { epoch, r: checkpoint, parentR };
}

export function sameLibraryCheckpoint(a: LibraryCheckpoint, b: LibraryCheckpoint): boolean {
  return a.epoch === b.epoch && a.r === b.r;
}

export async function verifyLibraryHistory(
  start: LibraryMembership,
  synced: LibraryMembershipRecord,
  target: ServerLibraryCheckpoint,
  history: unknown,
  recipient: LibraryRecipient
): Promise<LibraryMembership> {
  if (target.epoch < start.epoch) {
    throw new Error('Server library checkpoint is older than the accepted checkpoint');
  }
  if (!isObject(history) || !Array.isArray(history['entries'])) {
    throw new Error('Invalid library history');
  }

  const boxes = new Map<string, OpenedBox>();
  const activations = new Set<string>();
  const conflictingKeys = new Set<string>();
  let lastEpoch = 1;
  let openedRecipient: { privateKey: CryptoKey; publicKey: Uint8Array } | undefined;
  const senderKey = secretBytes(start.o);
  let targetError: unknown;
  const entries: readonly unknown[] = history['entries'];
  for (const entry of entries) {
    if (!isObject(entry)) {
      throw new Error('Invalid library history entry');
    }
    const { kind, epoch, r, parentR, enc, ciphertext } = entry;
    if ((kind !== 'box' && kind !== 'activation') || !isEpoch(epoch) || epoch === 1 || epoch < lastEpoch) {
      throw new Error('Invalid library history order');
    }
    lastEpoch = epoch;
    if (typeof r !== 'string' || typeof parentR !== 'string'
      || typeof enc !== 'string' || typeof ciphertext !== 'string') {
      throw new Error('Invalid library history entry');
    }
    openedRecipient ??= {
      privateKey: await x25519ImportPrivateKey(recipient.inboxKey),
      publicKey: await x25519PublicFromPrivate(recipient.inboxKey),
    };
    const rotation = JSON.stringify([epoch, r, parentR]);
    try {
      const label = kind === 'box' ? 'yank-sync/1/library-key' : 'yank-sync/1/library-activate';
      const info = frame(
        utf8Encode(label), utf8Encode(recipient.server), recipient.libraryId, u64be(epoch),
        secretBytes(r), secretBytes(parentR), recipient.accountId
      );
      const opened = await hpkeAuthOpen(
        concatBytes(secretBytes(enc), base64UrlDecode(ciphertext)),
        openedRecipient.privateKey, openedRecipient.publicKey, senderKey, info
      );
      let json: Uint8Array | undefined;
      try {
        if (kind === 'activation') {
          if (opened.byteLength !== 0) {
            throw new Error('Invalid library activation payload');
          }
          activations.add(rotation);
          continue;
        }
        json = unpadJson(opened);
        const body: unknown = JSON.parse(utf8Decode(json));
        if (!isObject(body) || body['v'] !== LIBRARY_FORMAT || body['epoch'] !== epoch
          || typeof body['key'] !== 'string') {
          throw new Error('Invalid library key box payload');
        }
        const key = body['key'];
        secretBytes(key).fill(0);
        const box = boxes.get(rotation);
        if (box && box.key !== key) {
          conflictingKeys.add(rotation);
        }
        boxes.set(rotation, { epoch, r, parentR, key });
      } finally {
        opened.fill(0);
        json?.fill(0);
      }
    } catch (error) {
      if (epoch === target.epoch && r === target.r && parentR === target.parentR) {
        targetError = error;
      }
    }
  }

  const children = new Map<string, string>();
  const epochs = new Map<number, OpenedBox>();
  let accepted = start;
  for (const [rotation, box] of boxes) {
    if (!activations.has(rotation)) {
      continue;
    }
    if (box.epoch === synced.epoch && box.r !== synced.r) {
      throw new Error('Synced library checkpoint conflicts with authenticated history');
    }
    const child = children.get(box.parentR);
    if (child !== undefined && child !== box.r) {
      throw new Error('Library history has a branch');
    }
    const sameEpoch = epochs.get(box.epoch);
    if ((sameEpoch && (sameEpoch.r !== box.r || sameEpoch.parentR !== box.parentR))
      || (box.epoch === start.epoch && (box.r !== start.r || box.key !== start.key))) {
      throw new Error('Library history has an equal-epoch conflict');
    }
    children.set(box.parentR, box.r);
    epochs.set(box.epoch, box);
    if (box.epoch === target.epoch && box.r === target.r && box.parentR !== target.parentR) {
      throw new Error('Library history conflicts with the advertised parent checkpoint');
    }
    if (conflictingKeys.has(rotation) || box.r === box.parentR || synced.abandoned?.has(box.r)) {
      throw new Error('Invalid authenticated library rotation');
    }
    if (box.epoch <= start.epoch) {
      continue;
    }
    if (box.epoch !== accepted.epoch + 1 || box.parentR !== accepted.r) {
      throw new Error('Library history has a gap');
    }
    accepted = { ...start, epoch: box.epoch, r: box.r, key: box.key };
  }
  if (!sameLibraryCheckpoint(accepted, target)) {
    throw new Error('Library history does not activate the advertised checkpoint', { cause: targetError });
  }
  return accepted;
}
