// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Component, ViewEncapsulation, inject } from '@angular/core';
import { Router } from '@angular/router';
import { SavedMeeting } from '../models/saved.models';
import { MeetingRecorderService } from '../services/meeting-recorder.service';

function elapsedLabel(seconds: number): string {
  const minutes = Math.floor(seconds / 60);
  return `${minutes}:${String(seconds % 60).padStart(2, '0')}`;
}

/** The recording sign: on every page for as long as a meeting is being recorded, with the Stop that ends it. */
@Component({
  selector: 'yank-recording-banner',
  standalone: true,
  encapsulation: ViewEncapsulation.None,
  template: `
    @if (meetings.phase() !== 'idle') {
      <div class="recording-bar">
        <span class="recording-dot" aria-hidden="true"></span>
        @switch (meetings.phase()) {
          @case ('recording') {
            <span class="recording-text"><span role="status">Recording</span> · <span aria-hidden="true">{{ elapsed() }}</span></span>
            <button type="button" class="btn primary compact" aria-label="Stop recording" (click)="stop()">Stop</button>
          }
          @case ('writing') {
            <span class="recording-text" role="status">Writing the notes…</span>
          }
          @case ('unsaved') {
            <span class="recording-text error-text" role="alert">{{ meetings.notice() }}</span>
            <button type="button" class="btn primary compact" (click)="retry()">Try again</button>
            <button type="button" class="btn compact" (click)="meetings.discard()">Discard</button>
          }
        }
      </div>
    } @else if (meetings.notice(); as message) {
      <div class="recording-bar">
        <span class="recording-text" role="status">{{ message }}</span>
        <button type="button" class="btn compact" (click)="meetings.notice.set(null)">Dismiss</button>
      </div>
    }
  `,
})
export class RecordingBannerComponent {
  readonly meetings = inject(MeetingRecorderService);
  private readonly router = inject(Router);

  elapsed(): string {
    return elapsedLabel(this.meetings.elapsedSeconds());
  }

  async stop(): Promise<void> {
    await this.openSaved(await this.meetings.finish());
  }

  async retry(): Promise<void> {
    await this.openSaved(await this.meetings.retry());
  }

  private async openSaved(meeting: SavedMeeting | null): Promise<void> {
    if (meeting) {
      await this.router.navigate(['/saved'], { queryParams: { open: meeting.id } });
    }
  }
}
