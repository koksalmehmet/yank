// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Component, ElementRef, OnDestroy, ViewEncapsulation, computed, effect, inject, input, output, signal, untracked, viewChild } from '@angular/core';
import { SavedNote } from '../models/saved.models';
import { AuthService } from '../services/auth.service';
import { ClipboardService } from '../services/clipboard.service';
import { SavedFormError, SavedRecordsService } from '../services/saved-records.service';
import { SpeechInputService } from '../services/speech-input.service';
import { writeFailureMessage } from '../services/sync-http';
import { IconComponent } from './icon.component';
import { SavedAiComponent } from './saved-ai.component';
import { SavedMoreComponent } from './saved-more.component';

const COPIED_LABEL_MS = 1500;

/** A note: plain text in the pane, saved as a Saved item. With no `note` it is a new one that is saved on its first Save. */
@Component({
  selector: 'yank-saved-note',
  standalone: true,
  imports: [IconComponent, SavedAiComponent, SavedMoreComponent],
  encapsulation: ViewEncapsulation.None,
  template: `
    <div class="preview-head">
      <p class="preview-source">{{ sourceLine() }}</p>
      <h2 tabindex="-1">{{ title() }}</h2>
      <div class="actions">
        <button type="button" class="btn primary" [disabled]="!dirty() || busy()" (click)="save()">
          {{ busy() ? 'Saving…' : 'Save' }}
        </button>
        <button type="button" class="btn" [disabled]="draft().length === 0" (click)="copy()">
          {{ copied() ? 'Copied' : 'Copy' }}
        </button>
        @if (speech.available()) {
          <button
            type="button"
            class="btn"
            [attr.aria-pressed]="speech.state() === 'listening'"
            [disabled]="speech.state() === 'writing' || speech.state() === 'starting'"
            (click)="toggleDictation()">
            <yank-icon [name]="speech.state() === 'listening' ? 'stop' : 'mic'" />
            {{ speech.state() === 'listening' ? 'Stop' : speech.state() === 'writing' ? 'Writing…' : 'Dictate' }}
          </button>
        }
        @if (note(); as current) {
          <yank-saved-ai [entry]="current" [loadText]="loadText" />
          <yank-saved-more [entry]="current" (removed)="removed.emit()" />
        }
      </div>
    </div>

    @if (error() ?? speech.error(); as message) {
      <p class="error-text" role="alert">{{ message }}</p>
    }

    <div class="note-editor">
      <textarea
        #editor
        class="clip-textarea note-text"
        aria-label="Note"
        placeholder="Write a note"
        [value]="draft()"
        (input)="onInput($event)"></textarea>
    </div>

    <div class="mobile-actions">
      <button type="button" class="btn primary" [disabled]="!dirty() || busy()" (click)="save()">Save</button>
    </div>
  `,
})
export class SavedNoteComponent implements OnDestroy {
  private readonly auth = inject(AuthService);
  private readonly saved = inject(SavedRecordsService);
  private readonly clipboard = inject(ClipboardService);
  readonly speech = inject(SpeechInputService);

  readonly note = input<SavedNote | null>(null);
  readonly group = input<string | null>(null);
  /** The id a new note is created with, so its unsaved text has its own key. Not used once `note` is set. */
  readonly draftId = input<string | null>(null);
  readonly created = output<SavedNote>();
  readonly removed = output<void>();

  private readonly editor = viewChild<ElementRef<HTMLTextAreaElement>>('editor');

  readonly draft = signal('');
  readonly busy = signal(false);
  readonly copied = signal(false);
  readonly error = signal<string | null>(null);
  private readonly base = signal('');
  /** `undefined` until the first note arrives, so that one counts as a change too. */
  private baseId: string | null | undefined = undefined;
  private baseNote: SavedNote | null = null;

  readonly dirty = computed(() => this.draft() !== this.base() && this.draft().trim().length > 0);
  readonly loadText = (): Promise<string> => Promise.resolve(this.draft());

  readonly sourceLine = computed(() => {
    const note = this.note();
    return note ? `${note.group ?? 'Saved'} · note` : 'New note';
  });
  readonly title = computed(() => this.note()?.name ?? 'Note');

  constructor() {
    effect(() => {
      const note = this.note();
      const id = note?.id ?? this.draftId();
      untracked(() => {
        const text = note?.text ?? '';
        const changed = id !== this.baseId;
        if (changed) {
          this.leave();
        }
        const kept = changed ? (id === null ? undefined : this.saved.unsavedNotes().get(id)) : undefined;
        if (kept) {
          this.draft.set(kept.text);
          this.error.set(kept.message);
        } else if (changed || this.draft() === this.base()) {
          this.draft.set(text);
          this.error.set(null);
        }
        this.base.set(text);
        this.baseId = id;
        this.baseNote = note;
      });
    });
  }

  ngOnDestroy(): void {
    this.leave();
  }

  onInput(event: Event): void {
    this.draft.set((event.target as HTMLTextAreaElement).value);
  }

  async save(): Promise<void> {
    if (!this.dirty() || this.busy()) {
      return;
    }
    this.busy.set(true);
    this.error.set(null);
    const text = this.draft();
    const id = this.baseId;
    try {
      const current = this.note();
      if (current) {
        await this.saved.updateNoteText(current, text);
        this.saved.clearUnsavedNote(current.id);
        if (this.baseId === id) {
          this.base.set(text);
        }
      } else {
        const created = await this.saved.createNote(text, this.group(), this.draftId() ?? undefined);
        this.saved.clearUnsavedNote(created.id);
        if (this.baseId === id) {
          this.base.set(text);
          this.created.emit(created);
        }
      }
    } catch (err) {
      const message = err instanceof SavedFormError ? err.message : writeFailureMessage(err, 'Could not save this note. Try again.');
      if (!(err instanceof SavedFormError)) {
        console.warn('Could not save the note.', err);
      }
      if (this.baseId === id) {
        this.error.set(message);
      } else if (id !== null && id !== undefined) {
        this.saved.keepUnsavedNote(id, { text, message });
      }
    } finally {
      this.busy.set(false);
    }
  }

  async copy(): Promise<void> {
    const result = await this.clipboard.copyText(this.draft());
    if (result.ok) {
      this.copied.set(true);
      setTimeout(() => this.copied.set(false), COPIED_LABEL_MS);
    } else {
      this.error.set(result.message);
    }
  }

  async toggleDictation(): Promise<void> {
    if (this.speech.state() === 'idle') {
      await this.speech.begin();
      return;
    }
    const noteId = this.baseId;
    const text = await this.speech.finish();
    if (text === null || noteId !== this.baseId) {
      return;
    }
    const area = this.editor()?.nativeElement;
    const current = this.draft();
    const start = area?.selectionStart ?? current.length;
    const end = area?.selectionEnd ?? current.length;
    const spacer = start > 0 && !/\s$/.test(current.slice(0, start)) ? ' ' : '';
    this.draft.set(`${current.slice(0, start)}${spacer}${text}${current.slice(end)}`);
  }

  /** Called as the person leaves this note: stops dictation and saves text typed but not yet saved, keeping it if that fails. */
  private leave(): void {
    void this.speech.cancel();
    if (!this.dirty() || this.busy() || !this.auth.session()) {
      return;
    }
    const key = this.baseId;
    if (key === null || key === undefined) {
      return;
    }
    if (this.baseNote !== null && this.saved.find(key) === null) {
      this.saved.clearUnsavedNote(key);
      return;
    }
    const text = this.draft();
    const write: Promise<unknown> = this.baseNote
      ? this.saved.updateNoteText(this.baseNote, text)
      : this.saved.createNote(text, this.group(), key);
    write.then(
      () => this.saved.clearUnsavedNote(key),
      (err: unknown) => {
        console.warn('Could not save the note when leaving it.', err);
        const message = err instanceof SavedFormError ? err.message : writeFailureMessage(err, 'Could not save this note. Try again.');
        this.saved.keepUnsavedNote(key, { text, message });
      }
    );
  }
}
