// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Component, ViewEncapsulation, computed, input } from '@angular/core';
import { QrCode } from '../qr/qr-code';

const QUIET_ZONE_MODULES = 4;
const QR_PIXELS = 150;

/** A QR code drawn as one path, with the quiet zone around it. */
@Component({
  selector: 'yank-qr-image',
  standalone: true,
  encapsulation: ViewEncapsulation.None,
  template: `
    <div class="qr">
      <svg
        [attr.width]="pixels"
        [attr.height]="pixels"
        [attr.viewBox]="viewBox()"
        shape-rendering="crispEdges"
        role="img"
        aria-label="Pairing code">
        <path class="qr-modules" [attr.d]="modulesPath()" />
      </svg>
    </div>
  `,
})
export class QrImageComponent {
  readonly code = input.required<QrCode>();

  readonly pixels = QR_PIXELS;

  readonly viewBox = computed(() => {
    const size = this.code().size + QUIET_ZONE_MODULES * 2;
    return `${-QUIET_ZONE_MODULES} ${-QUIET_ZONE_MODULES} ${size} ${size}`;
  });

  readonly modulesPath = computed(() => {
    const parts: string[] = [];
    this.code().modules.forEach((row, y) => {
      let x = 0;
      while (x < row.length) {
        if (!row[x]) {
          x++;
          continue;
        }
        const start = x;
        while (x < row.length && row[x]) {
          x++;
        }
        parts.push(`M${start} ${y}h${x - start}v1h${start - x}z`);
      }
    });
    return parts.join('');
  });
}
