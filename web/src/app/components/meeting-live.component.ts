// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Component, ViewEncapsulation, inject } from '@angular/core';
import { MeetingRecorderService } from '../services/meeting-recorder.service';

const SPEAKER_NAMES: Readonly<Record<string, string>> = { S1: 'You', S2: 'Them' };

/** The transcript as it grows while a meeting is recorded. */
@Component({
  selector: 'yank-meeting-live',
  standalone: true,
  encapsulation: ViewEncapsulation.None,
  template: `
    <div class="preview-head">
      <p class="preview-source">Recording</p>
      <h2 tabindex="-1">Meeting</h2>
    </div>
    @if (meetings.error(); as message) {
      <p class="error-text" role="alert">{{ message }}</p>
    }
    <ol class="transcript" aria-live="polite" aria-label="Transcript so far">
      @for (segment of meetings.segments(); track segment.start + ':' + segment.speaker) {
        <li>
          <span class="who">{{ name(segment.speaker) }}</span>
          <span class="said">{{ segment.text }}</span>
        </li>
      }
    </ol>
  `,
})
export class MeetingLiveComponent {
  readonly meetings = inject(MeetingRecorderService);

  name(id: string): string {
    return SPEAKER_NAMES[id] ?? id;
  }
}
