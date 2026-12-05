// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Injectable } from '@angular/core';

export type CopyResult =
  | { readonly ok: true }
  | { readonly ok: false; readonly message: string };

@Injectable({ providedIn: 'root' })
export class ClipboardService {
  async copyText(text: string): Promise<CopyResult> {
    if (typeof navigator === 'undefined' || !navigator.clipboard?.writeText) {
      return { ok: false, message: 'Clipboard access is unavailable. Select the text to copy it manually.' };
    }
    try {
      await navigator.clipboard.writeText(text);
      return { ok: true };
    } catch (err) {
      console.warn('Could not copy text to clipboard.', err);
      return { ok: false, message: 'Could not copy. Select the text to copy it manually.' };
    }
  }

  async copyImage(bytes: Uint8Array<ArrayBuffer>, mime: string): Promise<CopyResult> {
    if (typeof ClipboardItem === 'undefined' || typeof navigator === 'undefined' || !navigator.clipboard?.write) {
      return { ok: false, message: 'This browser cannot copy images directly.' };
    }
    try {
      const blob = new Blob([bytes], { type: mime });
      await navigator.clipboard.write([new ClipboardItem({ [mime]: blob })]);
      return { ok: true };
    } catch (err) {
      console.warn('Could not copy image to clipboard.', err);
      return { ok: false, message: 'Could not copy image to clipboard.' };
    }
  }
}
