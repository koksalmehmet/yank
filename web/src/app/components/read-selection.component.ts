// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Component, HostListener, ViewEncapsulation, computed, inject, signal } from '@angular/core';
import { ReadAloudService, SELECTION_ITEM_ID } from '../services/read-aloud.service';
import { IconComponent } from './icon.component';

const PREVIEW_SELECTOR = '.preview-pane';

function insidePreview(node: Node | null): boolean {
  const element = node instanceof Element ? node : (node?.parentElement ?? null);
  return (element?.closest(PREVIEW_SELECTOR) ?? null) !== null;
}

function selectedPreviewText(): string {
  const active = document.activeElement;
  if ((active instanceof HTMLTextAreaElement || active instanceof HTMLInputElement) && insidePreview(active)) {
    const start = active.selectionStart ?? 0;
    const end = active.selectionEnd ?? 0;
    return active.value.slice(start, end).trim();
  }
  const selection = window.getSelection();
  if (selection === null || selection.isCollapsed || !insidePreview(selection.anchorNode)) {
    return '';
  }
  return selection.toString().trim();
}

@Component({
  selector: 'yank-read-selection',
  standalone: true,
  imports: [IconComponent],
  encapsulation: ViewEncapsulation.None,
  template: `
    @if (readAloud.supported && (readingSelection() || text())) {
      <div class="read-selection">
        @if (readAloud.error(); as message) {
          <p class="error-text" role="alert">{{ message }}</p>
        }
        @if (readingSelection()) {
          <button type="button" class="btn primary" (mousedown)="$event.preventDefault()" (click)="readAloud.stop()">
            <yank-icon name="stop" />
            Stop reading
          </button>
        } @else {
          <button type="button" class="btn primary" (mousedown)="$event.preventDefault()" (click)="read()">
            <yank-icon name="play" />
            Read selection
          </button>
        }
      </div>
    }
  `,
})
export class ReadSelectionComponent {
  readonly readAloud = inject(ReadAloudService);

  readonly text = signal('');
  readonly readingSelection = computed(() => this.readAloud.itemId() === SELECTION_ITEM_ID);

  @HostListener('document:selectionchange')
  @HostListener('document:select')
  onSelectionChange(): void {
    this.text.set(selectedPreviewText());
  }

  read(): void {
    const text = this.text();
    if (text) {
      void this.readAloud.readSelection(text);
    }
  }
}
