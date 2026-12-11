// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Component, OnDestroy, ViewEncapsulation, computed, effect, inject, input, output, signal, untracked } from '@angular/core';
import { SavedFile } from '../models/saved.models';
import { formatByteSize } from '../models/sync.models';
import { SavedRecordsService } from '../services/saved-records.service';
import { SavedMoreComponent } from './saved-more.component';

const REVOKE_DELAY_MS = 60_000;
const PERCENT = 100;
const PDF_MIME = 'application/pdf';

/** A saved file: its facts and a Download that opens it a few chunks at a time, resuming a request that fails. */
@Component({
  selector: 'yank-saved-file',
  standalone: true,
  imports: [SavedMoreComponent],
  encapsulation: ViewEncapsulation.None,
  template: `
    <div class="preview-head">
      <p class="preview-source">{{ file().group ?? 'Saved' }} · file</p>
      <h2 tabindex="-1">{{ file().name }}</h2>
      <div class="actions">
        @if (isPdf()) {
          <button type="button" class="btn primary" [disabled]="downloading()" (click)="open()">
            {{ downloading() ? 'Opening ' + percent() + '%' : 'Open' }}
          </button>
        }
        <button type="button" class="btn" [class.primary]="!isPdf()" [disabled]="downloading()" (click)="download()">
          {{ downloading() && !isPdf() ? 'Downloading ' + percent() + '%' : 'Download' }}
        </button>
        @if (downloading()) {
          <button type="button" class="btn" (click)="cancel()">Cancel</button>
        }
        <yank-saved-more [entry]="file()" (removed)="removed.emit()" />
      </div>
    </div>

    @if (error(); as message) {
      <p class="error-text" role="alert">{{ message }}</p>
    }

    <dl class="preview-facts">
      <div>
        <dt class="fact-label">Name</dt>
        <dd class="fact-val">{{ file().fileName }}</dd>
      </div>
      <div>
        <dt class="fact-label">Size</dt>
        <dd class="fact-val">{{ size() }}</dd>
      </div>
      <div>
        <dt class="fact-label">Type</dt>
        <dd class="fact-val">{{ file().mime }}</dd>
      </div>
    </dl>
  `,
})
export class SavedFileComponent implements OnDestroy {
  private readonly saved = inject(SavedRecordsService);

  readonly file = input.required<SavedFile>();
  readonly removed = output<void>();

  readonly downloading = signal(false);
  readonly percent = signal(0);
  readonly error = signal<string | null>(null);
  private abort: AbortController | null = null;
  private readonly openedUrls: string[] = [];

  /** The open file's id; unlike the file itself it does not change when the file is renamed or moved. */
  private readonly fileId = computed(() => this.file().id);
  readonly isPdf = computed(() => this.file().mime === PDF_MIME);

  constructor() {
    effect(() => {
      this.fileId();
      untracked(() => {
        this.abort?.abort();
        this.abort = null;
        this.downloading.set(false);
        this.error.set(null);
      });
    });
  }

  ngOnDestroy(): void {
    this.abort?.abort();
    for (const url of this.openedUrls) {
      URL.revokeObjectURL(url);
    }
  }

  size(): string {
    return formatByteSize(this.file().size);
  }

  cancel(): void {
    this.abort?.abort();
  }

  async download(): Promise<void> {
    const file = this.file();
    await this.deliver((blob) => {
      const url = URL.createObjectURL(blob);
      const link = document.createElement('a');
      link.href = url;
      link.download = file.fileName;
      link.click();
      setTimeout(() => URL.revokeObjectURL(url), REVOKE_DELAY_MS);
    });
  }

  async open(): Promise<void> {
    const tab = window.open('', '_blank');
    if (tab === null) {
      await this.download();
      return;
    }
    tab.opener = null;
    await this.deliver(
      (blob) => {
        const url = URL.createObjectURL(blob);
        this.openedUrls.push(url);
        tab.location.href = url;
      },
      () => tab.close()
    );
  }

  private async deliver(show: (blob: Blob) => void, failed?: () => void): Promise<void> {
    if (this.downloading()) {
      failed?.();
      return;
    }
    const file = this.file();
    this.abort = new AbortController();
    const abort = this.abort;
    this.downloading.set(true);
    this.percent.set(0);
    this.error.set(null);
    try {
      const blob = await this.saved.downloadFile(
        file,
        (done, total) => this.percent.set(total === 0 ? PERCENT : Math.floor((done / total) * PERCENT)),
        abort.signal
      );
      if (abort.signal.aborted) {
        failed?.();
        return;
      }
      show(blob);
    } catch (err) {
      failed?.();
      if (!abort.signal.aborted) {
        console.warn('Could not download the file.', err);
        this.error.set('Could not download this file. Try again.');
      }
    } finally {
      if (this.abort === abort) {
        this.abort = null;
        this.downloading.set(false);
      }
    }
  }
}
