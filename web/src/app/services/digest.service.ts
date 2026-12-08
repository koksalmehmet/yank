// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Injectable, computed, effect, inject, signal } from '@angular/core';
import { SavedMeeting, SavedRecordEntry } from '../models/saved.models';
import { AuthService } from './auth.service';
import { NoticesService } from './notices.service';
import { SavedRecordsService } from './saved-records.service';
import { SettingsSyncService } from './settings-sync.service';

const MS_PER_DAY = 86_400_000;
const MINUTES_PER_HOUR = 60;
const REFRESH_MS = 60_000;
const BACK_LIMIT = 3;
const TODO_MEETING_LIMIT = 3;
const BACK_AFTER_DAYS = [1, 7] as const;
const BACK_STORAGE_PREFIX = 'yank.back.';
const DISMISSED_STORAGE_KEY = 'yank.digest.dismissed';
const YOU = 'you';

export type DigestRowKind = 'finished' | 'stalled' | 'todos' | 'back';

export interface DigestRow {
  readonly key: string;
  readonly kind: DigestRowKind;
  readonly title: string;
  readonly meta: string;
  /** The Saved item this row opens, or null for a row with nothing to open. */
  readonly savedId: string | null;
}

interface BackState {
  readonly count: number;
  readonly day: string;
}

function dayKey(time: number): string {
  const date = new Date(time);
  return `${date.getFullYear()}-${date.getMonth() + 1}-${date.getDate()}`;
}

function clockLabel(time: number): string {
  return new Date(time).toLocaleTimeString(undefined, { hour: '2-digit', minute: '2-digit' });
}

function readBack(id: string): BackState | null {
  try {
    const raw = window.localStorage.getItem(BACK_STORAGE_PREFIX + id);
    if (!raw) {
      return null;
    }
    const parsed = JSON.parse(raw) as Partial<BackState>;
    return typeof parsed.count === 'number' && typeof parsed.day === 'string' ? { count: parsed.count, day: parsed.day } : null;
  } catch {
    return null;
  }
}

function writeBack(id: string, state: BackState): void {
  try {
    window.localStorage.setItem(BACK_STORAGE_PREFIX + id, JSON.stringify(state));
  } catch (err) {
    console.warn('Could not remember which saved items came back.', err);
  }
}

function isYours(owner: string | null): boolean {
  return owner === null || owner.trim().toLowerCase() === YOU;
}

/**
 * The "This morning" card, built here from what has synced: agent runs that ended overnight, meeting to-dos that are
 * yours and still open, and a few saved things to come back to. The "come back" choice uses only this browser's own
 * record of what it has shown; nothing about what you read leaves it.
 */
@Injectable({ providedIn: 'root' })
export class DigestService {
  private readonly auth = inject(AuthService);
  private readonly notices = inject(NoticesService);
  private readonly saved = inject(SavedRecordsService);
  private readonly settings = inject(SettingsSyncService);
  private readonly now = signal(Date.now());
  private readonly dismissedDay = signal(this.storedDismissal());
  private readonly shownToday = signal<ReadonlyMap<string, true>>(new Map());

  /** The card's rows, empty when nothing is due, the time has not come, the card is off or it was dismissed today. */
  readonly rows = computed<readonly DigestRow[]>(() => {
    const setting = this.settings.view().digest;
    const now = this.now();
    const date = new Date(now);
    const minutesNow = date.getHours() * MINUTES_PER_HOUR + date.getMinutes();
    if (!setting.enabled || minutesNow < setting.minutes || this.dismissedDay() === dayKey(now)) {
      return [];
    }
    return [...this.agentRows(), ...this.todoRows(), ...this.backRows(now)];
  });

  constructor() {
    if (typeof window !== 'undefined') {
      setInterval(() => this.now.set(Date.now()), REFRESH_MS);
    }
    effect(() => {
      if (!this.auth.session()) {
        this.shownToday.set(new Map());
      }
    });
  }

  dismissToday(): void {
    const today = dayKey(Date.now());
    this.dismissedDay.set(today);
    try {
      window.localStorage.setItem(DISMISSED_STORAGE_KEY, today);
    } catch (err) {
      console.warn('Could not remember that the "This morning" card was dismissed.', err);
    }
  }

  /** Records that these saved things were shown today, so they come back on a later day and not again today. */
  noteShown(rows: readonly DigestRow[]): void {
    const today = dayKey(Date.now());
    for (const row of rows) {
      const savedId = row.savedId;
      if (row.kind !== 'back' || savedId === null || this.shownToday().has(savedId)) {
        continue;
      }
      const state = readBack(savedId);
      if (state === null || state.day !== today) {
        writeBack(savedId, { count: (state?.count ?? 0) + 1, day: today });
      }
      this.shownToday.update((shown) => new Map(shown).set(savedId, true));
    }
  }

  private storedDismissal(): string {
    try {
      return window.localStorage.getItem(DISMISSED_STORAGE_KEY) ?? '';
    } catch {
      return '';
    }
  }

  private agentRows(): DigestRow[] {
    const rows: DigestRow[] = [];
    for (const notice of this.notices.current()) {
      if (notice.type !== 'keep-awake') {
        continue;
      }
      const state = notice.detail?.['state'];
      const agentName = notice.detail?.['agent'];
      const agent = typeof agentName === 'string' ? agentName : '';
      const endedAtValue = notice.detail?.['endedAt'];
      const endedAt = typeof endedAtValue === 'number' ? endedAtValue : notice.createdAt;
      if (state !== 'finished' && state !== 'stalled' && state !== 'failed') {
        continue;
      }
      const title = notice.title ?? `${agent || 'An agent'} ${state === 'finished' ? 'finished' : state === 'stalled' ? 'stopped answering' : 'failed'}`;
      rows.push({
        key: `agent:${notice.id}`,
        kind: state === 'finished' ? 'finished' : 'stalled',
        title,
        meta: clockLabel(endedAt),
        savedId: null,
      });
    }
    return rows;
  }

  private todoRows(): DigestRow[] {
    const rows: DigestRow[] = [];
    const meetings = this.saved.items().filter((item): item is SavedMeeting => item.kind === 'meeting');
    for (const meeting of meetings) {
      const open = meeting.todos.filter((todo) => !todo.done && isYours(todo.owner)).length;
      if (open > 0) {
        rows.push({
          key: `todos:${meeting.id}`,
          kind: 'todos',
          title: `${open} open ${open === 1 ? 'to-do' : 'to-dos'} for you from ${meeting.name}`,
          meta: new Date(meeting.startedAt).toLocaleDateString(undefined, { weekday: 'short' }),
          savedId: meeting.id,
        });
      }
      if (rows.length >= TODO_MEETING_LIMIT) {
        break;
      }
    }
    return rows;
  }

  private backRows(now: number): DigestRow[] {
    const today = dayKey(now);
    const due: { readonly item: SavedRecordEntry; readonly age: number }[] = [];
    for (const item of this.saved.library()) {
      const readable = (item.kind === 'page' && item.readIndex === 0) || item.kind === 'file';
      if (!readable) {
        continue;
      }
      const state = readBack(item.id);
      const age = (now - item.createdAt) / MS_PER_DAY;
      const showing = state !== null && state.day === today;
      const next = BACK_AFTER_DAYS[state?.count ?? 0];
      if (showing || (next !== undefined && age >= next)) {
        due.push({ item, age });
      }
    }
    return due
      .sort((a, b) => b.age - a.age)
      .slice(0, BACK_LIMIT)
      .map(({ item }) => ({
        key: `back:${item.id}`,
        kind: 'back' as const,
        title: item.name,
        meta: `saved ${new Date(item.createdAt).toLocaleDateString(undefined, { day: 'numeric', month: 'short' })}`,
        savedId: item.id,
      }));
  }
}
