// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Directive, ElementRef, OnDestroy, afterRenderEffect, inject, input } from '@angular/core';

@Directive({
  selector: 'dialog[yankDialog]',
  host: { '[attr.aria-labelledby]': 'yankDialog()' },
})
export class ModalDialogDirective implements OnDestroy {
  private readonly dialog = inject<ElementRef<HTMLDialogElement>>(ElementRef).nativeElement;
  private opener: HTMLElement | null = null;
  readonly yankDialog = input.required<string>();

  constructor() {
    afterRenderEffect({
      write: () => {
        this.yankDialog();
        if (this.dialog.open) {
          this.dialog.querySelector<HTMLElement>('[autofocus]')?.focus();
          return;
        }
        const active = this.dialog.ownerDocument.activeElement;
        this.opener = active instanceof HTMLElement ? active : null;
        this.dialog.showModal();
      },
    });
  }

  ngOnDestroy(): void {
    this.dialog.close();
    queueMicrotask(() => {
      if (this.opener?.isConnected && this.dialog.ownerDocument.activeElement === this.dialog.ownerDocument.body) {
        this.opener.focus();
      }
    });
  }
}
