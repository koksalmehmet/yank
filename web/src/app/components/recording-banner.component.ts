// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Component, ViewEncapsulation, inject } from '@angular/core';
import { Router } from '@angular/router';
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
      <div class="recording-bar" role="status" aria-live="polite">
        <span class="recording-dot" aria-hidden="true"></span>
        @if (meetings.phase() === 'recording') {
          <span class="recording-text">Recording · {{ elapsed() }}</span>
          <button type="button" class="btn primary compact" (click)="stop()">Stop</button>
        } @else {
          <span class="recording-text">Writing the notes…</span>
        }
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
    const meeting = await this.meetings.finish();
    if (meeting) {
      await this.router.navigate(['/saved'], { queryParams: { open: meeting.id } });
    }
  }
}
