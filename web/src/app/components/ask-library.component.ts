// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Component, ViewEncapsulation, inject, output, signal } from '@angular/core';
import { LibraryAskService, LibraryPick } from '../services/library-ask.service';
import { ProviderService } from '../services/provider.service';
import { ModalDialogDirective } from './modal-dialog.directive';

type AskStage = 'ask' | 'review' | 'answer';

/**
 * Asks a question of the whole of Saved. The best matches are found on this device and listed with the provider's name;
 * they are sent only when the person picks Send for that question, and the next question starts over.
 */
@Component({
  selector: 'yank-ask-library',
  standalone: true,
  imports: [ModalDialogDirective],
  encapsulation: ViewEncapsulation.None,
  template: `
    <dialog class="scrim" yankDialog="ask-library-title" (click)="close()" (cancel)="onCancel($event)">
      <section class="sheet" (click)="$event.stopPropagation()">
        @switch (stage()) {
          @case ('ask') {
            <h2 id="ask-library-title">Ask Saved</h2>
            <form (submit)="find($event)">
              <input
                class="text-input"
                type="text"
                aria-label="Your question"
                placeholder="Your question"
                autofocus
                [disabled]="busy()"
                [value]="question()"
                (input)="onQuestion($event)" />
              <p class="sheet-note">Nothing leaves this browser until you choose Send.</p>
              @if (error(); as message) {
                <p class="error-text sheet-error" role="alert">{{ message }}</p>
              }
              <div class="sheet-actions">
                <button type="button" class="btn" (click)="close()">Cancel</button>
                <button type="submit" class="btn primary" [disabled]="busy() || !question().trim()">{{ busy() ? 'Looking…' : 'Find items' }}</button>
              </div>
            </form>
          }
          @case ('review') {
            <h2 id="ask-library-title">Send to {{ provider.host() }}?</h2>
            <p class="sheet-note">These items leave this browser and go to {{ provider.host() }} with your question. Nothing else is sent.</p>
            <ul class="ask-list">
              @for (pick of picks(); track pick.id) {
                <li>{{ pick.excerpt.title }}</li>
              }
            </ul>
            @if (error(); as message) {
              <p class="error-text sheet-error" role="alert">{{ message }}</p>
            }
            <div class="sheet-actions">
              <button type="button" class="btn" [disabled]="busy()" (click)="back()">Back</button>
              <button type="button" class="btn primary" autofocus [disabled]="busy()" (click)="send()">{{ busy() ? 'Asking…' : 'Send' }}</button>
            </div>
          }
          @case ('answer') {
            <h2 id="ask-library-title">Answer</h2>
            <p class="preview-text ai-answer">{{ answer() }}</p>
            <div class="sheet-actions">
              <button type="button" class="btn" (click)="back()">Ask another</button>
              <button type="button" class="btn primary" autofocus (click)="close()">Done</button>
            </div>
          }
        }
      </section>
    </dialog>
  `,
})
export class AskLibraryComponent {
  readonly provider = inject(ProviderService);
  private readonly library = inject(LibraryAskService);

  readonly closed = output<void>();
  readonly stage = signal<AskStage>('ask');
  readonly question = signal('');
  readonly picks = signal<readonly LibraryPick[]>([]);
  readonly answer = signal('');
  readonly busy = signal(false);
  readonly error = signal<string | null>(null);

  onQuestion(event: Event): void {
    this.question.set((event.target as HTMLInputElement).value);
  }

  onCancel(event: Event): void {
    event.preventDefault();
    this.close();
  }

  close(): void {
    if (!this.busy()) {
      this.closed.emit();
    }
  }

  back(): void {
    this.error.set(null);
    this.answer.set('');
    this.stage.set('ask');
  }

  async find(event: Event): Promise<void> {
    event.preventDefault();
    const question = this.question().trim();
    if (question.length === 0 || this.busy()) {
      return;
    }
    this.busy.set(true);
    this.error.set(null);
    try {
      const picks = await this.library.pick(question);
      if (picks.length === 0) {
        this.error.set('Nothing in Saved matches that.');
      } else {
        this.picks.set(picks);
        this.stage.set('review');
      }
    } catch (err) {
      console.warn('Could not look through Saved.', err);
      this.error.set(err instanceof Error ? err.message : 'Could not look through Saved.');
    } finally {
      this.busy.set(false);
    }
  }

  async send(): Promise<void> {
    if (this.busy()) {
      return;
    }
    this.busy.set(true);
    this.error.set(null);
    try {
      this.answer.set(await this.library.answer(this.question().trim(), this.picks()));
      this.stage.set('answer');
    } catch (err) {
      console.warn('The provider could not answer.', err);
      this.error.set(err instanceof Error ? err.message : 'The provider could not answer.');
    } finally {
      this.busy.set(false);
    }
  }
}
