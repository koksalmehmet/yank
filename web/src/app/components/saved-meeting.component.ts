// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Component, ViewEncapsulation, computed, effect, inject, input, output, signal, untracked } from '@angular/core';
import { MEETING_AUDIO_MIME, SavedMeeting, SavedTodo, TranscriptSegment, YOUR_SPEAKER_ID, todoDetail } from '../models/saved.models';
import { ClipboardService } from '../services/clipboard.service';
import { SavedRecordsService } from '../services/saved-records.service';
import { writeFailureMessage } from '../services/sync-http';
import { SavedMoreComponent } from './saved-more.component';

const MS_PER_MINUTE = 60_000;
const COPIED_LABEL_MS = 1500;
const REVOKE_DELAY_MS = 60_000;

function clock(ms: number): string {
  const total = Math.max(0, Math.floor(ms / 1000));
  const minutes = Math.floor(total / 60);
  return `${minutes}:${String(total % 60).padStart(2, '0')}`;
}

/** Meeting notes: summary, decisions, to-dos you can tick off, and the transcript on request. */
@Component({
  selector: 'yank-saved-meeting',
  standalone: true,
  imports: [SavedMoreComponent],
  encapsulation: ViewEncapsulation.None,
  template: `
    <div class="preview-head">
      <p class="preview-source">{{ sourceLine() }}</p>
      <h2 tabindex="-1">{{ meeting().name }}</h2>
      <div class="actions">
        <button type="button" class="btn primary" (click)="copyNotes()">{{ copied() ? 'Copied' : 'Copy notes' }}</button>
        @if (meeting().hasTranscript) {
          <button type="button" class="btn" [attr.aria-expanded]="transcriptOpen()" (click)="toggleTranscript()">
            {{ transcriptOpen() ? 'Hide transcript' : 'Show transcript' }}
          </button>
        }
        @if (meeting().hasAudio) {
          <button type="button" class="btn" [disabled]="audioBusy()" (click)="downloadAudio()">
            {{ audioBusy() ? 'Downloading…' : 'Download recording' }}
          </button>
        }
        <yank-saved-more [entry]="meeting()" (removed)="removed.emit()" />
      </div>
    </div>

    @if (error(); as message) {
      <p class="error-text" role="alert">{{ message }}</p>
    }

    <div class="meeting-notes">
      @if (meeting().summary) {
        <h3 class="notes-heading">Summary</h3>
        <p class="preview-text">{{ meeting().summary }}</p>
      }
      @if (meeting().decisions.length > 0) {
        <h3 class="notes-heading">Decisions</h3>
        <ul class="notes-list">
          @for (decision of meeting().decisions; track $index) {
            <li>{{ decision }}</li>
          }
        </ul>
      }
      @if (meeting().todos.length > 0) {
        <h3 class="notes-heading">To-dos</h3>
        <ul class="notes-list todo-list">
          @for (todo of meeting().todos; track todo.id) {
            <li>
              <label class="todo-row">
                <input type="checkbox" [checked]="todo.done" [disabled]="busyTodo() === todo.id" (change)="toggleTodo(todo.id, $event)" />
                <span class="todo-text" [class.done]="todo.done">{{ todo.text }}</span>
                @if (detail(todo); as words) {
                  <span class="clip-meta">{{ words }}</span>
                }
              </label>
            </li>
          }
        </ul>
      }
      @if (transcriptOpen()) {
        <h3 class="notes-heading">Transcript</h3>
        @if (transcriptLoading()) {
          <div class="list-state" role="status">
            <span class="spinner" aria-hidden="true"></span>
            <span>Loading…</span>
          </div>
        } @else {
          <ol class="transcript">
            @for (segment of segments(); track $index) {
              <li>
                <span class="who">{{ speakerName(segment.speaker) }}</span>
                <span class="said">{{ segment.text }}</span>
                <span class="clip-meta">{{ time(segment) }}</span>
              </li>
            }
          </ol>
        }
      }
    </div>
  `,
})
export class SavedMeetingComponent {
  private readonly saved = inject(SavedRecordsService);
  private readonly clipboard = inject(ClipboardService);

  readonly meeting = input.required<SavedMeeting>();
  readonly removed = output<void>();

  readonly transcriptOpen = signal(false);
  readonly transcriptLoading = signal(false);
  readonly segments = signal<readonly TranscriptSegment[]>([]);
  readonly busyTodo = signal<string | null>(null);
  readonly copied = signal(false);
  readonly audioBusy = signal(false);
  readonly error = signal<string | null>(null);

  readonly sourceLine = computed(() => {
    const meeting = this.meeting();
    const day = new Date(meeting.startedAt).toLocaleDateString(undefined, { weekday: 'short', day: 'numeric', month: 'short' });
    const minutes = meeting.endedAt === null ? null : Math.max(1, Math.round((meeting.endedAt - meeting.startedAt) / MS_PER_MINUTE));
    return minutes === null ? `${day} · meeting` : `${day} · meeting · ${minutes} min`;
  });

  /** The names this person's own speaker goes by in the open meeting. */
  private readonly youNames = computed(() => this.meeting().speakers.filter((speaker) => speaker.id === YOUR_SPEAKER_ID).map((speaker) => speaker.name));

  /** The open meeting's id; unlike the meeting itself it does not change when the meeting is updated. */
  private readonly meetingId = computed(() => this.meeting().id);

  constructor() {
    effect(() => {
      this.meetingId();
      untracked(() => {
        this.transcriptOpen.set(false);
        this.transcriptLoading.set(false);
        this.segments.set([]);
        this.error.set(null);
      });
    });
  }

  detail(todo: SavedTodo): string | null {
    return todoDetail(todo, this.meeting().startedAt, this.youNames());
  }

  speakerName(id: string): string {
    return this.meeting().speakers.find((speaker) => speaker.id === id)?.name ?? id;
  }

  time(segment: TranscriptSegment): string {
    return clock(segment.start);
  }

  async toggleTranscript(): Promise<void> {
    if (this.transcriptOpen()) {
      this.transcriptOpen.set(false);
      return;
    }
    this.transcriptOpen.set(true);
    if (this.segments().length > 0) {
      return;
    }
    const meeting = this.meeting();
    this.transcriptLoading.set(true);
    try {
      const segments = await this.saved.loadTranscript(meeting);
      if (this.meeting().id === meeting.id) {
        this.segments.set(segments);
      }
    } catch (err) {
      console.warn('Could not open the transcript.', err);
      if (this.meeting().id === meeting.id) {
        this.error.set('Could not open the transcript. Try again.');
        this.transcriptOpen.set(false);
      }
    } finally {
      if (this.meeting().id === meeting.id) {
        this.transcriptLoading.set(false);
      }
    }
  }

  async downloadAudio(): Promise<void> {
    const meeting = this.meeting();
    this.audioBusy.set(true);
    this.error.set(null);
    try {
      const blob = await this.saved.downloadFile({ files: meeting.files, mime: MEETING_AUDIO_MIME });
      const url = URL.createObjectURL(blob);
      const link = document.createElement('a');
      link.href = url;
      link.download = `${meeting.name}.m4a`;
      link.click();
      setTimeout(() => URL.revokeObjectURL(url), REVOKE_DELAY_MS);
    } catch (err) {
      console.warn('Could not download the recording.', err);
      this.error.set('Could not download the recording. Try again.');
    } finally {
      this.audioBusy.set(false);
    }
  }

  async toggleTodo(todoId: string, event: Event): Promise<void> {
    const box = event.target as HTMLInputElement;
    const done = box.checked;
    this.busyTodo.set(todoId);
    this.error.set(null);
    try {
      await this.saved.setTodoDone(this.meeting(), todoId, done);
    } catch (err) {
      console.warn('Could not change the to-do.', err);
      box.checked = !done;
      this.error.set(writeFailureMessage(err, 'Could not change this to-do. Try again.'));
    } finally {
      this.busyTodo.set(null);
    }
  }

  async copyNotes(): Promise<void> {
    const meeting = this.meeting();
    const wordsOf = (todo: SavedTodo): string => {
      const words = todoDetail(todo, meeting.startedAt, this.youNames());
      return words === null ? '' : ` (${words})`;
    };
    const lines: string[] = [meeting.name];
    if (meeting.summary) {
      lines.push('', 'Summary', meeting.summary);
    }
    if (meeting.decisions.length > 0) {
      lines.push('', 'Decisions', ...meeting.decisions.map((decision) => `- ${decision}`));
    }
    if (meeting.todos.length > 0) {
      lines.push('', 'To-dos', ...meeting.todos.map((todo) => `- [${todo.done ? 'x' : ' '}] ${todo.text}${wordsOf(todo)}`));
    }
    const result = await this.clipboard.copyText(lines.join('\n'));
    if (result.ok) {
      this.copied.set(true);
      setTimeout(() => this.copied.set(false), COPIED_LABEL_MS);
    } else {
      this.error.set(result.message);
    }
  }
}
