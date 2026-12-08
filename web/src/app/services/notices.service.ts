// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Injectable, computed, inject, signal } from '@angular/core';
import { NOTICES_COLLECTION, SyncedNotice, parseNotice } from '../models/saved.models';
import { AuthService } from './auth.service';
import { CollectionSink, RecordWriterService, SinkRecord } from './record-writer.service';

const EXPIRY_SWEEP_MS = 60_000;

/**
 * Short messages between a person's own devices. This browser shows the ones sent to every device and removes
 * expired ones. It never acts on typed text: only a computer types.
 */
@Injectable({ providedIn: 'root' })
export class NoticesService implements CollectionSink {
  readonly collection = NOTICES_COLLECTION;

  private readonly auth = inject(AuthService);
  private readonly writer = inject(RecordWriterService);
  private readonly entries = signal<ReadonlyMap<string, SyncedNotice>>(new Map());
  private readonly now = signal(Date.now());
  private readonly positions = new Map<string, number>();
  private readonly removing = new Set<string>();
  private sweepTimer: ReturnType<typeof setInterval> | null = null;

  /** Unexpired notices addressed to every device, newest first. */
  readonly current = computed<readonly SyncedNotice[]>(() => {
    const now = this.now();
    return [...this.entries().values()]
      .filter((notice) => notice.to === null && notice.type !== 'typed-text' && notice.expires > now)
      .sort((a, b) => b.createdAt - a.createdAt);
  });

  wantsRecord(id: string, position: number): boolean {
    const known = this.positions.get(id);
    return known === undefined || known < position;
  }

  apply(records: readonly SinkRecord[]): void {
    const next = new Map(this.entries());
    for (const record of records) {
      this.positions.set(record.id, record.position);
      const parsed = parseNotice(record.id, record.position, record.envelope.item);
      if (parsed === null || parsed === 'deleted') {
        next.delete(record.id);
      } else {
        next.set(record.id, parsed);
      }
    }
    this.entries.set(next);
    this.startSweeping();
    void this.removeExpired();
  }

  reset(): void {
    if (this.sweepTimer !== null) {
      clearInterval(this.sweepTimer);
      this.sweepTimer = null;
    }
    this.entries.set(new Map());
    this.positions.clear();
    this.removing.clear();
  }

  private startSweeping(): void {
    if (this.sweepTimer !== null) {
      return;
    }
    this.sweepTimer = setInterval(() => {
      this.now.set(Date.now());
      void this.removeExpired();
    }, EXPIRY_SWEEP_MS);
  }

  /** Deletes expired notices for good, as every device does. A notice another device deleted first is already gone. */
  private async removeExpired(): Promise<void> {
    const active = this.auth.session();
    if (!active) {
      return;
    }
    const now = Date.now();
    for (const notice of this.entries().values()) {
      if (notice.expires > now || this.removing.has(notice.id)) {
        continue;
      }
      this.removing.add(notice.id);
      try {
        await this.writer.modify(
          NOTICES_COLLECTION,
          notice.id,
          null,
          (current) => (current && typeof current.envelope.item['deletedAt'] === 'number' ? null : { v: 1, files: {}, item: { deletedAt: now } })
        );
      } catch (err) {
        console.warn('Could not remove an expired notice.', err);
      } finally {
        this.removing.delete(notice.id);
      }
    }
  }
}
