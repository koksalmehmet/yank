// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Component, ViewEncapsulation, computed, effect, inject, input, signal, untracked } from '@angular/core';
import { SavedRecordEntry } from '../models/saved.models';
import { ClipStoreService } from '../services/clip-store.service';
import { LibraryAiService } from '../services/library-ai.service';
import { ProviderService } from '../services/provider.service';
import { SavedRecordsService } from '../services/saved-records.service';
import { ModalDialogDirective } from './modal-dialog.directive';

/**
 * Summarise, ask and suggest a group for one saved item through the person's own provider. The item is sent only
 * after they say so for that item, and the choice lasts until they open another one.
 */
@Component({
  selector: 'yank-saved-ai',
  standalone: true,
  imports: [ModalDialogDirective],
  encapsulation: ViewEncapsulation.None,
  host: { class: 'ai-host' },
  template: `
    @if (provider.canChat()) {
      <button type="button" class="btn" [disabled]="busy()" (click)="summarise()">
        {{ busy() === 'summary' ? 'Summarising…' : 'Summarise' }}
      </button>
      @if (summary(); as text) {
        <div class="ai-result" role="region" aria-label="Summary">
          <p class="preview-text">{{ text }}</p>
          <form class="ai-ask" (submit)="submitQuestion($event)">
            <input
              class="text-input"
              type="text"
              aria-label="Ask about this"
              placeholder="Ask about this"
              [disabled]="busy() !== null"
              [value]="question()"
              (input)="onQuestion($event)" />
            <button type="submit" class="btn" [disabled]="busy() !== null || !question().trim()">
              {{ busy() === 'answer' ? 'Asking…' : 'Ask' }}
            </button>
            <button type="button" class="btn" [disabled]="busy() !== null" (click)="suggestGroup()">
              {{ busy() === 'group' ? 'Thinking…' : 'Suggest group' }}
            </button>
          </form>
          @if (answer(); as reply) {
            <p class="preview-text ai-answer">{{ reply }}</p>
          }
          @if (suggestedGroup(); as name) {
            <p class="ai-suggestion">
              <span>{{ name }}</span>
              <button type="button" class="btn compact" [disabled]="busy() !== null" (click)="moveToSuggestion(name)">Move</button>
            </p>
          }
        </div>
      }
      @if (error(); as message) {
        <p class="error-text ai-result" role="alert">{{ message }}</p>
      }
      @if (confirming()) {
        <dialog class="scrim" yankDialog="saved-ai-title" (click)="closeConfirm()" (cancel)="onCancel($event)">
          <section class="sheet" (click)="$event.stopPropagation()">
            <h2 id="saved-ai-title">Send to {{ provider.host() }}?</h2>
            <p class="sheet-note">“{{ name() }}” leaves this browser and goes to {{ provider.host() }}.</p>
            <div class="sheet-actions">
              <button type="button" class="btn" autofocus (click)="closeConfirm()">Cancel</button>
              <button type="button" class="btn primary" (click)="approve()">Send</button>
            </div>
          </section>
        </dialog>
      }
    }
  `,
})
export class SavedAiComponent {
  readonly provider = inject(ProviderService);
  private readonly ai = inject(LibraryAiService);
  private readonly saved = inject(SavedRecordsService);
  private readonly clips = inject(ClipStoreService);

  /** The item, used to name it, to move it and to tell one item from the next. */
  readonly entry = input.required<SavedRecordEntry>();
  /** Reads the item's text when it is about to be sent. */
  readonly loadText = input.required<() => Promise<string>>();

  readonly name = computed(() => this.entry().name);
  readonly confirming = signal(false);
  readonly busy = signal<'summary' | 'answer' | 'group' | null>(null);
  readonly summary = signal<string | null>(null);
  readonly answer = signal<string | null>(null);
  readonly suggestedGroup = signal<string | null>(null);
  readonly question = signal('');
  readonly error = signal<string | null>(null);

  private approvedId: string | null = null;

  constructor() {
    effect(() => {
      const id = this.entry().id;
      untracked(() => {
        if (this.approvedId !== id) {
          this.approvedId = null;
          this.summary.set(null);
          this.answer.set(null);
          this.suggestedGroup.set(null);
          this.question.set('');
          this.error.set(null);
          this.confirming.set(false);
        }
      });
    });
  }

  summarise(): void {
    if (this.approvedId === this.entry().id) {
      void this.runSummary();
    } else {
      this.confirming.set(true);
    }
  }

  approve(): void {
    this.approvedId = this.entry().id;
    this.confirming.set(false);
    void this.runSummary();
  }

  closeConfirm(): void {
    this.confirming.set(false);
  }

  onCancel(event: Event): void {
    event.preventDefault();
    this.closeConfirm();
  }

  onQuestion(event: Event): void {
    this.question.set((event.target as HTMLInputElement).value);
  }

  async submitQuestion(event: Event): Promise<void> {
    event.preventDefault();
    const question = this.question().trim();
    if (question) {
      await this.run('answer', async () => {
        const reply = await this.ai.answer(await this.loadText()(), question);
        return () => this.answer.set(reply);
      });
    }
  }

  async suggestGroup(): Promise<void> {
    await this.run('group', async () => {
      const groups = new Set<string>();
      for (const item of [...this.clips.savedItems(), ...this.saved.library()]) {
        if (item.group) {
          groups.add(item.group);
        }
      }
      const name = await this.ai.suggestGroup(await this.loadText()(), [...groups]);
      return () => this.suggestedGroup.set(name.length > 0 ? name : null);
    });
  }

  async moveToSuggestion(name: string): Promise<void> {
    await this.run('group', async () => {
      await this.saved.setGroup(this.entry(), name);
      return () => this.suggestedGroup.set(null);
    });
  }

  private runSummary(): Promise<void> {
    return this.run('summary', async () => {
      const text = await this.ai.summarise(await this.loadText()());
      return () => this.summary.set(text);
    });
  }

  /** Runs `work`, then shows its result only if the same item is still open. */
  private async run(kind: 'summary' | 'answer' | 'group', work: () => Promise<() => void>): Promise<void> {
    if (this.busy() !== null) {
      return;
    }
    const id = this.entry().id;
    this.busy.set(kind);
    this.error.set(null);
    try {
      const show = await work();
      if (this.entry().id === id) {
        show();
      }
    } catch (err) {
      if (this.entry().id === id) {
        console.warn('The provider could not do that.', err);
        this.error.set(err instanceof Error ? err.message : 'The provider could not do that.');
      }
    } finally {
      this.busy.set(null);
    }
  }
}
