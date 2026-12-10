// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Component, OnDestroy, ViewEncapsulation, computed, effect, inject, input, output, signal, untracked } from '@angular/core';
import { SavedVoice, formatClock } from '../models/saved.models';
import { SavedRecordsService } from '../services/saved-records.service';
import { SavedMoreComponent } from './saved-more.component';

const REVOKE_DELAY_MS = 60_000;
const PERCENT = 100;

@Component({
  selector: 'yank-saved-voice',
  standalone: true,
  imports: [SavedMoreComponent],
  encapsulation: ViewEncapsulation.None,
  template: `
    <div class="preview-head">
      <p class="preview-source">{{ voice().group ?? 'Saved' }} · voice memo</p>
      <h2 tabindex="-1">{{ voice().name }}</h2>
      <div class="actions">
        @if (canPlay() && audioUrl() === null) {
          <button type="button" class="btn primary" [disabled]="loading()" (click)="load()">
            {{ loading() ? 'Loading ' + percent() + '%' : 'Play' }}
          </button>
        }
        <button type="button" class="btn" [disabled]="loading()" (click)="download()">Download</button>
        @if (loading()) {
          <button type="button" class="btn" (click)="cancel()">Cancel</button>
        }
        <yank-saved-more [entry]="voice()" (removed)="removed.emit()" />
      </div>
    </div>

    @if (error(); as message) {
      <p class="error-text" role="alert">{{ message }}</p>
    }

    @if (audioUrl(); as url) {
      <audio class="voice-player" controls autoplay [src]="url"></audio>
    }

    <dl class="preview-facts">
      <div>
        <dt class="fact-label">Length</dt>
        <dd class="fact-val">{{ length() }}</dd>
      </div>
      <div>
        <dt class="fact-label">Type</dt>
        <dd class="fact-val">{{ voice().mime }}</dd>
      </div>
    </dl>

    @if (voice().transcript; as transcript) {
      <div class="preview-content">
        <p class="notes-heading">Transcript</p>
        <p class="preview-text">{{ transcript }}</p>
      </div>
    }
  `,
})
export class SavedVoiceComponent implements OnDestroy {
  private readonly saved = inject(SavedRecordsService);

  readonly voice = input.required<SavedVoice>();
  readonly removed = output<void>();

  readonly loading = signal(false);
  readonly percent = signal(0);
  readonly error = signal<string | null>(null);
  readonly audioUrl = signal<string | null>(null);
  readonly canPlay = computed(() => document.createElement('audio').canPlayType(this.voice().mime) !== '');
  readonly length = computed(() => formatClock(this.voice().durationMs));

  private abort: AbortController | null = null;
  private readonly voiceId = computed(() => this.voice().id);

  constructor() {
    effect(() => {
      this.voiceId();
      untracked(() => this.reset());
    });
  }

  ngOnDestroy(): void {
    this.reset();
  }

  cancel(): void {
    this.abort?.abort();
  }

  async load(): Promise<void> {
    const blob = await this.fetchAudio();
    if (blob !== null) {
      this.audioUrl.set(URL.createObjectURL(blob));
    }
  }

  async download(): Promise<void> {
    const blob = await this.fetchAudio();
    if (blob === null) {
      return;
    }
    const url = URL.createObjectURL(blob);
    const link = document.createElement('a');
    link.href = url;
    link.download = this.voice().name;
    link.click();
    setTimeout(() => URL.revokeObjectURL(url), REVOKE_DELAY_MS);
  }

  private async fetchAudio(): Promise<Blob | null> {
    if (this.loading()) {
      return null;
    }
    const abort = new AbortController();
    this.abort = abort;
    this.loading.set(true);
    this.percent.set(0);
    this.error.set(null);
    try {
      const blob = await this.saved.downloadFile(
        this.voice(),
        (done, total) => this.percent.set(total === 0 ? PERCENT : Math.floor((done / total) * PERCENT)),
        abort.signal
      );
      return abort.signal.aborted ? null : blob;
    } catch (err) {
      if (!abort.signal.aborted) {
        console.warn('Could not open the voice memo.', err);
        this.error.set('Could not open this voice memo. Try again.');
      }
      return null;
    } finally {
      if (this.abort === abort) {
        this.abort = null;
        this.loading.set(false);
      }
    }
  }

  private reset(): void {
    this.abort?.abort();
    this.abort = null;
    this.loading.set(false);
    this.error.set(null);
    const url = this.audioUrl();
    if (url !== null) {
      URL.revokeObjectURL(url);
      this.audioUrl.set(null);
    }
  }
}
