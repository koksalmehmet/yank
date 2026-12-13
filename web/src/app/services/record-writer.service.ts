// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Injectable, inject } from '@angular/core';
import { base64UrlDecode, hexDecode, hexEncode, utf8Decode, utf8Encode } from '../crypto/bytes';
import { openRecord, sealRecord } from '../crypto/protocol';
import { RecordEnvelope, RemoteRecord, canonicalJsonString } from '../models/sync.models';
import { AuthService } from './auth.service';
import { ApiError, SyncApiService } from './sync-api.service';

const WRITE_ATTEMPTS = 3;
const CONFLICT_STATUS = 412;

/** A record as the server holds it: the opened envelope and the position a later write must be based on. */
export interface StoredEnvelope {
  readonly envelope: RecordEnvelope;
  readonly position: number;
}

/** A record the change feed delivered, opened. */
export interface SinkRecord {
  readonly id: string;
  readonly position: number;
  readonly envelope: RecordEnvelope;
}

/** A store that takes the records of one collection beside clips from the change feed. */
export interface CollectionSink {
  readonly collection: string;
  /** False for a record this store already holds at this position or a later one. */
  wantsRecord(id: string, position: number): boolean;
  apply(records: readonly SinkRecord[]): void;
  reset(): void;
}

/**
 * Reads and writes records of the collections beside clips (saved, notices, settings). A write that loses
 * to another device's is built again on top of that device's copy, so no field of theirs is overwritten.
 */
@Injectable({ providedIn: 'root' })
export class RecordWriterService {
  private readonly api = inject(SyncApiService);
  private readonly auth = inject(AuthService);

  /** Opens a record under the signed-in account's keys. Null when it cannot be opened or is not an envelope. */
  async open(record: RemoteRecord): Promise<RecordEnvelope | null> {
    const active = this.auth.session();
    return active ? this.openWith(record, active.keys.accountId, active.keys.dataKeys) : null;
  }

  async openWith(
    record: RemoteRecord,
    accountId: Uint8Array,
    dataKeys: readonly Uint8Array[]
  ): Promise<RecordEnvelope | null> {
    try {
      const plain = await openRecord(
        base64UrlDecode(record.salt),
        base64UrlDecode(record.ciphertext),
        accountId,
        dataKeys,
        record.collection,
        hexDecode(record.id)
      );
      const envelope = JSON.parse(utf8Decode(plain)) as RecordEnvelope;
      if (envelope.v !== 1 || typeof envelope.item !== 'object' || envelope.item === null) {
        return null;
      }
      return envelope;
    } catch {
      return null;
    }
  }

  /** The record as the server holds it now, or null when there is none. */
  async fetch(collection: string, idHex: string): Promise<StoredEnvelope | null> {
    const headers = this.auth.authHeaders;
    if (!headers) {
      throw new Error('Not signed in');
    }
    let record: RemoteRecord;
    try {
      record = await this.api.getRecord(headers, collection, idHex);
    } catch (err) {
      if (err instanceof ApiError && err.status === 404) {
        return null;
      }
      throw err;
    }
    const envelope = await this.open(record);
    if (!envelope) {
      throw new Error('Could not open the current copy of this record.');
    }
    return { envelope, position: record.position };
  }

  /**
   * Writes the envelope `change` builds from the current copy. `change` runs again on the other device's copy when
   * this write loses; it returns null to leave the record alone. A record that does not exist yet is `current: null`.
   * Returns what the server now holds, or the unchanged copy when `change` declined.
   */
  async modify(
    collection: string,
    idHex: string,
    start: StoredEnvelope | null,
    change: (current: StoredEnvelope | null) => RecordEnvelope | null,
    merge?: (lost: RecordEnvelope, replay: RecordEnvelope, theirs: RecordEnvelope) => RecordEnvelope
  ): Promise<StoredEnvelope | null> {
    const active = this.auth.session();
    const headers = this.auth.authHeaders;
    if (!active || !headers) {
      throw new Error('Not signed in');
    }
    const idBytes = hexDecode(idHex);
    let current = start;
    let lost: RecordEnvelope | null = null;
    for (let attempt = 0; attempt < WRITE_ATTEMPTS; attempt++) {
      const replay = change(current);
      if (replay === null) {
        return current;
      }
      const next: RecordEnvelope = merge && lost !== null && current !== null ? merge(lost, replay, current.envelope) : replay;
      const sealed = await sealRecord(
        utf8Encode(canonicalJsonString(next)),
        active.keys.accountId,
        active.keys.dataKey,
        collection,
        idBytes
      );
      try {
        const position = await this.api.putRecord(
          headers,
          collection,
          hexEncode(idBytes),
          sealed.writeSalt,
          sealed.ciphertext,
          current?.position ?? null
        );
        return { envelope: next, position };
      } catch (err) {
        if (!(err instanceof ApiError) || err.status !== CONFLICT_STATUS || !err.conflictRecord) {
          throw err;
        }
        const theirs = await this.openWith(err.conflictRecord, active.keys.accountId, active.keys.dataKeys);
        if (!theirs) {
          throw new Error('Could not open the current copy of this record.');
        }
        lost = next;
        current = { envelope: theirs, position: err.conflictRecord.position };
      }
    }
    throw new Error('Could not write this record after conflict retries.');
  }
}
