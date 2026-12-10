// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Component, ViewEncapsulation, effect, inject } from '@angular/core';
import { Router } from '@angular/router';
import { DigestRow, DigestRowKind, DigestService } from '../services/digest.service';
import { IconComponent, IconName } from './icon.component';

const ROW_ICONS: Readonly<Record<DigestRowKind, IconName>> = {
  finished: 'check',
  stalled: 'alert',
  todos: 'people',
  back: 'link',
  related: 'link',
};

/** The "This morning" card at the top of Recent: agent runs that ended, your open to-dos and saved things to come back to. */
@Component({
  selector: 'yank-digest-card',
  standalone: true,
  imports: [IconComponent],
  encapsulation: ViewEncapsulation.None,
  template: `
    @if (digest.rows().length > 0) {
      <section class="digest" aria-label="This morning">
        <div class="digest-head">
          <h2 class="section-label">This morning</h2>
          <button type="button" class="link-btn" (click)="digest.dismissToday()">Dismiss</button>
        </div>
        @for (row of digest.rows(); track row.key) {
          <div class="clip-line">
            @if (row.savedId !== null) {
              <button type="button" class="clip-row" (click)="open(row)">
                <span class="clip-glyph"><yank-icon [name]="icon(row)" /></span>
                <span class="clip-title">{{ row.title }}</span>
                <span class="clip-meta">{{ row.meta }}</span>
              </button>
              @if (row.kind === 'back' || row.kind === 'related') {
                <button type="button" class="link-btn" [attr.aria-label]="'Stop bringing back ' + row.title" (click)="stop(row)">Stop</button>
              }
            } @else {
              <div class="clip-row static">
                <span class="clip-glyph"><yank-icon [name]="icon(row)" /></span>
                <span class="clip-title">{{ row.title }}</span>
                <span class="clip-meta">{{ row.meta }}</span>
              </div>
            }
          </div>
        }
      </section>
    }
  `,
})
export class DigestCardComponent {
  readonly digest = inject(DigestService);
  private readonly router = inject(Router);

  constructor() {
    effect(() => this.digest.noteShown(this.digest.rows()));
  }

  icon(row: DigestRow): IconName {
    return ROW_ICONS[row.kind];
  }

  stop(row: DigestRow): void {
    this.digest.stopBringingBack(row).catch((err: unknown) => {
      console.warn('Could not stop bringing this item back.', err);
    });
  }

  open(row: DigestRow): void {
    if (row.savedId !== null) {
      void this.router.navigate(['/saved'], { queryParams: { open: row.savedId } });
    }
  }
}
