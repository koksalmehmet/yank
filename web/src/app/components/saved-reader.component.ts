// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Component, ElementRef, ViewEncapsulation, computed, effect, inject, input, output, signal, untracked } from '@angular/core';
import { SavedPage, Sentence, splitSentences } from '../models/saved.models';
import { ReadAloudService, languageOfText } from '../services/read-aloud.service';
import { SavedRecordsService } from '../services/saved-records.service';
import { IconComponent } from './icon.component';
import { SavedAiComponent } from './saved-ai.component';
import { SavedMoreComponent } from './saved-more.component';

const WORDS_PER_MINUTE = 230;
/** How long reading waits for the language guess before it starts with the browser's default voice. */
const LANGUAGE_WAIT_MS = 300;

interface Paragraph {
  readonly sentences: readonly { readonly index: number; readonly text: string }[];
}

function paragraphsOf(sentences: readonly Sentence[]): readonly Paragraph[] {
  const paragraphs: { index: number; text: string }[][] = [];
  let current: { index: number; text: string }[] = [];
  sentences.forEach((sentence, index) => {
    current.push({ index, text: sentence.text });
    if (sentence.endsParagraph) {
      paragraphs.push(current);
      current = [];
    }
  });
  if (current.length > 0) {
    paragraphs.push(current);
  }
  return paragraphs.map((sentencesOfParagraph) => ({ sentences: sentencesOfParagraph }));
}

/** A saved page in a clean reader, with read aloud that keeps the place where it stopped. */
@Component({
  selector: 'yank-saved-reader',
  standalone: true,
  imports: [IconComponent, SavedAiComponent, SavedMoreComponent],
  encapsulation: ViewEncapsulation.None,
  template: `
    <div class="preview-head">
      <p class="preview-source">{{ sourceLine() }}</p>
      <h2 tabindex="-1">{{ page().title || page().name }}</h2>
      <div class="actions">
        @if (hasText() && !loading() && readAloud.supported) {
          @if (isReading() && readAloud.state() === 'playing') {
            <button type="button" class="btn primary" (click)="readAloud.pause()">
              <yank-icon name="pause" />
              Pause
            </button>
          } @else if (isReading() && readAloud.state() === 'paused') {
            <button type="button" class="btn primary" (click)="readAloud.resume()">
              <yank-icon name="play" />
              Resume
            </button>
          } @else {
            <button type="button" class="btn primary" [disabled]="starting()" (click)="startReading()">
              <yank-icon name="play" />
              {{ page().readIndex > 0 && page().readIndex < sentences().length ? 'Continue reading' : 'Read aloud' }}
            </button>
          }
          @if (isReading()) {
            <button type="button" class="btn" (click)="readAloud.stop()">
              <yank-icon name="stop" />
              Stop
            </button>
          }
        }
        @if (hasText()) {
          <yank-saved-ai [entry]="page()" [loadText]="loadText" />
        }
        <a class="btn" [href]="page().address" target="_blank" rel="noopener noreferrer">Open original</a>
        <yank-saved-more [entry]="page()" (removed)="removed.emit()" />
      </div>
    </div>

    @if (error() ?? readAloud.error(); as message) {
      <p class="error-text" role="alert">{{ message }}</p>
    }

    @if (loading()) {
      <div class="list-state" role="status">
        <span class="spinner" aria-hidden="true"></span>
        <span>Loading…</span>
      </div>
    } @else if (hasText()) {
      <article class="reader" aria-label="Page text">
        @for (paragraph of paragraphs(); track $index) {
          <p>
            @for (sentence of paragraph.sentences; track sentence.index) {
              <span class="sentence" [class.reading]="isReading() && readAloud.sentenceIndex() === sentence.index" [attr.data-sentence]="sentence.index">{{ sentence.text }} </span>
            }
          </p>
        }
      </article>
    } @else {
      <div class="preview-content">
        <p class="preview-url">{{ page().address }}</p>
      </div>
      <p class="empty-note">Only the address is saved.</p>
    }
  `,
})
export class SavedReaderComponent {
  private readonly saved = inject(SavedRecordsService);
  private readonly host = inject<ElementRef<HTMLElement>>(ElementRef);
  readonly readAloud = inject(ReadAloudService);

  readonly page = input.required<SavedPage>();
  readonly removed = output<void>();

  readonly text = signal('');
  readonly loading = signal(false);
  readonly error = signal<string | null>(null);

  readonly hasText = computed(() => this.page().hasText);
  /** Changes when another page is open or this page's text is replaced, not when only its place in the text moves. */
  private readonly loadKey = computed(() => `${this.page().id}:${this.page().files['text']?.id ?? ''}`);
  readonly sentences = computed(() => splitSentences(this.text()));
  readonly paragraphs = computed(() => paragraphsOf(this.sentences()));
  readonly starting = signal(false);
  readonly isReading = computed(() => this.readAloud.itemId() === this.page().id);
  readonly loadText = (): Promise<string> => this.saved.loadPageText(this.page());

  readonly sourceLine = computed(() => {
    const page = this.page();
    const host = new URL(page.address).hostname.replace(/^www\./, '');
    const saved = new Date(page.createdAt).toLocaleDateString(undefined, { day: 'numeric', month: 'short' });
    const words = this.text().split(/\s+/).filter((word) => word.length > 0).length;
    const reading = words > 0 ? ` · ${Math.max(1, Math.ceil(words / WORDS_PER_MINUTE))} min read` : '';
    return `${host}${reading} · saved ${saved}`;
  });

  constructor() {
    effect(() => {
      this.loadKey();
      untracked(() => void this.load(this.page()));
    });
    effect(() => {
      const index = this.readAloud.sentenceIndex();
      if (this.isReading()) {
        untracked(() =>
          this.host.nativeElement.querySelector(`[data-sentence="${index}"]`)?.scrollIntoView({ block: 'center', behavior: 'smooth' })
        );
      }
    });
  }

  async startReading(): Promise<void> {
    const page = this.page();
    const sentences = this.sentences();
    if (this.starting()) {
      return;
    }
    this.starting.set(true);
    let language: string | null;
    try {
      language = await Promise.race([languageOfText(this.text()), new Promise<null>((resolve) => setTimeout(() => resolve(null), LANGUAGE_WAIT_MS))]);
    } finally {
      this.starting.set(false);
    }
    if (this.page().id !== page.id) {
      return;
    }
    this.readAloud.start({
      itemId: page.id,
      sentences,
      startIndex: page.readIndex,
      language,
      onProgress: async (index) => {
        const current = this.saved.find(page.id);
        if (current && current.kind === 'page') {
          await this.saved.setReadIndex(current, index);
        }
      },
    });
  }

  private async load(page: SavedPage): Promise<void> {
    this.error.set(null);
    if (!page.hasText) {
      this.text.set('');
      return;
    }
    this.loading.set(true);
    try {
      const text = await this.saved.loadPageText(page);
      if (this.page().id === page.id) {
        this.text.set(text);
      }
    } catch (err) {
      console.warn('Could not open the saved page.', err);
      if (this.page().id === page.id) {
        this.error.set('Could not open this page. Try again.');
      }
    } finally {
      this.loading.set(false);
    }
  }
}
