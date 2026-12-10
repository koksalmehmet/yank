// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Injectable, inject } from '@angular/core';
import { SavedMeeting, SavedRecordEntry } from '../models/saved.models';
import { LibraryAiService, LibraryExcerpt } from './library-ai.service';
import { SavedRecordsService } from './saved-records.service';

const MAX_PICKS = 6;
const EXCERPT_CHARS = 3_000;
const MIN_TERM_CHARS = 3;
const NAME_WEIGHT = 5;
const TEXT_LOAD_LIMIT = 60;
const TERM_SEPARATOR = /[\s,.?!;:]+/;

export interface LibraryPick {
  readonly id: string;
  readonly excerpt: LibraryExcerpt;
}

function termsOf(question: string): readonly string[] {
  return [...new Set(question.toLowerCase().split(TERM_SEPARATOR).filter((term) => term.length >= MIN_TERM_CHARS))];
}

function score(terms: readonly string[], text: string, weight: number): number {
  const lower = text.toLowerCase();
  return terms.reduce((sum, term) => (lower.includes(term) ? sum + weight : sum), 0);
}

/**
 * Finds the saved items that best match a question, here in the browser, and sends only those to the provider after
 * the person has seen them listed. The rest of the library stays on this device.
 */
@Injectable({ providedIn: 'root' })
export class LibraryAskService {
  private readonly records = inject(SavedRecordsService);
  private readonly ai = inject(LibraryAiService);

  async pick(question: string): Promise<readonly LibraryPick[]> {
    const terms = termsOf(question);
    const ranked: { readonly entry: SavedRecordEntry; readonly text: string; readonly rank: number }[] = [];
    let loads = 0;
    for (const entry of this.records.library()) {
      if (entry.kind === 'file') {
        continue;
      }
      const needsDownload = entry.kind === 'page' || (entry.kind === 'meeting' && entry.hasTranscript);
      if (needsDownload) {
        loads += 1;
      }
      const text = await this.textOf(entry, needsDownload && loads <= TEXT_LOAD_LIMIT);
      const rank = score(terms, entry.name, NAME_WEIGHT) + score(terms, text, 1);
      if (rank > 0) {
        ranked.push({ entry, text, rank });
      }
    }
    return ranked
      .sort((a, b) => b.rank - a.rank)
      .slice(0, MAX_PICKS)
      .map(({ entry, text }) => ({
        id: entry.id,
        excerpt: { title: entry.name, address: entry.kind === 'page' ? entry.address : null, text: text.slice(0, EXCERPT_CHARS) },
      }));
  }

  answer(question: string, picks: readonly LibraryPick[], signal?: AbortSignal): Promise<string> {
    return this.ai.answerFromLibrary(
      question,
      picks.map((pick) => pick.excerpt),
      signal
    );
  }

  private async textOf(entry: SavedRecordEntry, download: boolean): Promise<string> {
    switch (entry.kind) {
      case 'note':
        return entry.text;
      case 'voice':
        return entry.transcript ?? '';
      case 'page':
        return download ? this.loaded(entry.name, () => this.records.loadPageText(entry)) : '';
      case 'meeting':
        return this.meetingText(entry, download);
      case 'file':
        return '';
    }
  }

  private async meetingText(meeting: SavedMeeting, download: boolean): Promise<string> {
    const parts = [meeting.summary, ...meeting.decisions, ...meeting.todos.map((todo) => todo.text)];
    if (download) {
      const transcript = await this.loaded(meeting.name, async () =>
        (await this.records.loadTranscript(meeting)).map((segment) => `${segment.speaker}: ${segment.text}`).join('\n')
      );
      parts.push(transcript);
    }
    return parts.filter((part) => part.length > 0).join('\n');
  }

  private async loaded(name: string, load: () => Promise<string>): Promise<string> {
    try {
      return await load();
    } catch (err) {
      console.warn(`Could not read "${name}" for the question.`, err);
      return '';
    }
  }
}
