// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Injectable, computed, inject, signal } from '@angular/core';
import {
  DEFAULT_SETTINGS_VIEW,
  DigestSetting,
  SETTINGS_COLLECTION,
  SETTINGS_RECORD_ID,
  SyncedSettingsView,
  VocabularyTerm,
  WordReplacement,
  emptySettingsItem,
  parseSettingsView,
  withField,
} from '../models/saved.models';
import { AuthService } from './auth.service';
import { CollectionSink, RecordWriterService, SinkRecord, StoredEnvelope } from './record-writer.service';

/** The synced settings fields beside the retention choice. Every key this client does not know is written back as it was. */
@Injectable({ providedIn: 'root' })
export class SettingsSyncService implements CollectionSink {
  readonly collection = SETTINGS_COLLECTION;

  private readonly auth = inject(AuthService);
  private readonly writer = inject(RecordWriterService);
  private readonly stored = signal<StoredEnvelope | null>(null);

  readonly view = computed<SyncedSettingsView>(() => {
    const current = this.stored();
    return current ? parseSettingsView(current.envelope.item) : DEFAULT_SETTINGS_VIEW;
  });

  wantsRecord(id: string, position: number): boolean {
    const current = this.stored();
    return id === SETTINGS_RECORD_ID && (current === null || position > current.position);
  }

  apply(records: readonly SinkRecord[]): void {
    for (const record of records) {
      if (record.id === SETTINGS_RECORD_ID && this.wantsRecord(record.id, record.position)) {
        this.stored.set({ envelope: record.envelope, position: record.position });
      }
    }
  }

  reset(): void {
    this.stored.set(null);
  }

  setVocabulary(terms: readonly VocabularyTerm[]): Promise<void> {
    return this.setField(
      'vocabulary',
      terms.map((entry) => (entry.soundsLike.length > 0 ? { term: entry.term, soundsLike: entry.soundsLike } : { term: entry.term }))
    );
  }

  setReplacements(replacements: readonly WordReplacement[]): Promise<void> {
    return this.setField('replacements', replacements);
  }

  setSpeechLanguage(language: string): Promise<void> {
    return this.setField('speechLanguage', language);
  }

  setDigest(digest: DigestSetting): Promise<void> {
    return this.setField('digest', { enabled: digest.enabled, minutes: digest.minutes });
  }

  private async setField(key: string, value: unknown): Promise<void> {
    const active = this.auth.session();
    if (!active) {
      throw new Error('Not signed in');
    }
    const now = Date.now();
    const written = await this.writer.modify(SETTINGS_COLLECTION, SETTINGS_RECORD_ID, this.stored(), (current) => ({
      v: 1,
      files: current?.envelope.files ?? {},
      item: withField(current?.envelope.item ?? emptySettingsItem(), key, value, now),
    }));
    if (written && this.auth.session() === active) {
      this.stored.set(written);
    }
  }
}
